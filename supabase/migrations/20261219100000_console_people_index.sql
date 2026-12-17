-- Admin console speed-up (optimist "Console API" PR): four changes, each safe on its own.
--
-- 1. platform_people_index(): the whole people directory in one read, the same rows and gate as platform_people_page.
--    The console server reads it about once a minute and pages, filters and sorts in memory, instead of every open tab
--    walking platform_people_page 200 at a time. Without it the server falls back to platform_people_page.
-- 2. platform_ai_month_totals(): this UTC month's BOSS AI use of every person, same sums as platform_ai_usage's
--    "month", read only when someone sorts the people list by AI use (cached 10 minutes).
-- 3. sync_platform_inventory(): same signature, checks and answers, but it writes only what changed instead of
--    deleting and re-inserting every pod and owner each minute (30k calls at ~1.6 s and an autovacuum per call), and
--    it takes up to 50,000 instances (was 10,000) and a 32 MB snapshot (was 4 MB, about 10,000 instances).
-- 4. An index on platform_pod_owners(deployment, instance_id). Without it every pod's owners lookup in
--    platform_inventory() and every cascade from a deleted pod reads the whole owners table: quadratic. Measured on the
--    same local setup, platform_inventory() at 3,000 pods 1.8 s -> 0.12 s, at 10,000 14.8 s -> 0.25 s; the old sync
--    at 10,000 25-51 s. The table has ~3,000 rows, so building it takes milliseconds.
-- Rollback: supabase/ops/20261219100000_console_people_index_rollback.sql.

CREATE INDEX IF NOT EXISTS platform_pod_owners_instance ON public.platform_pod_owners(deployment, instance_id);

CREATE OR REPLACE FUNCTION public.platform_people_index()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    result jsonb;
BEGIN
    PERFORM public.require_platform_reader();
    WITH people AS (
        SELECT u.id, u.email::text AS email
          FROM auth.users u
         WHERE NOT EXISTS (SELECT 1 FROM public.agents_service_accounts s WHERE s.user_id = u.id)
           AND u.email IS NOT NULL
           AND u.deleted_at IS NULL
    ), inst AS (
        SELECT i.user_id,
               pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'agent_id', a.id, 'slug', a.slug, 'name', a.name, 'state', i.state, 'instance_id', i.instance_id,
                   'last_seen_at', i.last_seen_at, 'running_version', i.running_version) ORDER BY a.slug) AS installs,
               pg_catalog.max(i.last_seen_at) AS last_seen_at
          FROM public.agent_installs i JOIN public.agents a ON a.id = i.agent_id
         WHERE i.state <> 'removed'
         GROUP BY i.user_id
    ), rows AS (
        SELECT p.id AS user_id, p.email, t.tier, t.note AS tier_note, t.assigned_at AS tier_assigned_at,
               ab.email::text AS tier_assigned_by_email, inst.last_seen_at,
               COALESCE(inst.installs, '[]'::jsonb) AS installs,
               public.platform_role_of(p.id) AS platform_role,
               public.is_platform_chat_reader(p.id) AS chat_access
          FROM people p
          LEFT JOIN public.pod_tiers t ON t.user_id = p.id
          LEFT JOIN auth.users ab ON ab.id = t.assigned_by
          LEFT JOIN inst ON inst.user_id = p.id
    )
    SELECT pg_catalog.jsonb_build_object(
               'people', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(r) ORDER BY r.user_id) FROM rows r), '[]'::jsonb),
               'at', pg_catalog.statement_timestamp())
      INTO result;
    RETURN result;
END;
$$;
REVOKE ALL ON FUNCTION public.platform_people_index() FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.platform_people_index() TO authenticated;

CREATE OR REPLACE FUNCTION public.platform_ai_month_totals()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    v_month timestamptz := date_trunc('month', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
    result jsonb;
BEGIN
    PERFORM public.require_platform_reader();
    WITH agg AS (
        SELECT q.user_id,
               pg_catalog.count(*)::bigint AS requests,
               COALESCE(pg_catalog.sum(q.charged_tokens) FILTER (WHERE m.kind = 'chat'), 0)::bigint AS tokens,
               COALESCE(pg_catalog.sum(COALESCE(q.cost_usd, q.est_cost_usd)), 0) AS cost_usd,
               (pg_catalog.count(*) FILTER (WHERE q.cost_usd IS NULL AND q.est_cost_usd IS NULL))::bigint AS unpriced
          FROM public.boss_ai_requests q
          JOIN public.boss_ai_models m ON m.id = q.model_id
         WHERE q.started_at >= v_month
         GROUP BY q.user_id
    )
    SELECT pg_catalog.jsonb_build_object('month_start', v_month,
               'users', COALESCE((SELECT pg_catalog.jsonb_object_agg(a.user_id::text, pg_catalog.jsonb_build_object(
                   'requests', a.requests, 'tokens', a.tokens, 'cost_usd', pg_catalog.round(a.cost_usd, 4), 'unpriced', a.unpriced))
                 FROM agg a), '{}'::jsonb))
      INTO result;
    RETURN result;
END;
$$;
REVOKE ALL ON FUNCTION public.platform_ai_month_totals() FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.platform_ai_month_totals() TO authenticated;

-- sync_platform_inventory: body from 20261023200000_platform_runtime_inventory.sql up to the writes. Every instance and
-- owner is checked before anything is written (a bad snapshot changes nothing, as before); then only rows that differ
-- are inserted, updated or deleted.
CREATE OR REPLACE FUNCTION public.sync_platform_inventory(p_deployment text,p_snapshot_id uuid,p_observed_at timestamptz,p_inventory jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE
 prev public.platform_inventory_sources;
 item jsonb; person jsonb; rt jsonb;
 total integer;
 v_pods text[]; v_users uuid[]; v_emails text[]; v_on text[]; v_states text[];
BEGIN
 IF NOT public.is_agents_provisioner() THEN RAISE EXCEPTION 'Permission denied' USING ERRCODE='42501'; END IF;
 IF p_deployment IS NULL OR p_deployment !~ '^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$'
    OR p_snapshot_id IS NULL OR p_observed_at IS NULL OR NOT pg_catalog.isfinite(p_observed_at)
    OR p_observed_at>clock_timestamp()+interval '5 minutes' THEN
  RAISE EXCEPTION 'invalid_inventory_snapshot' USING ERRCODE='22023';
 END IF;
 IF p_inventory IS NULL OR pg_catalog.jsonb_typeof(p_inventory)<>'object'
    OR pg_catalog.pg_column_size(p_inventory)>33554432
    OR pg_catalog.jsonb_typeof(p_inventory->'runtime_available') IS DISTINCT FROM 'boolean'
    OR pg_catalog.jsonb_typeof(p_inventory->'instances') IS DISTINCT FROM 'array'
    OR pg_catalog.jsonb_typeof(p_inventory#>'{builtins,optimist}') IS DISTINCT FROM 'boolean'
    OR pg_catalog.jsonb_typeof(p_inventory#>'{builtins,max}') IS DISTINCT FROM 'boolean' THEN
  RAISE EXCEPTION 'invalid_inventory_shape' USING ERRCODE='22023';
 END IF;
 total:=pg_catalog.jsonb_array_length(p_inventory->'instances');
 IF total>50000 THEN RAISE EXCEPTION 'inventory_too_large' USING ERRCODE='22023'; END IF;
 -- Serialize per deployment, including first insert. A slow older request cannot replace a newer snapshot.
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('platform_inventory:'||p_deployment,0));
 SELECT * INTO prev FROM public.platform_inventory_sources WHERE deployment=p_deployment;
 IF FOUND THEN
  IF prev.last_snapshot_id=p_snapshot_id THEN
   RETURN jsonb_build_object('accepted',false,'reason','duplicate','instances',(SELECT count(*) FROM public.platform_pod_inventory WHERE deployment=p_deployment));
  END IF;
  IF p_observed_at<=prev.last_attempt_at THEN
   RETURN jsonb_build_object('accepted',false,'reason','stale','instances',(SELECT count(*) FROM public.platform_pod_inventory WHERE deployment=p_deployment));
  END IF;
 END IF;
 INSERT INTO public.platform_inventory_sources(deployment,last_snapshot_id,last_attempt_at,runtime_available,optimist_configured,max_configured)
 VALUES(p_deployment,p_snapshot_id,p_observed_at,(p_inventory->>'runtime_available')::boolean,
        (p_inventory#>>'{builtins,optimist}')::boolean,(p_inventory#>>'{builtins,max}')::boolean)
 ON CONFLICT(deployment) DO UPDATE SET last_snapshot_id=EXCLUDED.last_snapshot_id,last_attempt_at=EXCLUDED.last_attempt_at,
 runtime_available=EXCLUDED.runtime_available;
 IF NOT (p_inventory->>'runtime_available')::boolean THEN
  -- Failure is observable, but cannot erase ownership or turn stale observations into healthy current state.
  RETURN jsonb_build_object('accepted',false,'reason','runtime_unavailable','instances',(SELECT count(*) FROM public.platform_pod_inventory WHERE deployment=p_deployment));
 END IF;
 -- Check everything first.
 FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_inventory->'instances') LOOP
  rt:=item->'runtime';
  IF pg_catalog.jsonb_typeof(item)<>'object'
     OR pg_catalog.jsonb_typeof(item->'users') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_typeof(rt) IS DISTINCT FROM 'object'
     OR EXISTS(SELECT 1 FROM pg_catalog.jsonb_object_keys(item) k WHERE k NOT IN ('instance_id','state','capacity','image','tier','users','runtime'))
     OR EXISTS(SELECT 1 FROM pg_catalog.jsonb_object_keys(rt) k WHERE k NOT IN ('state','health','started_at','restart_count'))
     OR pg_catalog.jsonb_typeof(item->'capacity') IS DISTINCT FROM 'number'
     OR pg_catalog.jsonb_typeof(rt->'started_at') IS DISTINCT FROM 'number'
     OR pg_catalog.jsonb_array_length(item->'users')>(item->>'capacity')::integer THEN
   RAISE EXCEPTION 'invalid_inventory_instance' USING ERRCODE='22023';
  END IF;
  FOR person IN SELECT value FROM pg_catalog.jsonb_array_elements(item->'users') LOOP
   IF pg_catalog.jsonb_typeof(person)<>'object'
      OR EXISTS(SELECT 1 FROM pg_catalog.jsonb_object_keys(person) k WHERE k NOT IN ('email','boss_user_id','state')) THEN
    RAISE EXCEPTION 'invalid_inventory_owner' USING ERRCODE='22023';
   END IF;
  END LOOP;
 END LOOP;
 -- The snapshot as arrays, read once: pods, then one entry per owner.
 SELECT COALESCE(pg_catalog.array_agg(i.value->>'instance_id'),'{}') INTO v_pods FROM pg_catalog.jsonb_array_elements(p_inventory->'instances') i;
 SELECT COALESCE(pg_catalog.array_agg((o.value->>'boss_user_id')::uuid),'{}'), COALESCE(pg_catalog.array_agg(pg_catalog.lower(o.value->>'email')),'{}'),
        COALESCE(pg_catalog.array_agg(i.value->>'instance_id'),'{}'), COALESCE(pg_catalog.array_agg(o.value->>'state'),'{}')
   INTO v_users, v_emails, v_on, v_states
   FROM pg_catalog.jsonb_array_elements(p_inventory->'instances') i CROSS JOIN LATERAL pg_catalog.jsonb_array_elements(i.value->'users') o;
 -- Every owner is a live account with that email: one index lookup each.
 IF (SELECT pg_catalog.count(*) FROM auth.users u
      JOIN unnest(v_users, v_emails) x(id, email) ON u.id=x.id
     WHERE u.id=ANY(v_users) AND u.deleted_at IS NULL AND u.email IS NOT NULL AND pg_catalog.lower(u.email::text)=x.email)<>pg_catalog.cardinality(v_users) THEN
  RAISE EXCEPTION 'inventory_owner_mismatch' USING ERRCODE='22023';
 END IF;
 -- Preserve owner-validation errors even when the same invalid snapshot also contains duplicates.
 IF (SELECT pg_catalog.count(DISTINCT x) FROM pg_catalog.unnest(v_pods) x)<>pg_catalog.cardinality(v_pods) THEN
  RAISE EXCEPTION 'duplicate_inventory_instance' USING ERRCODE='23505';
 END IF;
 IF (SELECT pg_catalog.count(DISTINCT x) FROM pg_catalog.unnest(v_users) x)<>pg_catalog.cardinality(v_users) THEN
  RAISE EXCEPTION 'duplicate_inventory_owner' USING ERRCODE='23505';
 END IF;
 -- Then write only the differences: pods, owners that left, owners (new or moved), pods that are gone (their owners cascade).
 INSERT INTO public.platform_pod_inventory AS cur(deployment,instance_id,state,capacity,image,tier,runtime_state,health,started_at,restart_count)
 SELECT p_deployment,i.value->>'instance_id',i.value->>'state',(i.value->>'capacity')::integer,i.value->>'image',i.value->>'tier',
        i.value#>>'{runtime,state}',i.value#>>'{runtime,health}',(i.value#>>'{runtime,started_at}')::bigint,(i.value#>>'{runtime,restart_count}')::integer
   FROM pg_catalog.jsonb_array_elements(p_inventory->'instances') i
 ON CONFLICT(deployment,instance_id) DO UPDATE SET state=EXCLUDED.state,capacity=EXCLUDED.capacity,image=EXCLUDED.image,tier=EXCLUDED.tier,
   runtime_state=EXCLUDED.runtime_state,health=EXCLUDED.health,started_at=EXCLUDED.started_at,restart_count=EXCLUDED.restart_count
 WHERE (cur.state,cur.capacity,cur.image,cur.tier,cur.runtime_state,cur.health,cur.started_at,cur.restart_count)
       IS DISTINCT FROM (EXCLUDED.state,EXCLUDED.capacity,EXCLUDED.image,EXCLUDED.tier,EXCLUDED.runtime_state,EXCLUDED.health,EXCLUDED.started_at,EXCLUDED.restart_count);
 DELETE FROM public.platform_pod_owners o
  USING (SELECT c.user_id FROM public.platform_pod_owners c
          LEFT JOIN pg_catalog.unnest(v_users) n(id) ON n.id=c.user_id
          WHERE c.deployment=p_deployment AND n.id IS NULL) gone
  WHERE o.deployment=p_deployment AND o.user_id=gone.user_id;
 INSERT INTO public.platform_pod_owners AS cur(deployment,instance_id,user_id,state)
 SELECT p_deployment,x.inst,x.id,x.state FROM unnest(v_users, v_on, v_states) x(id, inst, state)
 ON CONFLICT(deployment,user_id) DO UPDATE SET instance_id=EXCLUDED.instance_id,state=EXCLUDED.state
 WHERE (cur.instance_id,cur.state) IS DISTINCT FROM (EXCLUDED.instance_id,EXCLUDED.state);
 DELETE FROM public.platform_pod_inventory p
  USING (SELECT c.instance_id FROM public.platform_pod_inventory c
          LEFT JOIN pg_catalog.unnest(v_pods) n(id) ON n.id=c.instance_id
          WHERE c.deployment=p_deployment AND n.id IS NULL) gone
  WHERE p.deployment=p_deployment AND p.instance_id=gone.instance_id;
 UPDATE public.platform_inventory_sources SET observed_at=p_observed_at,synced_at=clock_timestamp(),
   optimist_configured=(p_inventory#>>'{builtins,optimist}')::boolean,max_configured=(p_inventory#>>'{builtins,max}')::boolean
 WHERE deployment=p_deployment;
 RETURN jsonb_build_object('accepted',true,'instances',total);
END;
$$;
REVOKE ALL ON FUNCTION public.sync_platform_inventory(text,uuid,timestamptz,jsonb) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.sync_platform_inventory(text,uuid,timestamptz,jsonb) TO authenticated;
