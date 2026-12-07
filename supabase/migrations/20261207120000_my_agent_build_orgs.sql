-- ============================================================================
-- The orgs where the caller may build and publish custom agents (Max-built engines): agents.publish or
-- agents.evolve under user_has_org_permission, which already counts org admins and owners. Read-only; Max
-- shows its engine tools only when this is non-empty. Ordinary members get an empty list.
-- ============================================================================
CREATE OR REPLACE FUNCTION public.my_agent_build_orgs() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_object('org_id', o.id, 'slug', o.slug, 'name', o.name) ORDER BY o.name, o.id), '[]'::jsonb)
    FROM public.organisations o
    WHERE auth.uid() IS NOT NULL
      AND (o.owner_id = auth.uid()
           OR public.is_user_admin(auth.uid())
           OR EXISTS (SELECT 1 FROM public.organisation_members m
                      WHERE m.org_id = o.id AND m.user_id = auth.uid() AND m.status = 'active'))
      AND (public.user_has_org_permission(auth.uid(), o.id, 'agents.publish')
           OR public.user_has_org_permission(auth.uid(), o.id, 'agents.evolve'));
$$;
REVOKE ALL ON FUNCTION public.my_agent_build_orgs() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_agent_build_orgs() TO authenticated, service_role;
