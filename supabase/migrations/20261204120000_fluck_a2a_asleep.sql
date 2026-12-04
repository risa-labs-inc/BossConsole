-- Optimist idle-pod sleep x Max-to-Max A2A.
--
-- A pod Optimist put to sleep (scaled to 0 after 36 h idle) runs no BOSS, so its agents stop heartbeating:
-- fluck_peer_list showed them offline, fluck_a2a_mint_ticket refused them ("peer_unavailable"), and the 15-min
-- sweep deleted their fluck_web_instances rows. Yet a request through the Optimist front door wakes such a pod and
-- is held until it is up. So:
--   * fluck_web_asleep: the pods Optimist's provisioner reports asleep (by pod id, the uuid every instance id on that
--     pod starts with: "<pod>" is Optimist, "<pod>-max" is Max). Written only by the provisioner's service account
--     (fluck_web_mark_asleep); nobody reads it directly.
--   * fluck_peer_list gains `asleep` (not live, but on a sleeping pod: reachable, wakes when asked). `online` keeps
--     its meaning, so older clients still skip those peers instead of probing (and waking) them.
--   * fluck_a2a_mint_ticket accepts an asleep target.
--   * The sweep keeps an asleep pod's rows (for up to 30 days of silence).
-- A report counts for an hour (the provisioner resends the whole set every 10 min): a provisioner that stops reporting
-- leaves nothing reachable for long. The three functions re-emitted below match prod's pg_get_functiondef on 4 Dec 2026
-- (= 20261104120000) plus the marked changes. Rollback: supabase/ops/20261204120000_fluck_a2a_asleep_rollback.sql.

CREATE TABLE IF NOT EXISTS public.fluck_web_asleep (
    pod_id       text PRIMARY KEY CHECK (pod_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
    -- The provisioner deployment that reported it (OPTIMIST_DEPLOYMENT): a resync replaces only its own rows.
    deployment   text NOT NULL DEFAULT 'optimist' CHECK (deployment ~ '^[a-z][a-z0-9-]{0,62}$'),
    asleep_since timestamptz NOT NULL DEFAULT now(),
    -- Refreshed by every report naming it (the 10-min resync): a report older than an hour no longer counts.
    reported_at  timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.fluck_web_asleep IS
    'Optimist pods asleep (idle-pod sleep), reported by the provisioner. Their agents are reachable: the front door wakes the pod.';
ALTER TABLE public.fluck_web_asleep ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.fluck_web_asleep FROM PUBLIC, anon, authenticated;

-- The pod an instance id lives on: its leading uuid, or NULL (a desktop BOSS's id is not one).
CREATE OR REPLACE FUNCTION public.fluck_web_pod_of(p_instance_id text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
    SELECT pg_catalog.substring(p_instance_id, '^([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})(-|$)');
$$;
REVOKE ALL ON FUNCTION public.fluck_web_pod_of(text) FROM PUBLIC, anon, authenticated;

-- Asleep (reported within the hour), and heard from within 30 days (a pod gone for good does not stay reachable).
CREATE OR REPLACE FUNCTION public.fluck_web_instance_asleep(p_instance_id text, p_last_seen timestamptz)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
    SELECT coalesce(p_last_seen > now() - interval '30 days', false) AND EXISTS (
        SELECT 1 FROM public.fluck_web_asleep a
        WHERE a.pod_id = public.fluck_web_pod_of(p_instance_id) AND a.reported_at > now() - interval '1 hour');
$$;
REVOKE ALL ON FUNCTION public.fluck_web_instance_asleep(text, timestamptz) FROM PUBLIC, anon, authenticated;

-- The provisioner's report. p_asleep: pods now asleep; p_awake: pods waking (removed). p_replace: p_asleep is the
-- deployment's whole set (a periodic resync; its other rows are removed, another deployment's never). At most 10,000
-- ids per list. Returns rows changed.
CREATE OR REPLACE FUNCTION public.fluck_web_mark_asleep(p_asleep text[], p_awake text[] DEFAULT '{}', p_replace boolean DEFAULT false, p_deployment text DEFAULT 'optimist')
RETURNS int LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    n int := 0;
    m int;
BEGIN
    IF NOT public.is_agents_provisioner() THEN
        RAISE EXCEPTION 'Permission denied' USING ERRCODE = '42501';
    END IF;
    p_asleep := coalesce(p_asleep, '{}');
    p_awake := coalesce(p_awake, '{}');
    IF pg_catalog.cardinality(p_asleep) > 10000 OR pg_catalog.cardinality(p_awake) > 10000
       OR EXISTS (SELECT 1 FROM pg_catalog.unnest(p_asleep || p_awake) x
                  WHERE x IS NULL OR x !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') THEN
        RAISE EXCEPTION 'invalid_pods' USING ERRCODE = 'P0001';
    END IF;
    IF p_deployment IS NULL OR p_deployment !~ '^[a-z][a-z0-9-]{0,62}$' THEN
        RAISE EXCEPTION 'invalid_deployment' USING ERRCODE = 'P0001';
    END IF;
    -- One report at a time: a resync and a batch never interleave their deletes and inserts.
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('fluck_web_mark_asleep', 27));
    IF p_replace THEN
        DELETE FROM public.fluck_web_asleep a WHERE a.deployment = p_deployment AND NOT (a.pod_id = ANY (p_asleep));
    ELSE
        DELETE FROM public.fluck_web_asleep a WHERE a.pod_id = ANY (p_awake);
    END IF;
    GET DIAGNOSTICS m = ROW_COUNT;
    n := n + m;
    -- New rows count as changes; a refresh of one already there (reported_at) does not.
    WITH put AS (
        INSERT INTO public.fluck_web_asleep AS a (pod_id, deployment)
            SELECT DISTINCT x, p_deployment FROM pg_catalog.unnest(p_asleep) x
            WHERE NOT (x = ANY (p_awake))
            ON CONFLICT (pod_id) DO UPDATE SET reported_at = now(), deployment = EXCLUDED.deployment
            RETURNING (a.xmax = 0) AS fresh
    )
    SELECT count(*) FILTER (WHERE fresh) INTO m FROM put;
    RETURN n + m;
END;
$$;
REVOKE ALL ON FUNCTION public.fluck_web_mark_asleep(text[], text[], boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fluck_web_mark_asleep(text[], text[], boolean, text) TO authenticated;

-- The sweep (on ~10% of writes) keeps an asleep pod's rows.
CREATE OR REPLACE FUNCTION public.trigger_cleanup_stale_fluck_web_instances() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path = ''
    AS $$
BEGIN
    IF random() < 0.1 THEN
        DELETE FROM public.fluck_web_instances i
        WHERE i.last_seen_at < now() - interval '15 minutes'
          AND NOT (i.last_seen_at > now() - interval '30 days' AND EXISTS (
              SELECT 1 FROM public.fluck_web_asleep a
              WHERE a.pod_id = public.fluck_web_pod_of(i.instance_id) AND a.reported_at > now() - interval '1 hour'));
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.trigger_cleanup_stale_fluck_web_instances() FROM PUBLIC, anon, authenticated;

-- fluck_peer_list (20261104120000) plus `asleep`.
DROP FUNCTION IF EXISTS public.fluck_peer_list(text);
CREATE FUNCTION public.fluck_peer_list(p_from_instance text DEFAULT NULL)
RETURNS TABLE (
    user_id uuid, email text, same_user boolean, instance_id text, label text, agent_name text,
    endpoint_url text, online boolean, owner_active_at timestamptz,
    agent_kind text, source text, org_name text, asleep boolean
) LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
#variable_conflict use_column
DECLARE
    actor uuid := auth.uid();
    my_kind text;
BEGIN
    IF actor IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    IF p_from_instance IS NOT NULL THEN
        SELECT i.agent_kind INTO my_kind FROM public.fluck_web_instances i
            WHERE i.user_id = actor AND i.instance_id = p_from_instance;
    END IF;
    RETURN QUERY
        WITH related AS (
            SELECT actor AS uid, 'self'::text AS src, NULL::text AS org, 0 AS rank
            UNION ALL
            SELECT CASE WHEN l.requester_id = actor THEN l.recipient_id ELSE l.requester_id END,
                   'link', NULL, 1
            FROM public.fluck_peer_links l
            WHERE l.status = 'accepted' AND (l.requester_id = actor OR l.recipient_id = actor)
            UNION ALL
            SELECT mb.user_id, 'org', min(o.name), 2
            FROM public.organisation_members ma
            JOIN public.organisations o ON o.id = ma.org_id
            JOIN public.organisation_members mb ON mb.org_id = ma.org_id
            WHERE my_kind IS NOT NULL AND public.fluck_a2a_org_enabled()
              AND ma.user_id = actor AND ma.status = 'active'
              AND mb.user_id <> actor AND mb.status = 'active'
              AND o.a2a_auto_connect AND NOT o.is_system
              AND NOT EXISTS (SELECT 1 FROM public.organisation_a2a_opt_outs x
                              WHERE x.org_id = o.id AND x.user_id IN (actor, mb.user_id))
              AND NOT EXISTS (SELECT 1 FROM public.fluck_peer_links l
                              WHERE l.status <> 'accepted'
                                AND least(l.requester_id, l.recipient_id) = least(actor, mb.user_id)
                                AND greatest(l.requester_id, l.recipient_id) = greatest(actor, mb.user_id))
            GROUP BY mb.user_id
        ),
        best AS (
            SELECT DISTINCT ON (r.uid) r.uid, r.src, r.org FROM related r ORDER BY r.uid, r.rank
        )
        SELECT i.user_id, u.email::text, (i.user_id = actor), i.instance_id, i.label, i.agent_name,
               i.endpoint_url, (i.last_seen_at > now() - interval '90 seconds'), i.owner_active_at,
               i.agent_kind, b.src, b.org,
               (i.last_seen_at <= now() - interval '90 seconds' AND public.fluck_web_instance_asleep(i.instance_id, i.last_seen_at))
        FROM best b
        JOIN public.fluck_web_instances i ON i.user_id = b.uid
        JOIN auth.users u ON u.id = i.user_id
        -- A colleague is reachable only on an instance of the caller's own product.
        WHERE b.src <> 'org' OR i.agent_kind = my_kind
        ORDER BY (i.user_id = actor) DESC, (b.src = 'link') DESC,
                 (i.last_seen_at > now() - interval '90 seconds') DESC,
                 -- Asleep (reachable) before plain offline.
                 public.fluck_web_instance_asleep(i.instance_id, i.last_seen_at) DESC, i.last_seen_at DESC
        LIMIT 500;
END;
$$;
REVOKE ALL ON FUNCTION public.fluck_peer_list(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fluck_peer_list(text) TO authenticated;

-- fluck_a2a_mint_ticket (20261104120000): an asleep target is reachable too.
CREATE OR REPLACE FUNCTION public.fluck_a2a_mint_ticket(p_from_instance text, p_target_user uuid, p_target_instance text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    actor uuid := auth.uid();
    token text;
    from_kind text;
    target_kind text;
    target_live boolean;
BEGIN
    IF actor IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    IF p_from_instance IS NULL OR p_target_user IS NULL OR p_target_instance IS NULL THEN
        RAISE EXCEPTION 'peer_unavailable' USING ERRCODE = 'P0001';
    END IF;
    -- The calling instance need not be listed (one without a public endpoint still calls out and
    -- polls) for self and link calls. An org call needs it listed, because its kind decides.
    IF p_from_instance !~ '^[A-Za-z0-9._:-]{1,128}$' THEN
        RAISE EXCEPTION 'peer_unavailable' USING ERRCODE = 'P0001';
    END IF;
    SELECT i.agent_kind INTO from_kind FROM public.fluck_web_instances i
        WHERE i.user_id = actor AND i.instance_id = p_from_instance;
    -- Live, or on a pod Optimist put to sleep (the front door wakes it for the call).
    SELECT i.agent_kind, (i.last_seen_at > now() - interval '90 seconds'
                          OR public.fluck_web_instance_asleep(i.instance_id, i.last_seen_at))
        INTO target_kind, target_live
        FROM public.fluck_web_instances i
        WHERE i.user_id = p_target_user AND i.instance_id = p_target_instance;
    -- The target must be the caller's own account, an accepted peer, or a same-product org
    -- colleague, and its instance must be live. Every refusal looks the same.
    IF public.fluck_a2a_relation(actor, p_target_user, from_kind, target_kind) IS NULL
       OR target_live IS NOT TRUE THEN
        RAISE EXCEPTION 'peer_unavailable' USING ERRCODE = 'P0001';
    END IF;
    -- Serialize this issuer's mints so the pending cap below is exact.
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(actor::text, 26));
    DELETE FROM public.fluck_a2a_tickets t
        WHERE t.issuer_id = actor AND (t.expires_at <= now() OR t.used_at IS NOT NULL);
    IF (SELECT count(*) FROM public.fluck_a2a_tickets t WHERE t.issuer_id = actor) >= 50 THEN
        RAISE EXCEPTION 'too_many_tickets' USING ERRCODE = 'P0001';
    END IF;
    token := pg_catalog.translate(pg_catalog.encode(extensions.gen_random_bytes(32), 'base64'), '+/=', '-_');
    INSERT INTO public.fluck_a2a_tickets (
        ticket_hash, issuer_id, issuer_instance, target_user, target_instance, expires_at
    ) VALUES (
        pg_catalog.encode(extensions.digest(token, 'sha256'), 'hex'), actor, p_from_instance,
        p_target_user, p_target_instance, now() + interval '60 seconds'
    );
    RETURN token;
END;
$$;
REVOKE ALL ON FUNCTION public.fluck_a2a_mint_ticket(text, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fluck_a2a_mint_ticket(text, uuid, text) TO authenticated;
