-- ============================================================================
-- fluck_web_public_endpoint: stable invite links for the fluck-web portal
-- ============================================================================
--
-- A Mac's web chat origin is a Cloudflare quick tunnel whose hostname changes on every restart,
-- so invite links built on it die. The portal serves /j/<instance>/... and redirects to the
-- instance's CURRENT origin, which it looks up here with the anon key (no user session).
-- ============================================================================

CREATE OR REPLACE FUNCTION public.fluck_web_public_endpoint(p_instance_id text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path = ''
    AS $$
DECLARE
    v_endpoint text;
BEGIN
    IF p_instance_id IS NULL OR p_instance_id !~ '^[A-Za-z0-9._:-]{1,128}$' THEN
        RETURN NULL;
    END IF;
    SELECT i.endpoint_url INTO v_endpoint
      FROM public.fluck_web_instances i
     WHERE i.instance_id = p_instance_id
       AND i.last_seen_at > now() - interval '90 seconds'
     ORDER BY i.last_seen_at DESC
     LIMIT 1;
    RETURN v_endpoint;
END;
$$;

REVOKE ALL ON FUNCTION public.fluck_web_public_endpoint(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.fluck_web_public_endpoint(text) TO anon, authenticated;

COMMENT ON FUNCTION public.fluck_web_public_endpoint(text) IS
    'Backs the fluck-web portal''s public /j/ invite redirect: returns the https origin of the most recently seen ONLINE (last_seen_at within 90 s) instance with this id, else NULL. Exposes only an online instance''s origin, which holders of its invite links already reach; never a user id, label or email.';
