-- Group Join is a scoped grant. Requires Max's durable reservation flow before this RPC.
-- This migration changes no accepted direct peer's existing Operate policy.
-- Deploy compatible front door/platform/Max before enabling hosted Join; legacy group admission fails closed.
ALTER TABLE public.fluck_peer_links ADD COLUMN IF NOT EXISTS origin text NOT NULL DEFAULT 'direct';
ALTER TABLE public.fluck_peer_links DROP CONSTRAINT IF EXISTS fluck_peer_links_origin_check; -- re-runnable
ALTER TABLE public.fluck_peer_links ADD CONSTRAINT fluck_peer_links_origin_check CHECK (origin IN ('direct', 'group_link'));
-- A pending or declined request suspends the organisation grant between two colleagues. Joining a group turns that row
-- into an accepted group_link row, so the suspension is kept here: a group Join must never restore what was refused.
ALTER TABLE public.fluck_peer_links ADD COLUMN IF NOT EXISTS org_suspended boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.fluck_peer_links.origin IS
    'What an accepted row grants: direct (a link both accepted) or group_link (authenticated group envelopes only).';
COMMENT ON COLUMN public.fluck_peer_links.org_suspended IS
    'For a group_link row made from a pending or declined request: the organisation grant stays suspended.';

CREATE OR REPLACE FUNCTION public.fluck_a2a_relation(p_a uuid, p_b uuid, p_a_kind text, p_b_kind text)
RETURNS text LANGUAGE plpgsql STABLE SET search_path = '' AS $$
BEGIN
    IF p_a IS NULL OR p_b IS NULL THEN
        RETURN NULL;
    END IF;
    IF p_a = p_b THEN
        RETURN 'self';
    END IF;
    IF EXISTS (
        SELECT 1 FROM public.fluck_peer_links l
        WHERE l.status = 'accepted'
          AND least(l.requester_id, l.recipient_id) = least(p_a, p_b)
          AND greatest(l.requester_id, l.recipient_id) = greatest(p_a, p_b)
    ) THEN
        IF EXISTS (SELECT 1 FROM public.fluck_peer_links l
            WHERE l.status = 'accepted' AND l.origin = 'group_link'
              AND least(l.requester_id, l.recipient_id) = least(p_a, p_b)
              AND greatest(l.requester_id, l.recipient_id) = greatest(p_a, p_b)) THEN
            RETURN 'group_link';
        END IF;
        RETURN 'link';
    END IF;
    IF NOT public.fluck_a2a_org_enabled()
       OR p_a_kind IS NULL OR p_b_kind IS NULL OR p_a_kind <> p_b_kind THEN
        RETURN NULL;
    END IF;
    -- Any link row that is not accepted (declined, revoked, or a pending request) suspends the org grant.
    IF EXISTS (
        SELECT 1 FROM public.fluck_peer_links l
        WHERE l.status <> 'accepted'
          AND least(l.requester_id, l.recipient_id) = least(p_a, p_b)
          AND greatest(l.requester_id, l.recipient_id) = greatest(p_a, p_b)
    ) THEN
        RETURN NULL;
    END IF;
    IF public.fluck_a2a_shared_org(p_a, p_b) IS NOT NULL THEN
        RETURN 'org';
    END IF;
    RETURN NULL;
END;
$$;


CREATE OR REPLACE FUNCTION public.fluck_peer_list(p_from_instance text DEFAULT NULL)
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
                   CASE WHEN l.origin = 'group_link' THEN 'group_link' ELSE 'link' END, NULL, 1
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


CREATE OR REPLACE FUNCTION public.share_link_admit_group(p_token_hash text, p_email text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_email text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_email, '')));
    v_subject uuid;
    v_state text;
    l public.share_links;
    p public.fluck_peer_links;
BEGIN
    IF v_uid IS NULL OR p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    END IF;
    -- The link row lock serialises admits of one link, so uses never pass max_uses.
    SELECT * INTO l FROM public.share_links s WHERE s.token_hash = p_token_hash FOR UPDATE;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    END IF;
    IF l.owner_id <> v_uid THEN
        PERFORM public.share_link_audit(p_token_hash, 'admit_refused', v_uid, NULL, '{"reason":"not_owner"}'::jsonb);
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    END IF;
    IF l.kind <> 'group' THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    END IF;

    IF v_email <> '' THEN
        SELECT u.id INTO v_subject FROM auth.users u
            WHERE pg_catalog.lower(u.email::text) = v_email
            ORDER BY (u.email_confirmed_at IS NULL), u.created_at
            LIMIT 1;
    END IF;
    IF v_subject IS NULL THEN
        PERFORM public.share_link_audit(p_token_hash, 'admit_refused', v_uid, NULL, '{"reason":"no_account"}'::jsonb);
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'no_account');
    END IF;
    IF v_subject = v_uid THEN
        PERFORM public.share_link_audit(p_token_hash, 'admit_refused', v_uid, v_subject, '{"reason":"self"}'::jsonb);
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'self');
    END IF;

    -- Already admitted: no second use, even when the link has since filled up.
    IF EXISTS (SELECT 1 FROM public.share_link_admissions a WHERE a.token_hash = p_token_hash AND a.subject_id = v_subject) THEN
        RETURN pg_catalog.jsonb_build_object('ok', true, 'already', true, 'subject_id', v_subject);
    END IF;
    v_state := public.share_link_state(l);
    IF v_state IN ('revoked', 'expired') THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', v_state);
    END IF;
    IF v_state = 'full' THEN
        PERFORM public.share_link_audit(p_token_hash, 'admit_refused', v_uid, v_subject, '{"reason":"full"}'::jsonb);
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'full');
    END IF;

    -- A group Join grants group-link scope only. Preserve a separately accepted direct link,
    -- and preserve revocations. Never promote a pending or declined direct request to Operate.
    SELECT * INTO p FROM public.fluck_peer_links f
        WHERE least(f.requester_id, f.recipient_id) = least(v_uid, v_subject)
          AND greatest(f.requester_id, f.recipient_id) = greatest(v_uid, v_subject)
        FOR UPDATE;
    IF NOT FOUND THEN
        INSERT INTO public.fluck_peer_links (requester_id, recipient_id, status, responded_at, origin)
            VALUES (v_uid, v_subject, 'accepted', now(), 'group_link')
            ON CONFLICT DO NOTHING;
        IF NOT FOUND THEN
            -- A concurrent request created the pair row first; take it from there.
            SELECT * INTO p FROM public.fluck_peer_links f
                WHERE least(f.requester_id, f.recipient_id) = least(v_uid, v_subject)
                  AND greatest(f.requester_id, f.recipient_id) = greatest(v_uid, v_subject)
                FOR UPDATE;
        END IF;
    END IF;
    IF p.id IS NOT NULL THEN
        IF p.status = 'revoked' THEN
            PERFORM public.share_link_audit(p_token_hash, 'admit_refused', v_uid, v_subject, '{"reason":"peer_revoked"}'::jsonb);
            RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'peer_revoked');
        ELSIF p.status IN ('pending', 'declined') THEN
            UPDATE public.fluck_peer_links f
                SET status = 'accepted', responded_at = now(), origin = 'group_link', org_suspended = true
                WHERE f.id = p.id;
        END IF;
    END IF;

    INSERT INTO public.share_link_admissions (token_hash, subject_id) VALUES (p_token_hash, v_subject);
    UPDATE public.share_links s SET uses = s.uses + 1, updated_at = now() WHERE s.token_hash = p_token_hash;
    PERFORM public.share_link_audit(p_token_hash, 'admit', v_uid, v_subject,
        pg_catalog.jsonb_build_object('peer', COALESCE(p.status, 'created')));
    RETURN pg_catalog.jsonb_build_object('ok', true, 'already', false, 'subject_id', v_subject);
END;
$$;

CREATE OR REPLACE FUNCTION public.share_link_admit(p_token_hash text, p_email text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_email text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_email, '')));
    v_subject uuid;
    v_state text;
    l public.share_links;
    p public.fluck_peer_links;
BEGIN
    IF v_uid IS NULL OR p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    END IF;
    -- The link row lock serialises admits of one link, so uses never pass max_uses.
    SELECT * INTO l FROM public.share_links s WHERE s.token_hash = p_token_hash FOR UPDATE;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    END IF;
    IF l.owner_id <> v_uid THEN
        PERFORM public.share_link_audit(p_token_hash, 'admit_refused', v_uid, NULL, '{"reason":"not_owner"}'::jsonb);
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    END IF;
    -- Legacy non-group sharing keeps its existing contract. Public group Join must reserve
    -- local capacity and use the scoped RPC; an old Max fails closed rather than granting Operate.
    IF l.kind = 'group' THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'upgrade_required');
    END IF;
    v_state := public.share_link_state(l);
    IF v_state IN ('revoked', 'expired') THEN
        PERFORM public.share_link_audit(p_token_hash, 'admit_refused', v_uid, NULL,
            pg_catalog.jsonb_build_object('reason', v_state));
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', v_state);
    END IF;

    IF v_email <> '' THEN
        SELECT u.id INTO v_subject FROM auth.users u
            WHERE pg_catalog.lower(u.email::text) = v_email
            ORDER BY (u.email_confirmed_at IS NULL), u.created_at
            LIMIT 1;
    END IF;
    IF v_subject IS NULL THEN
        PERFORM public.share_link_audit(p_token_hash, 'admit_refused', v_uid, NULL, '{"reason":"no_account"}'::jsonb);
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'no_account');
    END IF;
    IF v_subject = v_uid THEN
        PERFORM public.share_link_audit(p_token_hash, 'admit_refused', v_uid, v_subject, '{"reason":"self"}'::jsonb);
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'self');
    END IF;

    -- Already admitted: no second use, even when the link has since filled up.
    IF EXISTS (SELECT 1 FROM public.share_link_admissions a WHERE a.token_hash = p_token_hash AND a.subject_id = v_subject) THEN
        RETURN pg_catalog.jsonb_build_object('ok', true, 'already', true, 'subject_id', v_subject);
    END IF;
    IF v_state = 'full' THEN
        PERFORM public.share_link_audit(p_token_hash, 'admit_refused', v_uid, v_subject, '{"reason":"full"}'::jsonb);
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'full');
    END IF;

    -- Max groups only hear A2A-linked people, so the owner<->visitor link must be accepted. Both consented: the owner
    -- by sharing the link, the visitor by pressing Join. A link either side revoked stays revoked.
    SELECT * INTO p FROM public.fluck_peer_links f
        WHERE least(f.requester_id, f.recipient_id) = least(v_uid, v_subject)
          AND greatest(f.requester_id, f.recipient_id) = greatest(v_uid, v_subject)
        FOR UPDATE;
    IF NOT FOUND THEN
        INSERT INTO public.fluck_peer_links (requester_id, recipient_id, status, responded_at)
            VALUES (v_uid, v_subject, 'accepted', now())
            ON CONFLICT DO NOTHING;
        IF NOT FOUND THEN
            -- A concurrent request created the pair row first; take it from there.
            SELECT * INTO p FROM public.fluck_peer_links f
                WHERE least(f.requester_id, f.recipient_id) = least(v_uid, v_subject)
                  AND greatest(f.requester_id, f.recipient_id) = greatest(v_uid, v_subject)
                FOR UPDATE;
        END IF;
    END IF;
    IF p.id IS NOT NULL THEN
        IF p.status = 'revoked' THEN
            PERFORM public.share_link_audit(p_token_hash, 'admit_refused', v_uid, v_subject, '{"reason":"peer_revoked"}'::jsonb);
            RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'peer_revoked');
        ELSIF p.status IN ('pending', 'declined') THEN
            UPDATE public.fluck_peer_links f
                SET status = 'accepted', responded_at = now(), origin = 'direct', org_suspended = false
                WHERE f.id = p.id;
        END IF;
    END IF;

    INSERT INTO public.share_link_admissions (token_hash, subject_id) VALUES (p_token_hash, v_subject);
    UPDATE public.share_links s SET uses = s.uses + 1, updated_at = now() WHERE s.token_hash = p_token_hash;
    PERFORM public.share_link_audit(p_token_hash, 'admit', v_uid, v_subject,
        pg_catalog.jsonb_build_object('peer', COALESCE(p.status, 'created')));
    RETURN pg_catalog.jsonb_build_object('ok', true, 'already', false, 'subject_id', v_subject);
END;
$$;
COMMENT ON FUNCTION public.share_link_admit(text, text) IS
    'Share-link registry: the link owner admits a visitor by email through an open link: makes the owner<->visitor '
    'fluck_peer_links row accepted (never over a revoked one), records the admission and counts one use per person. '
    'Errors: invalid, expired, revoked, full, no_account, self, peer_revoked, upgrade_required (a group link: use '
    'share_link_admit_group).';


REVOKE ALL ON FUNCTION public.share_link_admit_group(text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.share_link_admit_group(text,text) TO authenticated;
COMMENT ON FUNCTION public.share_link_admit_group(text,text) IS
    'Group-only, idempotent registry admission after durable hub capacity reservation. New peer grants use group_link '
    'scope (authenticated group envelopes only; no direct asks or task verbs); independently accepted direct peers retain their scope. '
    'Existing successful admissions replay after expiry/revocation to settle uncertain local commits.';

-- An explicit direct request acceptance retains its existing broader consent semantics.
CREATE OR REPLACE FUNCTION public.fluck_peer_respond(p_id uuid, p_accept boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    actor uuid := auth.uid();
    updated uuid;
BEGIN
    IF actor IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    IF p_id IS NULL OR p_accept IS NULL THEN
        RAISE EXCEPTION 'request_invalid' USING ERRCODE = 'P0001';
    END IF;
    UPDATE public.fluck_peer_links l
        SET status = CASE WHEN p_accept THEN 'accepted' ELSE 'declined' END,
            responded_at = now(), origin = CASE WHEN p_accept THEN 'direct' ELSE l.origin END,
            org_suspended = CASE WHEN p_accept THEN false ELSE l.org_suspended END
        WHERE l.id = p_id AND l.recipient_id = actor AND l.status = 'pending'
        RETURNING l.id INTO updated;
    IF updated IS NULL THEN
        RAISE EXCEPTION 'request_invalid' USING ERRCODE = 'P0001';
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.fluck_peer_respond(uuid,boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fluck_peer_respond(uuid,boolean) TO authenticated;
REVOKE ALL ON FUNCTION public.fluck_a2a_relation(uuid,uuid,text,text) FROM PUBLIC, anon, authenticated;

-- Older receiving Max builds must not authenticate a group-only relationship as ordinary
-- read-only peer access. The new receiver explicitly acknowledges envelope enforcement.
-- No default argument: PostgREST selects an exact signature by the request keys.
CREATE OR REPLACE FUNCTION public.fluck_a2a_consume_ticket(p_ticket text, p_instance_id text)
RETURNS TABLE (user_id uuid, email text, instance_id text, same_user boolean, source text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
#variable_conflict use_column
DECLARE
    actor uuid := auth.uid();
    from_user uuid;
    from_instance text;
    from_kind text;
    my_kind text;
    rel text;
BEGIN
    IF actor IS NULL OR p_instance_id IS NULL OR p_ticket IS NULL
       OR p_ticket !~ '^[A-Za-z0-9_-]{43}$' THEN
        RAISE EXCEPTION 'ticket_invalid' USING ERRCODE = 'P0001';
    END IF;
    UPDATE public.fluck_a2a_tickets t SET used_at = now()
        WHERE t.ticket_hash = pg_catalog.encode(extensions.digest(p_ticket, 'sha256'), 'hex')
          AND t.used_at IS NULL
          AND t.expires_at > now()
          AND t.target_user = actor
          AND t.target_instance = p_instance_id
        RETURNING t.issuer_id, t.issuer_instance INTO from_user, from_instance;
    IF from_user IS NULL THEN
        RAISE EXCEPTION 'ticket_invalid' USING ERRCODE = 'P0001';
    END IF;
    SELECT i.agent_kind INTO from_kind FROM public.fluck_web_instances i
        WHERE i.user_id = from_user AND i.instance_id = from_instance;
    SELECT i.agent_kind INTO my_kind FROM public.fluck_web_instances i
        WHERE i.user_id = actor AND i.instance_id = p_instance_id;
    rel := public.fluck_a2a_relation(from_user, actor, from_kind, my_kind);
    -- A group link adds group envelopes only, and this caller does not say it enforces that, so the link counts for
    -- nothing here. Two colleagues their organisation connects keep that read-only grant: sharing a group must not cut
    -- them off on an older Max.
    IF rel = 'group_link' THEN
        rel := CASE WHEN from_kind = my_kind
                     AND public.fluck_a2a_org_enabled()
                     AND NOT EXISTS (
                         SELECT 1 FROM public.fluck_peer_links l
                         WHERE l.org_suspended
                           AND least(l.requester_id, l.recipient_id) = least(from_user, actor)
                           AND greatest(l.requester_id, l.recipient_id) = greatest(from_user, actor))
                     AND public.fluck_a2a_shared_org(from_user, actor) IS NOT NULL
                    THEN 'org' END;
    END IF;
    IF rel IS NULL THEN
        RAISE EXCEPTION 'ticket_invalid' USING ERRCODE = 'P0001';
    END IF;
    RETURN QUERY
        SELECT u.id, u.email::text, from_instance, (from_user = actor), rel
        FROM auth.users u WHERE u.id = from_user;
END;
$$;
REVOKE ALL ON FUNCTION public.fluck_a2a_consume_ticket(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fluck_a2a_consume_ticket(text, text) TO authenticated;


CREATE OR REPLACE FUNCTION public.fluck_a2a_consume_ticket(p_ticket text, p_instance_id text, p_group_envelopes boolean)
RETURNS TABLE (user_id uuid, email text, instance_id text, same_user boolean, source text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
#variable_conflict use_column
DECLARE
    actor uuid := auth.uid();
    from_user uuid;
    from_instance text;
    from_kind text;
    my_kind text;
    rel text;
BEGIN
    IF p_group_envelopes IS DISTINCT FROM true OR actor IS NULL OR p_instance_id IS NULL OR p_ticket IS NULL
       OR p_ticket !~ '^[A-Za-z0-9_-]{43}$' THEN
        RAISE EXCEPTION 'ticket_invalid' USING ERRCODE = 'P0001';
    END IF;
    UPDATE public.fluck_a2a_tickets t SET used_at = now()
        WHERE t.ticket_hash = pg_catalog.encode(extensions.digest(p_ticket, 'sha256'), 'hex')
          AND t.used_at IS NULL
          AND t.expires_at > now()
          AND t.target_user = actor
          AND t.target_instance = p_instance_id
        RETURNING t.issuer_id, t.issuer_instance INTO from_user, from_instance;
    IF from_user IS NULL THEN
        RAISE EXCEPTION 'ticket_invalid' USING ERRCODE = 'P0001';
    END IF;
    SELECT i.agent_kind INTO from_kind FROM public.fluck_web_instances i
        WHERE i.user_id = from_user AND i.instance_id = from_instance;
    SELECT i.agent_kind INTO my_kind FROM public.fluck_web_instances i
        WHERE i.user_id = actor AND i.instance_id = p_instance_id;
    rel := public.fluck_a2a_relation(from_user, actor, from_kind, my_kind);
    IF rel IS NULL THEN
        RAISE EXCEPTION 'ticket_invalid' USING ERRCODE = 'P0001';
    END IF;
    RETURN QUERY
        SELECT u.id, u.email::text, from_instance, (from_user = actor), rel
        FROM auth.users u WHERE u.id = from_user;
END;
$$;
REVOKE ALL ON FUNCTION public.fluck_a2a_consume_ticket(text, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fluck_a2a_consume_ticket(text, text, boolean) TO authenticated;

-- Settlement cannot create a grant: after a local revoke/rotation the owner may only
-- recover an already committed admission from a lost response, even if registry
-- reconciliation has not yet revoked the central link row.
CREATE OR REPLACE FUNCTION public.share_link_settle_group(p_token_hash text, p_email text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    actor uuid := auth.uid();
    l public.share_links;
    subject uuid;
BEGIN
    IF actor IS NULL OR p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    END IF;
    SELECT * INTO l FROM public.share_links s WHERE s.token_hash = p_token_hash FOR UPDATE;
    IF NOT FOUND OR l.owner_id <> actor OR l.kind <> 'group' THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    END IF;
    SELECT u.id INTO subject FROM auth.users u
        WHERE pg_catalog.lower(u.email::text) = pg_catalog.lower(pg_catalog.btrim(COALESCE(p_email, '')))
        ORDER BY (u.email_confirmed_at IS NULL), u.created_at LIMIT 1;
    IF subject IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.share_link_admissions a WHERE a.token_hash = p_token_hash AND a.subject_id = subject
    ) THEN
        RETURN pg_catalog.jsonb_build_object('ok', true, 'already', true, 'subject_id', subject);
    END IF;
    RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'revoked');
END;
$$;
REVOKE ALL ON FUNCTION public.share_link_settle_group(text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.share_link_settle_group(text,text) TO authenticated;
