-- ============================================================================
-- Share-link registry: the central routing and revocation index for links a Max (or Optimist) pod hands out
-- (group invites, Brainstorm shares, file shares, published pages). Design: optimist docs/guest-links.md, 3.1 and 4.
--
-- Pods stay the source of truth for content and membership. This registry only answers, for a link token's sha256:
-- whose link is it, which instance serves it, what may the landing page show, and is it still open. The gateway
-- renders the landing from share_link_preview (anon key) without waking a pod; joins go to the owner's pod, which
-- calls share_link_admit as the owner; the visitor's pod asks share_link_admitted as the visitor.
--
--   * share_links: one row per link, keyed by sha256(token) hex. The token itself is never stored.
--   * share_link_admissions: who the owner admitted through a link (one use per person).
--   * share_link_events: append-only audit. Token refs are the first 12 hex of the hash, never the full hash;
--     detail holds reasons only, never content.
--
-- All three tables deny clients entirely (RLS on, no policies, no grants); everything goes through the SECURITY
-- DEFINER RPCs below, which run as the caller's own session (never a service role). Only share_link_preview is
-- anon-callable, and it returns registry metadata only: never an owner id or email, and for a link that is not
-- open only its state and kind.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Tables
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.share_links (
    token_hash   text PRIMARY KEY CHECK (token_hash ~ '^[0-9a-f]{64}$'),
    kind         text NOT NULL CHECK (kind IN ('group', 'brainstorm', 'page', 'share')),
    owner_id     uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    instance_id  text NOT NULL CHECK (instance_id ~ '^[A-Za-z0-9._:-]{1,128}$'),
    title        text NOT NULL DEFAULT '' CHECK (char_length(title) <= 120),
    inviter_name text NOT NULL DEFAULT '' CHECK (char_length(inviter_name) <= 60),
    max_uses     int CHECK (max_uses BETWEEN 1 AND 100000),
    uses         int NOT NULL DEFAULT 0,
    expires_at   timestamptz,
    revoked_at   timestamptz,
    created_at   timestamptz NOT NULL DEFAULT now(),
    updated_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_share_links_owner ON public.share_links (owner_id, created_at DESC);
COMMENT ON TABLE public.share_links IS
    'Share-link routing index (guest-links design 3.1): sha256 of a pod-issued link token -> owner, instance, kind, '
    'landing title and state. Never content, never the token. Clients have no access; reached only through the '
    'share_link_* definer RPCs.';

CREATE TABLE IF NOT EXISTS public.share_link_admissions (
    token_hash  text NOT NULL REFERENCES public.share_links(token_hash) ON DELETE CASCADE,
    subject_id  uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    admitted_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (token_hash, subject_id)
);
CREATE INDEX IF NOT EXISTS idx_share_link_admissions_subject ON public.share_link_admissions (subject_id);
COMMENT ON TABLE public.share_link_admissions IS
    'People a link owner admitted through a share link (share_link_admit); one row, and one counted use, per person. '
    'Read by share_link_admitted so the visitor''s pod can auto-accept the matching invite. Ids only, no content.';

CREATE TABLE IF NOT EXISTS public.share_link_events (
    id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    -- First 12 hex of the token hash: enough to correlate, never the full hash.
    token_ref  text NOT NULL CHECK (token_ref ~ '^[0-9a-f]{12}$'),
    event      text NOT NULL CHECK (event IN ('register', 'update', 'revoke', 'admit', 'admit_refused', 'admitted_check')),
    actor_id   uuid,
    subject_id uuid,
    at         timestamptz NOT NULL DEFAULT now(),
    detail     jsonb NOT NULL DEFAULT '{}'::jsonb
);
CREATE INDEX IF NOT EXISTS idx_share_link_events_ref ON public.share_link_events (token_ref, at DESC);
-- The per-owner hourly registration cap is a range scan on this.
CREATE INDEX IF NOT EXISTS idx_share_link_events_register ON public.share_link_events (actor_id, at DESC)
    WHERE event = 'register';
COMMENT ON TABLE public.share_link_events IS
    'Append-only audit of the share-link registry: register, update, revoke, admit, admit_refused, admitted_check. '
    'token_ref is a 12-hex hash prefix; detail carries reasons only, never content. Written only by the definer RPCs.';

ALTER TABLE public.share_links ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.share_link_admissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.share_link_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.share_links, public.share_link_admissions, public.share_link_events FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.share_links, public.share_link_admissions, public.share_link_events TO service_role;

-- ----------------------------------------------------------------------------
-- 2. Internals (no client access)
-- ----------------------------------------------------------------------------
/** Display text as stored: control characters removed, trimmed, cut to p_max characters. NULL reads as ''. */
CREATE OR REPLACE FUNCTION public.share_link_clean_text(p text, p_max int) RETURNS text
    LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
    SELECT pg_catalog.btrim(pg_catalog.left(pg_catalog.btrim(
               pg_catalog.regexp_replace(COALESCE(p, ''), '[[:cntrl:]]', '', 'g')), p_max));
$$;

/** One audit row. The full hash never reaches the log: only its first 12 hex. */
CREATE OR REPLACE FUNCTION public.share_link_audit(p_token_hash text, p_event text, p_actor uuid, p_subject uuid,
                                                   p_detail jsonb DEFAULT '{}'::jsonb) RETURNS void
    LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
    INSERT INTO public.share_link_events (token_ref, event, actor_id, subject_id, detail)
        VALUES (pg_catalog.left(p_token_hash, 12), p_event, p_actor, p_subject, COALESCE(p_detail, '{}'::jsonb));
$$;

/** open | expired | revoked | full, for a link row. */
CREATE OR REPLACE FUNCTION public.share_link_state(l public.share_links) RETURNS text
    LANGUAGE sql STABLE SET search_path = '' AS $$
    SELECT CASE WHEN l.revoked_at IS NOT NULL THEN 'revoked'
                WHEN l.expires_at IS NOT NULL AND l.expires_at <= now() THEN 'expired'
                WHEN l.max_uses IS NOT NULL AND l.uses >= l.max_uses THEN 'full'
                ELSE 'open' END;
$$;

REVOKE ALL ON FUNCTION public.share_link_clean_text(text, int),
    public.share_link_audit(text, text, uuid, uuid, jsonb),
    public.share_link_state(public.share_links) FROM PUBLIC, anon, authenticated;
COMMENT ON FUNCTION public.share_link_clean_text(text, int) IS
    'Share-link registry internal: strips control characters, trims and caps display text. No client access.';
COMMENT ON FUNCTION public.share_link_audit(text, text, uuid, uuid, jsonb) IS
    'Share-link registry internal: appends one share_link_events row with a 12-hex token ref. No client access.';
COMMENT ON FUNCTION public.share_link_state(public.share_links) IS
    'Share-link registry internal: open/expired/revoked/full for a link row (revoked wins, then expired, then full).';

-- ----------------------------------------------------------------------------
-- 3. RPCs
-- ----------------------------------------------------------------------------

-- Register (or refresh) one of the caller's links. Called by the owner's Max, as the owner.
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
    -- The instance must be one of the caller's own (heartbeated by their pod; rows are kept while a pod sleeps), so a
    -- link only ever routes to its owner's pod. Checked on insert and on refresh alike, before the token is looked up.
    IF NOT EXISTS (SELECT 1 FROM public.fluck_web_instances w WHERE w.user_id = v_uid AND w.instance_id = p_instance_id) THEN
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
    'Share-link registry: the caller registers (or refreshes) one of their own links by token sha256. Routing index '
    'only, never content. The instance must be one of the caller''s fluck_web_instances. Refuses invalid, '
    'instance_unknown, token_taken, revoked and rate_limited (500 active links, 200 registrations an hour per owner).';

-- Edit or revoke one of the caller's links. A revoke is final.
CREATE OR REPLACE FUNCTION public.share_link_update(p_token_hash text, p_title text DEFAULT NULL,
                                                    p_expires_at timestamptz DEFAULT NULL, p_max_uses int DEFAULT NULL,
                                                    p_revoke boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    v_uid uuid := auth.uid();
    l public.share_links;
BEGIN
    IF v_uid IS NULL OR p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'not_found');
    END IF;
    SELECT * INTO l FROM public.share_links s WHERE s.token_hash = p_token_hash FOR UPDATE;
    -- Someone else's link and no link give the same answer.
    IF NOT FOUND OR l.owner_id <> v_uid THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'not_found');
    END IF;
    IF l.revoked_at IS NOT NULL THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'revoked');
    END IF;
    IF COALESCE(p_revoke, false) THEN
        UPDATE public.share_links s SET revoked_at = now(), updated_at = now() WHERE s.token_hash = p_token_hash;
        PERFORM public.share_link_audit(p_token_hash, 'revoke', v_uid, NULL, '{}'::jsonb);
        RETURN pg_catalog.jsonb_build_object('ok', true);
    END IF;
    IF p_max_uses IS NOT NULL AND (p_max_uses < 1 OR p_max_uses > 100000) THEN
        RETURN pg_catalog.jsonb_build_object('ok', false, 'error', 'invalid');
    END IF;
    UPDATE public.share_links s
        SET title = CASE WHEN p_title IS NULL THEN s.title ELSE public.share_link_clean_text(p_title, 120) END,
            expires_at = COALESCE(p_expires_at, s.expires_at),
            max_uses = COALESCE(p_max_uses, s.max_uses),
            updated_at = now()
        WHERE s.token_hash = p_token_hash;
    PERFORM public.share_link_audit(p_token_hash, 'update', v_uid, NULL, pg_catalog.jsonb_build_object(
        'title', p_title IS NOT NULL, 'expires_at', p_expires_at IS NOT NULL, 'max_uses', p_max_uses IS NOT NULL));
    RETURN pg_catalog.jsonb_build_object('ok', true);
END;
$$;
COMMENT ON FUNCTION public.share_link_update(text, text, timestamptz, int, boolean) IS
    'Share-link registry: the owner edits title/expiry/cap or revokes (final) one of their links. NULL arguments keep '
    'the stored value. Not found and not the owner answer the same (not_found).';

-- The landing page's view of a link, for the gateway (anon key) before anyone signs in.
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
    v_state := public.share_link_state(l);
    IF v_state <> 'open' THEN
        RETURN pg_catalog.jsonb_build_object('state', v_state, 'kind', l.kind);
    END IF;
    RETURN pg_catalog.jsonb_build_object('state', v_state, 'kind', l.kind, 'title', l.title,
        'inviter_name', l.inviter_name, 'instance_id', l.instance_id, 'expires_at', l.expires_at);
END;
$$;
COMMENT ON FUNCTION public.share_link_preview(text) IS
    'Share-link registry: landing-page metadata for a token sha256 (anon-callable). Open links: state, kind, title, '
    'inviter first name, instance, expiry. Other states: state and kind only. Never an owner id or email.';

-- The owner's pod admits a visitor (by email) who pressed Join on the gateway's landing page.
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
            UPDATE public.fluck_peer_links f SET status = 'accepted', responded_at = now() WHERE f.id = p.id;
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
    'Errors: invalid, expired, revoked, full, no_account, self, peer_revoked.';

-- The visitor's pod asks, as the visitor, whether the owner admitted them through a link.
CREATE OR REPLACE FUNCTION public.share_link_admitted(p_token_hash text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    v_uid uuid := auth.uid();
    l public.share_links;
BEGIN
    IF v_uid IS NULL OR p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
        RETURN pg_catalog.jsonb_build_object('admitted', false);
    END IF;
    SELECT s.* INTO l FROM public.share_links s
        JOIN public.share_link_admissions a ON a.token_hash = s.token_hash AND a.subject_id = v_uid
        WHERE s.token_hash = p_token_hash AND s.revoked_at IS NULL;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('admitted', false);
    END IF;
    PERFORM public.share_link_audit(p_token_hash, 'admitted_check', v_uid, v_uid, '{}'::jsonb);
    RETURN pg_catalog.jsonb_build_object('admitted', true, 'owner_id', l.owner_id, 'kind', l.kind);
END;
$$;
COMMENT ON FUNCTION public.share_link_admitted(text) IS
    'Share-link registry: whether the caller holds an admission for a (not revoked) link, with the owner id and kind, '
    'so the visitor''s pod can auto-accept the matching invite. Routing index only, never content.';

-- ----------------------------------------------------------------------------
-- 4. Grants (the event trigger from 20260908000000 already strips PUBLIC/anon; restated here)
-- ----------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.share_link_register(text, text, text, text, timestamptz, int),
    public.share_link_update(text, text, timestamptz, int, boolean), public.share_link_preview(text),
    public.share_link_admit(text, text), public.share_link_admitted(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.share_link_register(text, text, text, text, timestamptz, int),
    public.share_link_update(text, text, timestamptz, int, boolean), public.share_link_admit(text, text),
    public.share_link_admitted(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.share_link_preview(text) TO anon, authenticated, service_role;
