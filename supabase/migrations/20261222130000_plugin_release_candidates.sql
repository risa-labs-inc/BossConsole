-- ============================================================================
-- Release candidates for the plugin store
--
-- CI uploads the jar it built while the tests are still running. The jar is a
-- candidate: consumers that hold its id can fetch it and prepare for it, but it
-- is not a version. Green tests promote it, red tests withdraw it.
--
-- Candidates live in their own table and never in plugin_versions, so no read of
-- the catalogue (latest, list, search, detail, download by version) can return
-- one, whatever its filters. Promote inserts the plugin_versions row from the
-- candidate's stored object, already finalized and signed, in one transaction.
--
-- States: uploading -> ready -> promoted, or uploading|ready -> withdrawn.
--
-- Everything here is service_role only: the edge function has already
-- authenticated the caller and checked the right to publish the plugin.
-- ============================================================================

CREATE TABLE public.plugin_release_candidates (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    plugin_id       uuid NOT NULL REFERENCES public.plugins(id) ON DELETE CASCADE,
    version         text NOT NULL CHECK (version ~ '^[0-9]+\.[0-9]+\.[0-9]+$'),
    sha256          text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    jar_size        bigint NOT NULL CHECK (jar_size > 0),
    repo            text NOT NULL CHECK (char_length(repo) <= 200),
    commit_sha      text NOT NULL CHECK (commit_sha ~ '^[0-9a-f]{40}$'),
    merged_at       timestamptz,
    jar_path        text NOT NULL UNIQUE,
    state           text NOT NULL DEFAULT 'uploading'
                    CHECK (state IN ('uploading', 'ready', 'promoted', 'withdrawn')),
    -- The parts of plugin.json that promote writes to the catalogue, read from the verified jar.
    manifest        jsonb,
    withdraw_reason text CHECK (withdraw_reason IN
                    ('tests_failed', 'build_failed', 'superseded', 'cancelled', 'manual', 'expired')),
    version_id      uuid REFERENCES public.plugin_versions(id) ON DELETE SET NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    ready_at        timestamptz,
    expires_at      timestamptz,
    promoted_at     timestamptz,
    withdrawn_at    timestamptz,
    CHECK (state NOT IN ('ready', 'promoted') OR (manifest IS NOT NULL AND ready_at IS NOT NULL)),
    CHECK ((state = 'withdrawn') = (withdraw_reason IS NOT NULL))
);

ALTER TABLE public.plugin_release_candidates OWNER TO postgres;

COMMENT ON TABLE public.plugin_release_candidates IS
    'Plugin store: jars published as candidates while their tests run. Never served as a version; promote creates the version.';

-- One live candidate per build. A withdrawn one does not block building the same commit again.
CREATE UNIQUE INDEX plugin_release_candidates_live_build
    ON public.plugin_release_candidates (plugin_id, version, sha256, commit_sha)
    WHERE state <> 'withdrawn';
CREATE INDEX plugin_release_candidates_by_state
    ON public.plugin_release_candidates (plugin_id, state, created_at DESC);

ALTER TABLE public.plugin_release_candidates ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.plugin_release_candidates FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.plugin_release_candidates TO service_role;

-- ----------------------------------------------------------------------------
-- Create, or return the live candidate for the same build.
-- Also closes this plugin's abandoned candidates (uploads never finished within
-- a day, ready ones past their expiry) and returns their paths for deletion.
-- ----------------------------------------------------------------------------
CREATE FUNCTION public.plugin_candidate_create(
    p_plugin_uuid uuid,
    p_version text,
    p_sha256 text,
    p_jar_size bigint,
    p_repo text,
    p_commit text,
    p_merged_at timestamptz DEFAULT NULL
) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
    v_plugin_id text;
    v_id uuid := pg_catalog.gen_random_uuid();
    v_removed jsonb;
    c public.plugin_release_candidates%ROWTYPE;
BEGIN
    SELECT plugin_id INTO v_plugin_id FROM public.plugins WHERE id = p_plugin_uuid AND kind = 'plugin';
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('error', 'plugin_not_found');
    END IF;

    WITH closed AS (
        UPDATE public.plugin_release_candidates
           SET state = 'withdrawn', withdraw_reason = 'expired', withdrawn_at = pg_catalog.now()
         WHERE plugin_id = p_plugin_uuid
           AND ((state = 'uploading' AND created_at < pg_catalog.now() - interval '24 hours')
             OR (state = 'ready' AND expires_at <= pg_catalog.now()))
        RETURNING jar_path
    )
    SELECT COALESCE(pg_catalog.jsonb_agg(jar_path), '[]'::jsonb) INTO v_removed FROM closed;

    SELECT * INTO c FROM public.plugin_release_candidates
     WHERE plugin_id = p_plugin_uuid AND version = p_version AND sha256 = p_sha256
       AND commit_sha = p_commit AND state <> 'withdrawn';
    IF FOUND THEN
        RETURN pg_catalog.jsonb_build_object('candidate', pg_catalog.to_jsonb(c), 'created', false, 'removed', v_removed);
    END IF;

    IF EXISTS (SELECT 1 FROM public.plugin_versions WHERE plugin_id = p_plugin_uuid AND version = p_version) THEN
        RETURN pg_catalog.jsonb_build_object('error', 'version_exists', 'removed', v_removed);
    END IF;

    INSERT INTO public.plugin_release_candidates
        (id, plugin_id, version, sha256, jar_size, repo, commit_sha, merged_at, jar_path)
    VALUES (v_id, p_plugin_uuid, p_version, p_sha256, p_jar_size, p_repo, p_commit, p_merged_at,
            'candidates/' || v_plugin_id || '/' || p_version || '/' || v_id::text || '.jar')
    ON CONFLICT (plugin_id, version, sha256, commit_sha) WHERE state <> 'withdrawn' DO NOTHING
    RETURNING * INTO c;
    IF NOT FOUND THEN
        -- A concurrent call for the same build won. Its row is committed, so it is visible now.
        SELECT * INTO STRICT c FROM public.plugin_release_candidates
         WHERE plugin_id = p_plugin_uuid AND version = p_version AND sha256 = p_sha256
           AND commit_sha = p_commit AND state <> 'withdrawn';
        RETURN pg_catalog.jsonb_build_object('candidate', pg_catalog.to_jsonb(c), 'created', false, 'removed', v_removed);
    END IF;
    RETURN pg_catalog.jsonb_build_object('candidate', pg_catalog.to_jsonb(c), 'created', true, 'removed', v_removed);
END;
$$;

-- ----------------------------------------------------------------------------
-- uploading -> ready. The edge function has hashed the stored bytes itself.
-- 'changed' tells the caller whether this call made the transition, so a repeat
-- does not announce the candidate twice.
-- ----------------------------------------------------------------------------
CREATE FUNCTION public.plugin_candidate_ready(
    p_candidate_id uuid,
    p_sha256 text,
    p_jar_size bigint,
    p_manifest jsonb
) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
    c public.plugin_release_candidates%ROWTYPE;
BEGIN
    SELECT * INTO c FROM public.plugin_release_candidates WHERE id = p_candidate_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('error', 'candidate_not_found');
    END IF;
    IF c.state = 'withdrawn' THEN
        RETURN pg_catalog.jsonb_build_object('error', 'candidate_withdrawn');
    END IF;
    IF c.state <> 'uploading' THEN
        RETURN pg_catalog.jsonb_build_object('candidate', pg_catalog.to_jsonb(c), 'changed', false);
    END IF;
    IF c.sha256 IS DISTINCT FROM p_sha256 OR p_manifest IS NULL THEN
        RETURN pg_catalog.jsonb_build_object('error', 'sha256_mismatch');
    END IF;
    UPDATE public.plugin_release_candidates
       SET state = 'ready', jar_size = p_jar_size, manifest = p_manifest,
           ready_at = pg_catalog.now(), expires_at = pg_catalog.now() + interval '24 hours'
     WHERE id = c.id
    RETURNING * INTO c;
    RETURN pg_catalog.jsonb_build_object('candidate', pg_catalog.to_jsonb(c), 'changed', true);
END;
$$;

-- ----------------------------------------------------------------------------
-- ready -> promoted. The version row appears finalized, signed and approved, and
-- the catalogue row takes the manifest's metadata, in this one transaction.
-- ----------------------------------------------------------------------------
CREATE FUNCTION public.plugin_candidate_promote(
    p_candidate_id uuid,
    p_sha256 text,
    p_signature text,
    p_changelog text DEFAULT ''
) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
    c public.plugin_release_candidates%ROWTYPE;
    m jsonb;
    v_version_id uuid;
BEGIN
    SELECT * INTO c FROM public.plugin_release_candidates WHERE id = p_candidate_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('error', 'candidate_not_found');
    END IF;
    IF c.sha256 IS DISTINCT FROM p_sha256 THEN
        RETURN pg_catalog.jsonb_build_object('error', 'sha256_mismatch');
    END IF;
    IF c.state = 'promoted' THEN
        RETURN pg_catalog.jsonb_build_object('candidate', pg_catalog.to_jsonb(c), 'changed', false);
    END IF;
    IF c.state = 'withdrawn' THEN
        RETURN pg_catalog.jsonb_build_object('error',
            CASE WHEN c.withdraw_reason = 'expired' THEN 'candidate_expired' ELSE 'candidate_withdrawn' END);
    END IF;
    IF c.state <> 'ready' THEN
        RETURN pg_catalog.jsonb_build_object('error', 'candidate_not_ready');
    END IF;
    IF c.expires_at <= pg_catalog.now() THEN
        RETURN pg_catalog.jsonb_build_object('error', 'candidate_expired');
    END IF;

    m := c.manifest;
    INSERT INTO public.plugin_versions
        (plugin_id, version, changelog, min_boss_version, min_ipc_version, min_api_version, dependencies,
         jar_path, sha256, jar_size, signature, channel, review_status)
    VALUES (c.plugin_id, c.version, COALESCE(p_changelog, ''),
            COALESCE(NULLIF(m->>'minBossVersion', ''), '1.0.0'),
            COALESCE(NULLIF(m->>'minIpcVersion', ''), '1.0.0'),
            COALESCE(m->>'minApiVersion', ''),
            COALESCE(m->'dependencies', '[]'::jsonb),
            c.jar_path, c.sha256, c.jar_size, p_signature, 'stable', 'approved')
    ON CONFLICT (plugin_id, version) DO NOTHING
    RETURNING id INTO v_version_id;
    IF v_version_id IS NULL THEN
        RETURN pg_catalog.jsonb_build_object('error', 'version_exists');
    END IF;

    -- The same fields the GitHub publish route refreshes: absent ones stay, the install gate is replaced.
    UPDATE public.plugins
       SET display_name = COALESCE(NULLIF(m->>'displayName', ''), display_name),
           description  = COALESCE(m->>'description', description),
           homepage_url = COALESCE(m->>'homepageUrl', homepage_url),
           icon_url     = COALESCE(m->>'iconUrl', icon_url),
           type         = COALESCE(NULLIF(m->>'type', ''), type),
           api_version  = COALESCE(NULLIF(m->>'apiVersion', ''), api_version),
           required_permissions = ARRAY(
               SELECT pg_catalog.jsonb_array_elements_text(COALESCE(m->'requiredPermissions', '[]'::jsonb))),
           published    = true
     WHERE id = c.plugin_id;

    UPDATE public.plugin_release_candidates
       SET state = 'promoted', promoted_at = pg_catalog.now(), version_id = v_version_id
     WHERE id = c.id
    RETURNING * INTO c;
    RETURN pg_catalog.jsonb_build_object('candidate', pg_catalog.to_jsonb(c), 'changed', true);
END;
$$;

-- ----------------------------------------------------------------------------
-- uploading|ready -> withdrawn. 'was_ready' says whether anyone was told of it.
-- ----------------------------------------------------------------------------
CREATE FUNCTION public.plugin_candidate_withdraw(
    p_candidate_id uuid,
    p_reason text
) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
    c public.plugin_release_candidates%ROWTYPE;
    v_was_ready boolean;
BEGIN
    SELECT * INTO c FROM public.plugin_release_candidates WHERE id = p_candidate_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN pg_catalog.jsonb_build_object('error', 'candidate_not_found');
    END IF;
    IF c.state = 'promoted' THEN
        RETURN pg_catalog.jsonb_build_object('error', 'already_promoted');
    END IF;
    IF c.state = 'withdrawn' THEN
        RETURN pg_catalog.jsonb_build_object('candidate', pg_catalog.to_jsonb(c), 'changed', false, 'was_ready', false);
    END IF;
    v_was_ready := c.state = 'ready';
    UPDATE public.plugin_release_candidates
       SET state = 'withdrawn', withdraw_reason = p_reason, withdrawn_at = pg_catalog.now()
     WHERE id = c.id
    RETURNING * INTO c;
    RETURN pg_catalog.jsonb_build_object('candidate', pg_catalog.to_jsonb(c), 'changed', true, 'was_ready', v_was_ready);
END;
$$;

ALTER FUNCTION public.plugin_candidate_create(uuid, text, text, bigint, text, text, timestamptz) OWNER TO postgres;
ALTER FUNCTION public.plugin_candidate_ready(uuid, text, bigint, jsonb) OWNER TO postgres;
ALTER FUNCTION public.plugin_candidate_promote(uuid, text, text, text) OWNER TO postgres;
ALTER FUNCTION public.plugin_candidate_withdraw(uuid, text) OWNER TO postgres;

REVOKE ALL ON FUNCTION public.plugin_candidate_create(uuid, text, text, bigint, text, text, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.plugin_candidate_ready(uuid, text, bigint, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.plugin_candidate_promote(uuid, text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.plugin_candidate_withdraw(uuid, text) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.plugin_candidate_create(uuid, text, text, bigint, text, text, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.plugin_candidate_ready(uuid, text, bigint, jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.plugin_candidate_promote(uuid, text, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.plugin_candidate_withdraw(uuid, text) TO service_role;
