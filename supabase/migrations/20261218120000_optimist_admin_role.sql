-- optimist-admin: who may use the OncoEMR connector's admin side (onerisa.<agents domain>: /admin/access, /admin/audit*,
-- purge, export). The connector asks user_has_role(own id, 'optimist-admin') with the person's own session
-- (oncoemr-fhir-playground, OPTIMIST_ADMIN_ROLE). It grants nothing else: no permissions, not under the global admin in
-- role_hierarchy, and it is not checked by is_user_admin / platform_access, so global admins do not get it implicitly.
-- A system role, so org tooling cannot rename or delete it. Assignments are data, made per environment by a platform admin
-- (assign_role_to_user, or SQL); this migration assigns nobody.
INSERT INTO public.roles (name, description, is_system) VALUES
    ('optimist-admin', 'Opens the OncoEMR connector''s admin side (access, audit, purge, export). Separate from the global admin role; gives no other power.', true)
ON CONFLICT (name) DO NOTHING;
