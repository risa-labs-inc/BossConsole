-- ============================================================================
-- Marketplace skills: an optional set-up message from the publisher ("Add the AI service secret in Vault with client
-- id `ai-service` to use this skill."). Max shows it in the installer's own chat right after an install, as a notice
-- attributed to the publisher; it is never given to the model.
--
-- Stored per VERSION, like name, summary and description: a new version can change it, it goes through review with the
-- rest of the version (marketplace_pending shows it through marketplace_version_json), and a live listing keeps serving
-- its approved version's message while a newer one waits.
--
-- Rules: plain text with light markdown, 1 to 1000 characters after trimming (blank is NULL), line breaks and tabs
-- allowed, no other control or invisible characters. Skills only. Only the listing's publisher writes a version (both
-- submit paths refuse anyone else with slug_taken), and the version table has no client grants, so only the publisher
-- ever sets it.
--
-- Bundles: the message is NOT a boss.json key. Released Max refuses a bundle whose boss.json has an unknown key, so
-- putting it there would break every existing install of such a listing. The marketplace-bundle edge function takes it
-- from the upload's x-boss-setup-message header instead and passes it to marketplace_submit_bundle.
--
-- Bodies are restated from their latest definitions with only the setup message added:
--   marketplace_version_json, marketplace_submit_bundle, marketplace_install_v2 (20261116195000),
--   marketplace_submit (20261126220000), marketplace_auto_install_skills, marketplace_auto_install_fetch (20261116200000).
-- install_v2 and auto_install_fetch add the key only when set, so their answers are unchanged for every other version.
-- PRE-DEPLOY: no backfill (NULL is "no message"). Deploy the marketplace-bundle function after this migration.
-- ============================================================================
BEGIN;

ALTER TABLE public.marketplace_versions
    ADD COLUMN setup_message text CHECK (setup_message IS NULL OR pg_catalog.char_length(setup_message) BETWEEN 1 AND 1000);

-- The stored form: CRLF and CR become LF, outer whitespace trimmed, blank is NULL.
CREATE FUNCTION public.marketplace_norm_setup_message(p text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
    SELECT NULLIF(pg_catalog.btrim(pg_catalog.replace(pg_catalog.replace(p, E'\r\n', E'\n'), E'\r', E'\n'), E' \t\n'), '');
$$;
REVOKE ALL ON FUNCTION public.marketplace_norm_setup_message(text) FROM PUBLIC, anon, authenticated, service_role;

-- Whether a normalised message may be stored: NULL, or up to 1000 characters with no control (but LF and tab) or invisible characters.
CREATE FUNCTION public.marketplace_setup_message_ok(p text)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
    SELECT p IS NULL OR (pg_catalog.char_length(p) <= 1000
        AND p !~ '[\u0001-\u0008\u000B\u000C\u000E-\u001F\u007F-\u009F]'
        AND NOT public.marketplace_has_invisible(p));
$$;
REVOKE ALL ON FUNCTION public.marketplace_setup_message_ok(text) FROM PUBLIC, anon, authenticated, service_role;

-- ----------------------------------------------------------------------------
-- Version JSON: the message beside the description (publisher, reviewers, anyone who may see the listing).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.marketplace_version_json(v public.marketplace_versions, p_with_content boolean)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = '' AS $$
    SELECT pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
        'id', v.id, 'version', v.version, 'name', v.name, 'summary', v.summary, 'description', v.description,
        'setup_message', v.setup_message,
        'publisher_name', v.publisher_name, 'created_at', v.created_at, 'decision', v.decision, 'reason', v.reason,
        'category', v.category, 'tags', pg_catalog.to_jsonb(v.tags),
        'connector_type', COALESCE(v.connector_type, CASE WHEN v.manifest IS NULL AND v.content ? 'url' THEN 'mcp' END),
        'bundle_sha256', v.bundle_sha256, 'bundle_size', v.bundle_size,
        'allowed_agents', pg_catalog.to_jsonb(v.allowed_agents),
        'restricted_to', CASE WHEN pg_catalog.cardinality(v.allowed_agents) > 0 THEN public.marketplace_restricted_to(v.allowed_agents) END,
        'content', CASE WHEN p_with_content THEN v.content END,
        'manifest', CASE WHEN p_with_content THEN v.manifest END))
$$;

-- ----------------------------------------------------------------------------
-- Legacy submit: p_setup_message (named, defaulted, so existing callers are unchanged).
-- ----------------------------------------------------------------------------
DROP FUNCTION public.marketplace_submit(public.marketplace_kind, text, text, text, text, text, jsonb, boolean, text, text[]);
CREATE FUNCTION public.marketplace_submit(p_kind public.marketplace_kind, p_slug text, p_name text, p_summary text,
    p_description text, p_publisher_name text, p_content jsonb, p_skip_review boolean DEFAULT false,
    p_category text DEFAULT NULL, p_tags text[] DEFAULT NULL, p_setup_message text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    me uuid := auth.uid();
    skip boolean := COALESCE(p_skip_review, false) OR public.marketplace_open_publishing();
    l public.marketplace_listings%ROWTYPE;
    live_decision text;
    next_version int;
    vid uuid;
    cat text := NULLIF(pg_catalog.btrim(COALESCE(p_category, '')), '');
    new_tags text[] := public.marketplace_norm_tags(p_tags);
    setup text := public.marketplace_norm_setup_message(p_setup_message);
BEGIN
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('marketplace_submit:' || me::text, 0));
    IF me IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    IF COALESCE(p_skip_review, false) AND NOT public.marketplace_can_skip_review() AND NOT public.marketplace_open_publishing() THEN
        RAISE EXCEPTION 'review_skip_not_allowed' USING ERRCODE = '42501';
    END IF;
    PERFORM public.marketplace_validate(p_kind, p_slug, p_name, p_summary, COALESCE(p_description, ''), p_publisher_name, p_content);
    IF NOT public.marketplace_setup_message_ok(setup) OR (setup IS NOT NULL AND p_kind <> 'skill') THEN
        RAISE EXCEPTION 'invalid_setup_message' USING ERRCODE = '22023';
    END IF;
    IF cat IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.marketplace_categories c WHERE c.slug = cat) THEN
        RAISE EXCEPTION 'invalid_category' USING ERRCODE = '22023';
    END IF;
    -- Platform admins and trusted publishers have no daily cap; everyone else gets 20 a day.
    IF NOT public.marketplace_can_skip_review() AND (SELECT pg_catalog.count(*) FROM public.marketplace_versions
            WHERE created_by = me AND created_at > now() - interval '1 day') >= public.platform_limit_number('marketplaceSubmissionsPerDay', 20) THEN
        RAISE EXCEPTION 'submission_rate_limited' USING ERRCODE = 'P0001';
    END IF;
    INSERT INTO public.marketplace_listings (kind, slug, publisher_id)
        VALUES (p_kind, p_slug, me) ON CONFLICT (slug) DO NOTHING;
    SELECT * INTO l FROM public.marketplace_listings WHERE slug = p_slug FOR UPDATE;
    IF l.publisher_id <> me THEN
        RAISE EXCEPTION 'slug_taken' USING ERRCODE = 'P0001';
    END IF;
    IF l.kind <> p_kind THEN
        RAISE EXCEPTION 'kind_mismatch' USING ERRCODE = 'P0001';
    END IF;
    IF l.status = 'suspended' THEN
        RAISE EXCEPTION 'listing_suspended' USING ERRCODE = 'P0001';
    END IF;
    UPDATE public.marketplace_versions SET decision = 'superseded', decided_at = now()
        WHERE id = l.pending_version_id AND decision IS NULL;
    SELECT COALESCE(pg_catalog.max(version), 0) + 1 INTO next_version
        FROM public.marketplace_versions WHERE listing_id = l.id;
    INSERT INTO public.marketplace_versions (listing_id, version, name, summary, description, publisher_name, content, created_by,
                                             decision, decided_by, decided_at, category, tags, setup_message)
        VALUES (l.id, next_version, p_name, p_summary, COALESCE(p_description, ''), pg_catalog.btrim(p_publisher_name), p_content, me,
                CASE WHEN skip THEN 'unreviewed' END, CASE WHEN skip THEN me END, CASE WHEN skip THEN now() END, cat, new_tags, setup)
        RETURNING id INTO vid;
    IF skip THEN
        UPDATE public.marketplace_listings SET live_version_id = vid, pending_version_id = NULL, review_note = NULL,
            status = 'live', updated_at = now() WHERE id = l.id;
        INSERT INTO public.platform_audit_log (actor, action, detail)
            VALUES (me, 'marketplace.publish_unreviewed',
                    pg_catalog.jsonb_build_object('slug', l.slug, 'kind', l.kind, 'version', next_version));
        RETURN pg_catalog.jsonb_build_object('slug', l.slug, 'version', next_version, 'status', 'live', 'reviewed', false);
    END IF;
    UPDATE public.marketplace_listings SET pending_version_id = vid, review_note = NULL, updated_at = now(),
        -- A live listing keeps serving its live version; anything else (rejected, withdrawn) waits for review unlisted.
        status = (CASE WHEN l.status = 'live' THEN 'live' ELSE 'pending_review' END)::public.marketplace_status
        WHERE id = l.id;
    INSERT INTO public.platform_audit_log (actor, action, detail)
        VALUES (me, 'marketplace.submit', pg_catalog.jsonb_build_object('slug', l.slug, 'kind', l.kind, 'version', next_version));
    SELECT v.decision INTO live_decision FROM public.marketplace_versions v WHERE v.id = l.live_version_id;
    RETURN pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('slug', l.slug, 'version', next_version,
        'status', 'pending_review', 'reviewed', CASE WHEN l.live_version_id IS NOT NULL THEN live_decision = 'approved' END));
END;
$$;
REVOKE ALL ON FUNCTION public.marketplace_submit(public.marketplace_kind, text, text, text, text, text, jsonb, boolean, text, text[], text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.marketplace_submit(public.marketplace_kind, text, text, text, text, text, jsonb, boolean, text, text[], text) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- Bundle submit (service-only): p_setup_message from the edge function's header. A refusal is {"error": code}.
-- ----------------------------------------------------------------------------
DROP FUNCTION public.marketplace_submit_bundle(uuid, jsonb, text, text, int, boolean);
CREATE FUNCTION public.marketplace_submit_bundle(p_user uuid, p_manifest jsonb, p_bundle_path text, p_sha256 text, p_size int,
    p_skip_review boolean DEFAULT false, p_setup_message text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    me uuid := p_user;
    pre jsonb;
    v_kind public.marketplace_kind;
    ctype text;
    scripts boolean;
    agents text[];
    skip boolean;
    l public.marketplace_listings%ROWTYPE;
    live_decision text;
    next_version int;
    vid uuid;
    v_slug text;
    cat text;
    new_tags text[];
    setup text := public.marketplace_norm_setup_message(p_setup_message);
BEGIN
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('marketplace_submit:' || p_user::text, 0));
    IF me IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    pre := public.marketplace_bundle_precheck(me, p_manifest, p_skip_review);
    IF pre ? 'error' THEN
        RETURN pre;
    END IF;
    IF NOT public.marketplace_setup_message_ok(setup) OR (setup IS NOT NULL AND p_manifest->>'kind' IS DISTINCT FROM 'skill') THEN
        RETURN pg_catalog.jsonb_build_object('error', 'invalid_setup_message');
    END IF;
    IF p_size IS NOT NULL AND p_size > 10 * 1024 * 1024 THEN
        RETURN pg_catalog.jsonb_build_object('error', 'bundle_too_large');
    END IF;
    IF p_sha256 IS NULL OR p_sha256 !~ '^[0-9a-f]{64}$' OR p_size IS NULL OR p_size < 1
       OR p_bundle_path IS DISTINCT FROM 'bundles/' || me::text || '/' || p_sha256 || '.zip' THEN
        RETURN pg_catalog.jsonb_build_object('error', 'invalid_bundle');
    END IF;

    v_kind := (p_manifest->>'kind')::public.marketplace_kind;
    v_slug := p_manifest->>'slug';
    ctype := p_manifest->'connector'->>'type';
    scripts := COALESCE(ctype = 'scripts', false);
    cat := NULLIF(pg_catalog.btrim(COALESCE(p_manifest->>'category', '')), '');
    new_tags := public.marketplace_norm_tags(ARRAY(SELECT pg_catalog.jsonb_array_elements_text(
        COALESCE(NULLIF(p_manifest->'tags', 'null'::jsonb), '[]'::jsonb))));
    agents := ARRAY(SELECT DISTINCT ON (x.a) x.a FROM pg_catalog.jsonb_array_elements_text(
        COALESCE(p_manifest->'visibility'->'agents', '[]'::jsonb)) WITH ORDINALITY AS x(a, ord) ORDER BY x.a, x.ord);
    skip := NOT scripts AND (COALESCE(p_skip_review, false) OR public.marketplace_open_publishing());

    -- Every refusal below concerns a listing that already existed, so nothing is left behind by returning it. The precheck
    -- looked at the listing without a lock; this settles a slug another user took in between.
    INSERT INTO public.marketplace_listings (kind, slug, publisher_id)
        VALUES (v_kind, v_slug, me) ON CONFLICT (slug) DO NOTHING;
    SELECT * INTO l FROM public.marketplace_listings WHERE slug = v_slug FOR UPDATE;
    IF l.publisher_id <> me THEN
        RETURN pg_catalog.jsonb_build_object('error', 'slug_taken');
    END IF;
    IF l.kind <> v_kind THEN
        RETURN pg_catalog.jsonb_build_object('error', 'kind_mismatch');
    END IF;
    IF l.status = 'suspended' THEN
        RETURN pg_catalog.jsonb_build_object('error', 'listing_suspended');
    END IF;
    UPDATE public.marketplace_versions SET decision = 'superseded', decided_at = now()
        WHERE id = l.pending_version_id AND decision IS NULL;
    SELECT COALESCE(pg_catalog.max(version), 0) + 1 INTO next_version
        FROM public.marketplace_versions WHERE listing_id = l.id;
    INSERT INTO public.marketplace_versions (listing_id, version, name, summary, description, publisher_name, content, created_by,
                                             decision, decided_by, decided_at, category, tags,
                                             manifest, connector_type, bundle_path, bundle_sha256, bundle_size, allowed_agents, setup_message)
        VALUES (l.id, next_version, p_manifest->>'name', p_manifest->>'summary', COALESCE(p_manifest->>'description', ''),
                pg_catalog.btrim(p_manifest->>'publisher_name'), '{}'::jsonb, me,
                CASE WHEN skip THEN 'unreviewed' END, CASE WHEN skip THEN me END, CASE WHEN skip THEN now() END, cat, new_tags,
                p_manifest, ctype, p_bundle_path, p_sha256, p_size, agents, setup)
        RETURNING id INTO vid;
    IF skip THEN
        UPDATE public.marketplace_listings SET live_version_id = vid, pending_version_id = NULL, review_note = NULL,
            status = 'live', updated_at = now() WHERE id = l.id;
        INSERT INTO public.platform_audit_log (actor, action, detail)
            VALUES (me, 'marketplace.publish_unreviewed',
                    pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('slug', l.slug, 'kind', l.kind,
                        'version', next_version, 'bundle', true, 'connector_type', ctype)));
        RETURN pg_catalog.jsonb_build_object('slug', l.slug, 'version', next_version, 'status', 'live', 'reviewed', false);
    END IF;
    UPDATE public.marketplace_listings SET pending_version_id = vid, review_note = NULL, updated_at = now(),
        -- A live listing keeps serving its live version; anything else (rejected, withdrawn) waits for review unlisted.
        status = (CASE WHEN l.status = 'live' THEN 'live' ELSE 'pending_review' END)::public.marketplace_status
        WHERE id = l.id;
    INSERT INTO public.platform_audit_log (actor, action, detail)
        VALUES (me, 'marketplace.submit', pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('slug', l.slug,
            'kind', l.kind, 'version', next_version, 'bundle', true, 'connector_type', ctype)));
    SELECT v.decision INTO live_decision FROM public.marketplace_versions v WHERE v.id = l.live_version_id;
    RETURN pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('slug', l.slug, 'version', next_version,
        'status', 'pending_review', 'reviewed', CASE WHEN l.live_version_id IS NOT NULL THEN live_decision = 'approved' END));
END;
$$;
REVOKE ALL ON FUNCTION public.marketplace_submit_bundle(uuid, jsonb, text, text, int, boolean, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.marketplace_submit_bundle(uuid, jsonb, text, text, int, boolean, text) TO service_role;

-- ----------------------------------------------------------------------------
-- What an installer gets: the live version's message, only when it has one.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.marketplace_install_v2(p_slug text, p_agent text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    me uuid := auth.uid();
    l public.marketplace_listings%ROWTYPE;
    v public.marketplace_versions%ROWTYPE;
    code text;
    inserted boolean;
BEGIN
    IF me IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO l FROM public.marketplace_listings WHERE slug = p_slug AND status = 'live';
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('error', 'not_found');
    END IF;
    SELECT * INTO v FROM public.marketplace_versions WHERE id = l.live_version_id;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('error', 'not_found');
    END IF;
    code := public.marketplace_install_check(me, v, p_agent);
    IF code IS NOT NULL THEN
        RETURN pg_catalog.jsonb_build_object('error', code);
    END IF;
    INSERT INTO public.marketplace_installs (listing_id, user_id, version_id)
        VALUES (l.id, me, v.id)
        ON CONFLICT (listing_id, user_id) DO UPDATE SET version_id = excluded.version_id, installed_at = now()
        RETURNING (xmax = 0) INTO inserted;
    IF inserted THEN
        UPDATE public.marketplace_listings SET install_count = install_count + 1 WHERE id = l.id;
    END IF;
    RETURN pg_catalog.jsonb_build_object('slug', l.slug, 'kind', l.kind, 'version', v.version, 'name', v.name,
        'summary', v.summary, 'reviewed', v.decision = 'approved',
        'connector_type', COALESCE(v.connector_type, CASE WHEN v.manifest IS NULL AND v.content ? 'url' THEN 'mcp' END),
        'manifest', v.manifest, 'content', v.content, 'bundle_path', v.bundle_path, 'bundle_sha256', v.bundle_sha256,
        'bundle_size', v.bundle_size, 'allowed_agents', pg_catalog.to_jsonb(v.allowed_agents))
        || CASE WHEN v.setup_message IS NOT NULL THEN pg_catalog.jsonb_build_object('setup_message', v.setup_message) ELSE '{}'::jsonb END;
END;
$$;

CREATE OR REPLACE FUNCTION public.marketplace_auto_install_skills(p_plugin_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    me uuid := auth.uid();
BEGIN
    IF me IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    IF NOT public.marketplace_can_use_plugin(me, p_plugin_id) THEN
        RAISE EXCEPTION 'Permission denied' USING ERRCODE = '42501';
    END IF;
    RETURN pg_catalog.jsonb_build_object('skills', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
                   'slug', l.slug, 'name', v.name, 'summary', v.summary, 'version', v.version,
                   'reviewed', v.decision = 'approved', 'bundle', v.bundle_path IS NOT NULL,
                   'markdown', CASE WHEN v.bundle_path IS NULL THEN v.content->>'markdown' END,
                   'bundle_sha256', v.bundle_sha256, 'bundle_size', v.bundle_size,
                   'setup_message', v.setup_message)) ORDER BY l.slug)
        FROM public.marketplace_auto_installs a
        JOIN public.marketplace_listings l ON l.id = a.listing_id
        JOIN public.marketplace_versions v ON v.id = l.live_version_id
        WHERE a.plugin_id = p_plugin_id AND l.status = 'live' AND l.kind = 'skill'
          AND public.marketplace_install_check(me, v, p_plugin_id) IS NULL), '[]'::jsonb));
END;
$$;

CREATE OR REPLACE FUNCTION public.marketplace_auto_install_fetch(p_slug text, p_plugin_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    me uuid := auth.uid();
    l public.marketplace_listings%ROWTYPE;
    v public.marketplace_versions%ROWTYPE;
    code text;
BEGIN
    IF me IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    IF NOT public.marketplace_can_use_plugin(me, p_plugin_id) THEN
        RAISE EXCEPTION 'Permission denied' USING ERRCODE = '42501';
    END IF;
    SELECT l2.* INTO l FROM public.marketplace_listings l2
        JOIN public.marketplace_auto_installs a ON a.listing_id = l2.id
        WHERE l2.slug = p_slug AND l2.status = 'live' AND l2.kind = 'skill' AND a.plugin_id = p_plugin_id;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('error', 'not_found');
    END IF;
    SELECT * INTO v FROM public.marketplace_versions WHERE id = l.live_version_id;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('error', 'not_found');
    END IF;
    code := public.marketplace_install_check(me, v, p_plugin_id);
    IF code IS NOT NULL THEN
        RETURN pg_catalog.jsonb_build_object('error', code);
    END IF;
    RETURN pg_catalog.jsonb_build_object('slug', l.slug, 'kind', l.kind, 'version', v.version, 'name', v.name,
        'summary', v.summary, 'reviewed', v.decision = 'approved',
        'connector_type', COALESCE(v.connector_type, CASE WHEN v.manifest IS NULL AND v.content ? 'url' THEN 'mcp' END),
        'manifest', v.manifest, 'content', v.content, 'bundle_path', v.bundle_path, 'bundle_sha256', v.bundle_sha256,
        'bundle_size', v.bundle_size, 'allowed_agents', pg_catalog.to_jsonb(v.allowed_agents))
        || CASE WHEN v.setup_message IS NOT NULL THEN pg_catalog.jsonb_build_object('setup_message', v.setup_message) ELSE '{}'::jsonb END;
END;
$$;

COMMIT;
