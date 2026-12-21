-- Host-provisioned membership is independent of the policy document. Never delete a
-- membership to revoke access. A missing document on an enrolled account denies.
CREATE SCHEMA runtime_controls;
REVOKE ALL ON SCHEMA runtime_controls FROM PUBLIC, anon, authenticated;
CREATE TABLE runtime_controls.policy (tenant text PRIMARY KEY, state jsonb NOT NULL);
CREATE TABLE runtime_controls.member (
    subject uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    tenant text NOT NULL,
    agents text[] NOT NULL DEFAULT '{}'
);
CREATE TABLE runtime_controls.device (
    digest text PRIMARY KEY CHECK (digest ~ '^[a-f0-9]{64}$'),
    subject uuid NOT NULL REFERENCES runtime_controls.member ON DELETE CASCADE,
    tenant text NOT NULL, agent text NOT NULL, agent_item text, enabled boolean NOT NULL DEFAULT true,
    tools jsonb NOT NULL DEFAULT '{}'
);
CREATE TABLE runtime_controls.audit (
    at timestamptz NOT NULL DEFAULT now(), subject uuid NOT NULL, tenant text NOT NULL,
    agent text NOT NULL, revision bigint NOT NULL, checks int NOT NULL, granted int NOT NULL
);

-- RPC callers cannot nominate a more privileged identity. Agent hints can narrow
-- the account-wide rights only. Agent-less legacy calls use the same account rules.
CREATE FUNCTION runtime_controls.allows(who uuid, kind text, slug text, op text, agent text DEFAULT NULL)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    m runtime_controls.member%ROWTYPE;
    d jsonb;
    p jsonb;
    item jsonb;
    role_rule jsonb;
    user_rule jsonb;
BEGIN
    SELECT * INTO m FROM runtime_controls.member WHERE subject = who;
    IF NOT FOUND OR kind = 'theme' THEN RETURN true; END IF;
    IF agent IS NOT NULL AND (agent = ANY(m.agents)) IS NOT TRUE THEN RETURN false; END IF;
    SELECT state INTO STRICT d FROM runtime_controls.policy WHERE tenant = m.tenant;
    SELECT x INTO STRICT p FROM jsonb_array_elements(d->'people') x WHERE x->>'id' = who::text;
    SELECT x INTO STRICT item FROM jsonb_array_elements(d->'items') x WHERE x->>'id' = slug;
    IF (item->>'kind' = initcap(kind) AND jsonb_typeof(item->'actions') = 'array'
        AND item->'actions' ? op AND jsonb_typeof(d->'rules') = 'object'
        AND jsonb_typeof(d->'roles') = 'array' AND d->'roles' ? (p->>'role')
        AND jsonb_typeof(p->'role') = 'string' AND p->>'role' ~ '^[^/]+$'
        AND jsonb_typeof(d->'revision') = 'number' AND (d->>'revision')::bigint >= 0) IS NOT TRUE
        THEN RETURN false; END IF;
    IF jsonb_typeof(d->'history') IS DISTINCT FROM 'array'
       OR jsonb_typeof(p->'installed') IS DISTINCT FROM 'array'
       OR EXISTS (SELECT 1 FROM jsonb_each(d->'rules') AS rule(k,v)
          WHERE k !~ '^(role|person)/[^/]+/[^/]+/[^/]+$'
             OR NOT (v IN ('"allow"', '"deny"') OR (v = '"required"' AND k LIKE '%/install'))) THEN
        RETURN false;
    END IF;
    role_rule := d->'rules'->('role/' || (p->>'role') || '/' || slug || '/' || op);
    user_rule := d->'rules'->('person/' || who::text || '/' || slug || '/' || op);
    RETURN (role_rule IS NOT NULL OR user_rule IS NOT NULL)
       AND (role_rule IS NULL OR role_rule = '"allow"' OR (op = 'install' AND role_rule = '"required"'))
       AND (user_rule IS NULL OR user_rule = '"allow"' OR (op = 'install' AND user_rule = '"required"'));
EXCEPTION WHEN OTHERS THEN RETURN false;
END;
$$;

-- Write backstop for plain submissions, service-side zip submissions, open/trusted
-- publishing, review and both generations of install RPCs. Existing gates still run.
CREATE FUNCTION runtime_controls.guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    l public.marketplace_listings%ROWTYPE;
    ok boolean;
BEGIN
    SELECT * INTO STRICT l FROM public.marketplace_listings WHERE id = NEW.listing_id;
    IF TG_TABLE_NAME = 'marketplace_installs' THEN
        ok := runtime_controls.allows(NEW.user_id, l.kind::text, l.slug, 'install');
    ELSIF TG_OP = 'INSERT' THEN
        ok := runtime_controls.allows(NEW.created_by, l.kind::text, l.slug, 'submit')
          AND (NEW.decision IS NULL OR runtime_controls.allows(NEW.created_by, l.kind::text, l.slug, 'publish'));
    ELSE
        ok := true;
        IF NEW.category IS DISTINCT FROM OLD.category OR NEW.tags IS DISTINCT FROM OLD.tags THEN
            ok := runtime_controls.allows(auth.uid(), l.kind::text, l.slug, 'edit');
        END IF;
        IF NEW.decision IN ('approved','rejected') AND NEW.decision IS DISTINCT FROM OLD.decision THEN
            ok := ok AND runtime_controls.allows(auth.uid(), l.kind::text, l.slug, 'review')
              AND (NEW.decision <> 'approved' OR runtime_controls.allows(auth.uid(), l.kind::text, l.slug, 'publish'));
        END IF;
    END IF;
    IF ok IS NOT TRUE THEN
        RAISE LOG 'controls denied marketplace % %', TG_TABLE_NAME, TG_OP;
        RAISE EXCEPTION 'policy_denied' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER controls_install BEFORE INSERT OR UPDATE ON public.marketplace_installs
    FOR EACH ROW EXECUTE FUNCTION runtime_controls.guard();
CREATE TRIGGER controls_version BEFORE INSERT OR UPDATE OF decision, category, tags ON public.marketplace_versions
    FOR EACH ROW EXECUTE FUNCTION runtime_controls.guard();

-- Preserve platform checks from 20261116195000_marketplace_v2.sql
CREATE OR REPLACE FUNCTION public.marketplace_install_check(p_user uuid, v public.marketplace_versions, p_agent text)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    ctype text := COALESCE(v.connector_type, CASE WHEN v.manifest IS NULL AND v.content ? 'url' THEN 'mcp' END);
    pl public.plugins%ROWTYPE;
BEGIN
    IF EXISTS (SELECT 1 FROM public.marketplace_listings l WHERE l.id = v.listing_id
        AND NOT runtime_controls.allows(p_user, l.kind::text, l.slug, 'install', p_agent)) THEN
        RETURN 'policy_denied';
    END IF;
    IF v.manifest IS NOT NULL AND NOT public.marketplace_flag_on('marketplace_bundles') THEN
        RETURN 'bundles_disabled';
    END IF;
    IF ctype = 'http' AND NOT public.marketplace_flag_on('marketplace_http_connectors') THEN
        RETURN 'http_connectors_disabled';
    END IF;
    IF ctype = 'scripts' AND NOT public.marketplace_flag_on('marketplace_script_connectors') THEN
        RETURN 'script_connectors_disabled';
    END IF;
    IF pg_catalog.cardinality(v.allowed_agents) > 0 THEN
        IF p_user IS NULL OR NOT public.marketplace_flag_on('marketplace_restricted_listings')
           OR p_agent IS NULL OR NOT (p_agent = ANY (v.allowed_agents)) THEN
            RETURN 'agent_not_allowed';
        END IF;
        SELECT * INTO pl FROM public.plugins p WHERE p.plugin_id = p_agent;
        IF NOT FOUND OR NOT public.user_can_install_plugin(p_user, pl.id) THEN
            RETURN 'agent_not_allowed';
        END IF;
    END IF;
    RETURN NULL;
END;
$$;

-- Preserve platform checks from 20261116200000_marketplace_auto_install.sql
CREATE OR REPLACE FUNCTION public.marketplace_get(p_slug text, p_agent text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    l public.marketplace_listings%ROWTYPE;
    live public.marketplace_versions%ROWTYPE;
    pending public.marketplace_versions%ROWTYPE;
    owner_view boolean;
    gate text;
    ai text[];
BEGIN
    SELECT * INTO l FROM public.marketplace_listings WHERE slug = p_slug;
    owner_view := FOUND AND auth.uid() IS NOT NULL AND (l.publisher_id = auth.uid() OR public.is_platform_reader(auth.uid())
                                                         OR public.is_marketplace_reviewer(auth.uid()));
    IF NOT FOUND OR (l.status <> 'live' AND NOT owner_view) THEN
        RETURN NULL;
    END IF;
    IF NOT runtime_controls.allows(auth.uid(), l.kind::text, l.slug, 'install', p_agent)
       AND NOT runtime_controls.allows(auth.uid(), l.kind::text, l.slug, 'review', p_agent) THEN
        RETURN NULL;
    END IF;
    SELECT * INTO live FROM public.marketplace_versions WHERE id = l.live_version_id;
    SELECT * INTO pending FROM public.marketplace_versions WHERE id = l.pending_version_id;
    -- A hidden restricted listing is indistinguishable from a missing one.
    IF live.id IS NOT NULL AND NOT owner_view AND public.marketplace_restricted_hidden(l.publisher_id, live.allowed_agents, p_agent) THEN
        RETURN NULL;
    END IF;
    IF live.id IS NOT NULL THEN
        gate := public.marketplace_install_check(auth.uid(), live, p_agent);
    END IF;
    IF owner_view THEN
        SELECT COALESCE(pg_catalog.array_agg(a.plugin_id ORDER BY a.plugin_id), '{}'::text[]) INTO ai
            FROM public.marketplace_auto_installs a WHERE a.listing_id = l.id;
    END IF;
    RETURN pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
        'slug', l.slug, 'kind', l.kind, 'install_count', l.install_count, 'created_at', l.created_at,
        'live', CASE WHEN l.status = 'live' OR owner_view THEN
                    CASE WHEN live.id IS NOT NULL THEN public.marketplace_version_json(live, true) END END,
        'reviewed', CASE WHEN live.id IS NOT NULL AND (l.status = 'live' OR owner_view) THEN live.decision = 'approved' END,
        'restricted_to', CASE WHEN live.id IS NOT NULL THEN public.marketplace_restricted_to(live.allowed_agents) END,
        'connector_type', CASE WHEN live.id IS NOT NULL THEN
            COALESCE(live.connector_type, CASE WHEN live.manifest IS NULL AND live.content ? 'url' THEN 'mcp' END) END,
        'installable', CASE WHEN live.id IS NOT NULL THEN gate IS NULL END,
        'status', CASE WHEN owner_view THEN l.status END,
        'review_note', CASE WHEN owner_view THEN l.review_note END,
        'pending', CASE WHEN owner_view AND pending.id IS NOT NULL THEN public.marketplace_version_json(pending, true) END,
        'is_publisher', CASE WHEN owner_view THEN l.publisher_id = auth.uid() END,
        'auto_install', CASE WHEN owner_view THEN pg_catalog.to_jsonb(ai) END,
        'auto_install_names', CASE WHEN owner_view THEN public.marketplace_plugin_names(ai) END));
END;
$$;

-- The public routine DDL trigger clears anonymous access on replacement. Restore the existing catalog ACL.
GRANT EXECUTE ON FUNCTION public.marketplace_get(text, text) TO anon, authenticated, service_role;

-- Preserve platform checks from 20261116200000_marketplace_auto_install.sql
CREATE OR REPLACE FUNCTION public.marketplace_bundle_access(p_user uuid, p_version_id uuid)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
    SELECT v.bundle_path FROM public.marketplace_versions v
    JOIN public.marketplace_listings l ON l.id = v.listing_id
    WHERE (runtime_controls.allows(p_user, l.kind::text, l.slug, 'review')
        OR (v.created_by = p_user AND runtime_controls.allows(p_user, l.kind::text, l.slug, 'submit')))
      AND v.id = p_version_id AND v.bundle_path IS NOT NULL AND p_user IS NOT NULL
      AND (public.is_platform_reader(p_user) OR public.is_marketplace_reviewer(p_user) OR v.created_by = p_user);
$$;

-- Preserve platform checks from 20261126220000_platform_runtime_limits.sql
CREATE OR REPLACE FUNCTION public.marketplace_bundle_precheck(p_user uuid, p_manifest jsonb, p_skip_review boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    me uuid := p_user;
    code text;
    v_kind public.marketplace_kind;
    ctype text;
    scripts boolean;
    agents text[];
    ag text;
    pl public.plugins%ROWTYPE;
    l public.marketplace_listings%ROWTYPE;
BEGIN
    IF me IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    IF NOT public.marketplace_flag_on('marketplace_bundles') THEN
        RETURN pg_catalog.jsonb_build_object('error', 'bundles_disabled');
    END IF;
    code := public.marketplace_check_manifest(p_manifest);
    IF code IS NOT NULL THEN
        RETURN pg_catalog.jsonb_build_object('error', code);
    END IF;

    v_kind := (p_manifest->>'kind')::public.marketplace_kind;
    ctype := p_manifest->'connector'->>'type';
    scripts := COALESCE(ctype = 'scripts', false);
    IF NOT runtime_controls.allows(me, v_kind::text, p_manifest->>'slug', 'submit')
       OR (NOT scripts AND (COALESCE(p_skip_review, false) OR public.marketplace_open_publishing())
           AND NOT runtime_controls.allows(me, v_kind::text, p_manifest->>'slug', 'publish')) THEN
        RETURN pg_catalog.jsonb_build_object('error', 'policy_denied');
    END IF;
    agents := ARRAY(SELECT DISTINCT ON (x.a) x.a FROM pg_catalog.jsonb_array_elements_text(
        COALESCE(p_manifest->'visibility'->'agents', '[]'::jsonb)) WITH ORDINALITY AS x(a, ord) ORDER BY x.a, x.ord);

    IF ctype = 'http' AND NOT public.marketplace_flag_on('marketplace_http_connectors') THEN
        RETURN pg_catalog.jsonb_build_object('error', 'http_connectors_disabled');
    END IF;
    IF scripts AND NOT public.marketplace_flag_on('marketplace_script_connectors') THEN
        RETURN pg_catalog.jsonb_build_object('error', 'script_connectors_disabled');
    END IF;
    IF pg_catalog.cardinality(agents) > 0 THEN
        IF NOT public.marketplace_flag_on('marketplace_restricted_listings') THEN
            RETURN pg_catalog.jsonb_build_object('error', 'restricted_disabled');
        END IF;
        FOREACH ag IN ARRAY agents LOOP
            SELECT * INTO pl FROM public.plugins p WHERE p.plugin_id = ag AND p.published;
            IF NOT FOUND THEN
                RETURN pg_catalog.jsonb_build_object('error', 'unknown_agent');
            END IF;
            IF NOT (public.is_user_admin(me) OR public.user_has_org_permission(me, pl.org_id, 'agents.publish')) THEN
                RETURN pg_catalog.jsonb_build_object('error', 'agent_restriction_not_allowed');
            END IF;
        END LOOP;
    END IF;

    -- A script connector always waits for an admin: no skip, no open publishing.
    IF scripts AND COALESCE(p_skip_review, false) THEN
        RETURN pg_catalog.jsonb_build_object('error', 'review_required');
    END IF;
    IF COALESCE(p_skip_review, false) AND NOT public.marketplace_user_can_skip_review(me)
       AND NOT public.marketplace_open_publishing() THEN
        RETURN pg_catalog.jsonb_build_object('error', 'review_skip_not_allowed');
    END IF;

    -- Platform admins and trusted publishers have no daily cap; everyone else gets 20 a day.
    IF NOT public.marketplace_user_can_skip_review(me) AND (SELECT pg_catalog.count(*) FROM public.marketplace_versions
            WHERE created_by = me AND created_at > now() - interval '1 day') >= public.platform_limit_number('marketplaceSubmissionsPerDay', 20) THEN
        RETURN pg_catalog.jsonb_build_object('error', 'submission_rate_limited');
    END IF;

    -- The listing, when the slug already has one.
    SELECT * INTO l FROM public.marketplace_listings WHERE slug = p_manifest->>'slug';
    IF FOUND THEN
        IF l.publisher_id <> me THEN
            RETURN pg_catalog.jsonb_build_object('error', 'slug_taken');
        END IF;
        IF l.kind <> v_kind THEN
            RETURN pg_catalog.jsonb_build_object('error', 'kind_mismatch');
        END IF;
        IF l.status = 'suspended' THEN
            RETURN pg_catalog.jsonb_build_object('error', 'listing_suspended');
        END IF;
    END IF;
    RETURN '{}'::jsonb;
END;
$$;
CREATE OR REPLACE FUNCTION public.marketplace_agent_skills(p_plugin_id text)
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
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'slug', l.slug, 'name', v.name, 'summary', v.summary, 'version', v.version,
                   'reviewed', v.decision = 'approved', 'markdown', v.content->>'markdown') ORDER BY l.slug)
        FROM public.marketplace_auto_installs a
        JOIN public.marketplace_listings l ON l.id = a.listing_id
        JOIN public.marketplace_versions v ON v.id = l.live_version_id
        WHERE a.plugin_id = p_plugin_id AND l.status = 'live' AND l.kind = 'skill'
          AND runtime_controls.allows(me, l.kind::text, l.slug, 'install', p_plugin_id)
          AND v.bundle_path IS NULL AND pg_catalog.cardinality(v.allowed_agents) = 0), '[]'::jsonb));
END;
$$;

-- Preserve platform checks from 20261116190000_marketplace_reviewer_role.sql
CREATE OR REPLACE FUNCTION public.marketplace_pending()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
    IF auth.uid() IS NULL OR NOT (public.is_platform_reader(auth.uid()) OR public.is_marketplace_reviewer(auth.uid())) THEN
        RAISE EXCEPTION 'Permission denied' USING ERRCODE = '42501';
    END IF;
    RETURN COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
                   'slug', l.slug, 'kind', l.kind, 'status', l.status, 'publisher_email', u.email,
                   'pending', public.marketplace_version_json(pv, true),
                   'reviewed', CASE WHEN lv.id IS NOT NULL THEN lv.decision = 'approved' END,
                   'live', CASE WHEN lv.id IS NOT NULL THEN public.marketplace_version_json(lv, true) END))
               ORDER BY pv.created_at)
        FROM public.marketplace_listings l
        JOIN public.marketplace_versions pv ON pv.id = l.pending_version_id
        LEFT JOIN public.marketplace_versions lv ON lv.id = l.live_version_id
        LEFT JOIN auth.users u ON u.id = l.publisher_id
        WHERE l.status <> 'suspended' AND runtime_controls.allows(auth.uid(), l.kind::text, l.slug, 'review')), '[]'::jsonb);
END;
$$;

-- Preserve platform checks from 20261030160000_marketplace_trust_defaults.sql
CREATE OR REPLACE FUNCTION public.marketplace_unreviewed()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
    IF auth.uid() IS NULL OR NOT public.is_platform_reader(auth.uid()) THEN
        RAISE EXCEPTION 'Permission denied' USING ERRCODE = '42501';
    END IF;
    RETURN COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
                   'slug', l.slug, 'kind', l.kind, 'publisher_email', u.email,
                   'live', public.marketplace_version_json(lv, true), 'published_at', lv.decided_at))
               ORDER BY lv.decided_at, l.slug)
        FROM public.marketplace_listings l
        JOIN public.marketplace_versions lv ON lv.id = l.live_version_id
        LEFT JOIN auth.users u ON u.id = l.publisher_id
        WHERE l.status = 'live' AND runtime_controls.allows(auth.uid(), l.kind::text, l.slug, 'review') AND lv.decision = 'unreviewed'), '[]'::jsonb);
END;
$$;

-- Preserve platform checks from 20261030150000_marketplace.sql
CREATE OR REPLACE FUNCTION public.marketplace_withdraw(p_slug text, p_unlist boolean DEFAULT false)
RETURNS public.marketplace_status LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    l public.marketplace_listings%ROWTYPE;
    new_status public.marketplace_status;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO l FROM public.marketplace_listings WHERE slug = p_slug FOR UPDATE;
    IF NOT FOUND OR l.publisher_id <> auth.uid() THEN
        RAISE EXCEPTION 'listing_not_found' USING ERRCODE = 'P0001';
    END IF;
    IF NOT runtime_controls.allows(auth.uid(), l.kind::text, l.slug, 'edit') THEN
        RAISE EXCEPTION 'policy_denied' USING ERRCODE = '42501';
    END IF;
    UPDATE public.marketplace_versions SET decision = 'withdrawn', decided_at = now()
        WHERE id = l.pending_version_id AND decision IS NULL;
    new_status := CASE
        WHEN l.status = 'suspended' THEN 'suspended'
        WHEN p_unlist OR l.live_version_id IS NULL THEN 'withdrawn'
        ELSE l.status END;
    UPDATE public.marketplace_listings SET pending_version_id = NULL, status = new_status, updated_at = now() WHERE id = l.id;
    INSERT INTO public.platform_audit_log (actor, action, detail)
        VALUES (auth.uid(), 'marketplace.withdraw', pg_catalog.jsonb_build_object('slug', l.slug, 'unlist', p_unlist));
    RETURN new_status;
END;
$$;
