-- Rollback of 20261219100000_console_people_index. Run as one transaction, by hand. No data changes: the tables are as
-- before (the new sync writes the same rows; only how many it rewrites differs).
-- The console server notices the two functions are gone (404) and falls back to platform_people_page and
-- platform_ai_usage on its own, within 10 minutes.
-- Note: the old sync refuses snapshots over 10,000 instances or 4 MB again.
BEGIN;
SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '60s';

DROP FUNCTION IF EXISTS public.platform_people_index();
DROP FUNCTION IF EXISTS public.platform_ai_month_totals();
-- Dropping the index is optional and makes platform_inventory() slow again; keep it unless it is the suspect.
-- DROP INDEX IF EXISTS public.platform_pod_owners_instance;

-- sync_platform_inventory as in 20261023200000_platform_runtime_inventory.sql.
CREATE OR REPLACE FUNCTION public.sync_platform_inventory(p_deployment text,p_snapshot_id uuid,p_observed_at timestamptz,p_inventory jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE
 prev public.platform_inventory_sources;
 item jsonb; person jsonb; rt jsonb; uid uuid; email text;
 total integer;
BEGIN
 IF NOT public.is_agents_provisioner() THEN RAISE EXCEPTION 'Permission denied' USING ERRCODE='42501'; END IF;
 IF p_deployment IS NULL OR p_deployment !~ '^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$'
    OR p_snapshot_id IS NULL OR p_observed_at IS NULL OR NOT pg_catalog.isfinite(p_observed_at)
    OR p_observed_at>clock_timestamp()+interval '5 minutes' THEN
  RAISE EXCEPTION 'invalid_inventory_snapshot' USING ERRCODE='22023';
 END IF;
 IF p_inventory IS NULL OR pg_catalog.jsonb_typeof(p_inventory)<>'object'
    OR pg_catalog.pg_column_size(p_inventory)>4194304
    OR pg_catalog.jsonb_typeof(p_inventory->'runtime_available') IS DISTINCT FROM 'boolean'
    OR pg_catalog.jsonb_typeof(p_inventory->'instances') IS DISTINCT FROM 'array'
    OR pg_catalog.jsonb_typeof(p_inventory#>'{builtins,optimist}') IS DISTINCT FROM 'boolean'
    OR pg_catalog.jsonb_typeof(p_inventory#>'{builtins,max}') IS DISTINCT FROM 'boolean' THEN
  RAISE EXCEPTION 'invalid_inventory_shape' USING ERRCODE='22023';
 END IF;
 total:=pg_catalog.jsonb_array_length(p_inventory->'instances');
 IF total>10000 THEN RAISE EXCEPTION 'inventory_too_large' USING ERRCODE='22023'; END IF;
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
 DELETE FROM public.platform_pod_inventory WHERE deployment=p_deployment;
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
  INSERT INTO public.platform_pod_inventory(deployment,instance_id,state,capacity,image,tier,runtime_state,health,started_at,restart_count)
  VALUES(p_deployment,item->>'instance_id',item->>'state',(item->>'capacity')::integer,item->>'image',item->>'tier',
         rt->>'state',rt->>'health',(rt->>'started_at')::bigint,(rt->>'restart_count')::integer);
  FOR person IN SELECT value FROM pg_catalog.jsonb_array_elements(item->'users') LOOP
   IF pg_catalog.jsonb_typeof(person)<>'object'
      OR EXISTS(SELECT 1 FROM pg_catalog.jsonb_object_keys(person) k WHERE k NOT IN ('email','boss_user_id','state')) THEN
    RAISE EXCEPTION 'invalid_inventory_owner' USING ERRCODE='22023';
   END IF;
   uid:=(person->>'boss_user_id')::uuid;
   SELECT u.email::text INTO email FROM auth.users u WHERE u.id=uid AND u.deleted_at IS NULL;
   IF NOT FOUND OR email IS NULL OR pg_catalog.lower(email) IS DISTINCT FROM pg_catalog.lower(person->>'email') THEN
    RAISE EXCEPTION 'inventory_owner_mismatch' USING ERRCODE='22023';
   END IF;
   INSERT INTO public.platform_pod_owners(deployment,instance_id,user_id,state)
   VALUES(p_deployment,item->>'instance_id',uid,person->>'state');
  END LOOP;
 END LOOP;
 UPDATE public.platform_inventory_sources SET observed_at=p_observed_at,synced_at=clock_timestamp(),
   optimist_configured=(p_inventory#>>'{builtins,optimist}')::boolean,max_configured=(p_inventory#>>'{builtins,max}')::boolean
 WHERE deployment=p_deployment;
 RETURN jsonb_build_object('accepted',true,'instances',total);
END;
$$;
REVOKE ALL ON FUNCTION public.sync_platform_inventory(text,uuid,timestamptz,jsonb) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.sync_platform_inventory(text,uuid,timestamptz,jsonb) TO authenticated;

COMMIT;
