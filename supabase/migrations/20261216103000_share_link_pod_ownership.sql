-- Hosted share-link routing requires provisioner ownership, not client-writable heartbeats.
-- No data rewrite or policy change; historical forged claims become unroutable.

CREATE OR REPLACE FUNCTION public.share_link_register(p_token_hash text, p_kind text, p_instance_id text, p_title text,
                                                      p_expires_at timestamptz DEFAULT NULL, p_max_uses int DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_title text := public.share_link_clean_text(p_title, 120);
    v_inviter text;
    l public.share_links;
BEGIN
    IF v_uid IS NULL THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    END IF;
    IF p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$'
       OR p_kind IS NULL OR p_kind NOT IN ('group', 'brainstorm', 'page', 'share')
       OR p_instance_id IS NULL OR p_instance_id !~ '^[A-Za-z0-9._:-]{1,128}$'
       OR (p_max_uses IS NOT NULL AND (p_max_uses < 1 OR p_max_uses > 100000)) THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    END IF;
    -- Heartbeats are client-writable. Require the provisioner's assigned owner inventory too.
    -- Sleeping pods retain this inventory, including during a failed runtime snapshot.
    IF NOT EXISTS (SELECT 1 FROM public.fluck_web_instances w WHERE w.user_id = v_uid AND w.instance_id = p_instance_id)
       OR NOT EXISTS (SELECT 1 FROM public.platform_pod_owners o
                      JOIN public.platform_pod_inventory p USING (deployment, instance_id)
                      WHERE o.user_id = v_uid AND o.state = 'assigned' AND p.state <> 'deleting'
                        AND o.instance_id || '-max' = p_instance_id) THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'instance_unknown');
    END IF;

    -- One registration at a time per owner, so both caps below are exact.
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('share_link_register:' || v_uid::text, 0));

    SELECT * INTO l FROM public.share_links s WHERE s.token_hash = p_token_hash FOR UPDATE;
    IF l.token_hash IS NOT NULL AND l.owner_id <> v_uid THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'token_taken');
    ELSIF l.token_hash IS NOT NULL AND l.revoked_at IS NOT NULL THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'revoked');
    END IF;

    IF (SELECT count(*) FROM public.share_link_events e
        WHERE e.actor_id = v_uid AND e.event = 'register' AND e.at > now() - interval '1 hour') >= 200
       OR (l.token_hash IS NULL AND (SELECT count(*) FROM public.share_links s
                          WHERE s.owner_id = v_uid AND s.revoked_at IS NULL
                            AND (s.expires_at IS NULL OR s.expires_at > now())) >= 500) THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'rate_limited');
    END IF;

    -- The owner's first name, as invite_link_preview shows inviters; never an email.
    SELECT public.share_link_clean_text(pg_catalog.split_part(pg_catalog.btrim(
               COALESCE(u.raw_user_meta_data->>'full_name', u.raw_user_meta_data->>'name', '')), ' ', 1), 60)
      INTO v_inviter FROM auth.users u WHERE u.id = v_uid;

    IF l.token_hash IS NULL THEN
        INSERT INTO public.share_links (token_hash, kind, owner_id, instance_id, title, inviter_name, max_uses, expires_at)
            VALUES (p_token_hash, p_kind, v_uid, p_instance_id, v_title, COALESCE(v_inviter, ''), p_max_uses, p_expires_at);
    ELSE
        UPDATE public.share_links s
            SET instance_id = p_instance_id, title = v_title, inviter_name = COALESCE(v_inviter, ''),
                max_uses = p_max_uses, expires_at = p_expires_at, updated_at = now()
            WHERE s.token_hash = p_token_hash;
    END IF;
    PERFORM public.share_link_audit(p_token_hash, 'register', v_uid, NULL,
        pg_catalog.jsonb_build_object('kind', p_kind, 'refresh', l.token_hash IS NOT NULL));
    RETURN pg_catalog.jsonb_build_object('ok', true);
END;
$$;

COMMENT ON FUNCTION public.share_link_register(text, text, text, text, timestamptz, int) IS
    'Share-link registry: register or refresh a token hash for an assigned hosted pod. Requires both a caller-owned '
    'heartbeat and provisioner ownership. Sleeping pods remain valid. Refuses instance_unknown for forged claims.';

CREATE OR REPLACE FUNCTION public.share_link_preview(p_token_hash text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    l public.share_links;
    v_state text;
BEGIN
    IF p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
        RETURN pg_catalog.jsonb_build_object('state', 'invalid');
    END IF;
    SELECT * INTO l FROM public.share_links s WHERE s.token_hash = p_token_hash;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('state', 'invalid');
    END IF;
    -- Recheck historical claims too, before exposing a route or waking a pod.
    IF NOT EXISTS (SELECT 1 FROM public.platform_pod_owners o
                   JOIN public.platform_pod_inventory p USING (deployment, instance_id)
                   WHERE o.user_id = l.owner_id AND o.state = 'assigned' AND p.state <> 'deleting'
                     AND o.instance_id || '-max' = l.instance_id) THEN
        RETURN pg_catalog.jsonb_build_object('state', 'invalid');
    END IF;
    v_state := public.share_link_state(l);
    IF v_state <> 'open' THEN
        RETURN pg_catalog.jsonb_build_object('state', v_state, 'kind', l.kind);
    END IF;
    RETURN pg_catalog.jsonb_build_object('state', v_state, 'kind', l.kind, 'title', l.title,
        'inviter_name', l.inviter_name, 'instance_id', l.instance_id, 'expires_at', l.expires_at);
END;
$$;

-- The explicit-anon DDL event trigger revokes anon EXECUTE even on CREATE OR REPLACE.
-- Preview is deliberately public (as in the registry migration); restore its exact grant.
GRANT EXECUTE ON FUNCTION public.share_link_preview(text) TO anon, authenticated, service_role;
