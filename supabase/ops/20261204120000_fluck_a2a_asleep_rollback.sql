-- Rollback for 20261204120000_fluck_a2a_asleep (restores the 20261104120000 definitions, identical to prod on 4 Dec 2026).
BEGIN;
CREATE OR REPLACE FUNCTION public.trigger_cleanup_stale_fluck_web_instances() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path = ''
    AS $$
BEGIN
    IF random() < 0.1 THEN
        DELETE FROM public.fluck_web_instances
        WHERE last_seen_at < now() - interval '15 minutes';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.trigger_cleanup_stale_fluck_web_instances() FROM PUBLIC, anon, authenticated;
DROP FUNCTION IF EXISTS public.fluck_peer_list(text);
CREATE FUNCTION public.fluck_peer_list(p_from_instance text DEFAULT NULL)
RETURNS TABLE (
    user_id uuid, email text, same_user boolean, instance_id text, label text, agent_name text,
    endpoint_url text, online boolean, owner_active_at timestamptz,
    agent_kind text, source text, org_name text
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
               i.agent_kind, b.src, b.org
        FROM best b
        JOIN public.fluck_web_instances i ON i.user_id = b.uid
        JOIN auth.users u ON u.id = i.user_id
        -- A colleague is reachable only on an instance of the caller's own product.
        WHERE b.src <> 'org' OR i.agent_kind = my_kind
        ORDER BY (i.user_id = actor) DESC, (b.src = 'link') DESC,
                 (i.last_seen_at > now() - interval '90 seconds') DESC, i.last_seen_at DESC
        LIMIT 500;
END;
$$;
REVOKE ALL ON FUNCTION public.fluck_peer_list(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fluck_peer_list(text) TO authenticated;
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
    SELECT i.agent_kind, (i.last_seen_at > now() - interval '90 seconds') INTO target_kind, target_live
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
DROP FUNCTION IF EXISTS public.fluck_web_mark_asleep(text[], text[], boolean, text);
DROP FUNCTION IF EXISTS public.fluck_web_instance_asleep(text, timestamptz);
DROP FUNCTION IF EXISTS public.fluck_web_pod_of(text);
DROP TABLE IF EXISTS public.fluck_web_asleep;
DELETE FROM supabase_migrations.schema_migrations WHERE version = '20261204120000';
COMMIT;
