-- Store themes show their colours before anyone installs them. The edge function `marketplace-bundle` (route /previews) reads
-- them from each live theme's bundle; this tells it which bundle that is. Service role only: a bundle path never reaches a
-- client. Nothing is recorded or counted as an install. Listings restricted to named agents are left out.
BEGIN;

CREATE FUNCTION public.marketplace_theme_bundles(p_slugs text[])
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'slug', l.slug, 'version', v.version, 'path', v.bundle_path)), '[]'::jsonb)
    FROM public.marketplace_listings l
    JOIN public.marketplace_versions v ON v.id = l.live_version_id
    WHERE l.kind::text = 'theme' AND l.status = 'live'
        AND l.slug = ANY (p_slugs[1:50])
        AND v.bundle_path IS NOT NULL
        AND pg_catalog.cardinality(v.allowed_agents) = 0;
$$;
REVOKE ALL ON FUNCTION public.marketplace_theme_bundles(text[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.marketplace_theme_bundles(text[]) TO service_role;

COMMIT;
