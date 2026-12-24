-- Cooperative ownership for the shared bare-UUID relay row used by Max twins.
-- A client-side list followed by an unconditional heartbeat/delete has a TOCTOU race.
-- The row lock taken by ON CONFLICT / DELETE makes this predicate part of the mutation,
-- including when a legacy unconditional heartbeat commits after the client's preflight.
-- These remain invoker RPCs: account isolation is enforced by the existing table RLS.
CREATE OR REPLACE FUNCTION public.fluck_web_registry_identity_matches(
    p_name text, p_endpoint text, p_expected jsonb
) RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
    SELECT EXISTS (
        SELECT 1 FROM pg_catalog.jsonb_array_elements(p_expected) e
        WHERE e->>'agent_name' = p_name
          AND pg_catalog.regexp_replace(pg_catalog.lower(pg_catalog.rtrim(e->>'endpoint_url', '/')), ':443$', '')
            = pg_catalog.regexp_replace(pg_catalog.lower(pg_catalog.rtrim(p_endpoint, '/')), ':443$', '')
    );
$$;
REVOKE ALL ON FUNCTION public.fluck_web_registry_identity_matches(text,text,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fluck_web_registry_identity_matches(text,text,jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.fluck_web_upsert_instance_if_owned(
    p_instance_id text, p_label text, p_agent_name text, p_endpoint_url text, p_app_version text,
    p_expected jsonb, p_agent_kind text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
DECLARE changed integer;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    IF p_expected IS NULL OR pg_catalog.jsonb_typeof(p_expected) <> 'array' THEN
        RAISE EXCEPTION 'Invalid registry identities' USING ERRCODE = '22023';
    END IF;
    IF pg_catalog.jsonb_array_length(p_expected) NOT BETWEEN 1 AND 3 THEN
        RAISE EXCEPTION 'Invalid registry identities' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.fluck_web_instances AS i (
        user_id, instance_id, label, agent_name, endpoint_url, app_version, agent_kind
    ) VALUES (
        auth.uid(), p_instance_id, p_label, p_agent_name,
        pg_catalog.rtrim(p_endpoint_url, '/'), p_app_version, p_agent_kind
    ) ON CONFLICT (user_id, instance_id) DO UPDATE SET
        label = EXCLUDED.label, agent_name = EXCLUDED.agent_name,
        endpoint_url = EXCLUDED.endpoint_url, app_version = EXCLUDED.app_version,
        agent_kind = EXCLUDED.agent_kind
    WHERE public.fluck_web_registry_identity_matches(i.agent_name, i.endpoint_url, p_expected);
    GET DIAGNOSTICS changed = ROW_COUNT;
    RETURN pg_catalog.jsonb_build_object('applied', changed > 0);
EXCEPTION WHEN data_exception OR integrity_constraint_violation THEN
    RAISE EXCEPTION 'Invalid Fluck web instance' USING ERRCODE = '22023';
END;
$$;

CREATE OR REPLACE FUNCTION public.fluck_web_delete_instance_if_owned(p_instance_id text, p_expected jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
DECLARE changed integer;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Not signed in' USING ERRCODE = '42501';
    END IF;
    IF p_expected IS NULL OR pg_catalog.jsonb_typeof(p_expected) <> 'array' THEN
        RAISE EXCEPTION 'Invalid registry identities' USING ERRCODE = '22023';
    END IF;
    IF pg_catalog.jsonb_array_length(p_expected) NOT BETWEEN 1 AND 3 THEN
        RAISE EXCEPTION 'Invalid registry identities' USING ERRCODE = '22023';
    END IF;
    DELETE FROM public.fluck_web_instances i
    WHERE i.user_id = auth.uid() AND i.instance_id = p_instance_id
      AND public.fluck_web_registry_identity_matches(i.agent_name, i.endpoint_url, p_expected);
    GET DIAGNOSTICS changed = ROW_COUNT;
    RETURN pg_catalog.jsonb_build_object('applied', changed > 0);
END;
$$;
REVOKE ALL ON FUNCTION public.fluck_web_upsert_instance_if_owned(text,text,text,text,text,jsonb,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.fluck_web_delete_instance_if_owned(text,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fluck_web_upsert_instance_if_owned(text,text,text,text,text,jsonb,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fluck_web_delete_instance_if_owned(text,jsonb) TO authenticated;
