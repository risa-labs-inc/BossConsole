-- ============================================================================
-- Secret sharing: share with your organisation's roles, not only global ones
-- ============================================================================
-- File: 20261215120000_secret_share_org_roles.sql
--
-- WHY. The Secret Manager and Max's Vault Share dialog had two failures for
-- every account that is not a deployment admin (all of Optimist, most of Max):
--
--   1. "No users found". Both pickers searched public.users_with_roles, a
--      security_invoker view over public.users, whose RLS (20260625000000)
--      lets a plain user read only their own row. The fix for that is client
--      side: the clients now ask list_shareable_recipients (20260908020000),
--      the reviewed, vetted-organisation-scoped picker that already exists.
--      Nothing changes here for it.
--
--   2. No Roles tab. share_secret gates role targets on secret.share.role,
--      which only admin and boss_admin hold (20260809000000), because a GLOBAL
--      role fans out to the whole deployment. That reasoning does not apply to
--      a role that belongs to an organisation: its holders are that
--      organisation's members, and the role hierarchy never leaves the
--      organisation (verified on prod 2026-12-15: 170 organisation roles, zero
--      ancestors outside their own organisation). Sharing with the whole
--      organisation is already allowed to any member; sharing with one of its
--      roles is strictly narrower.
--
-- WHAT.
--   * User UUID targets must be active teammates in a shared vetted organisation,
--     matching list_shareable_recipients; secret.share.role holders may target
--     any other user, as the administrative directory already offers.
--   * secret_share_role_allowed(role): secret.share.role, OR the role belongs to
--     a VETTED organisation (public.org_is_vetted: not the system org, not open
--     join) the caller is an active member of.
--   * list_shareable_secret_roles(): the roles the caller may pick. Holders of
--     secret.share.role keep seeing every role (unchanged); everyone else sees
--     their vetted organisations' roles, labelled with the organisation.
--   * share_secret: the role gate uses the helper. The organisation branch is
--     TIGHTENED: a non-vetted organisation target (the catch-all system org every
--     account joins on signup, or an open-join org) now needs secret.share.role.
--     Before this, any account could share a credential with the `boss` system
--     org, which is everyone -- the same broadcast the role gate exists to stop.
--     Prod had 0 organisation shares on 2026-12-15, so nothing existing breaks.
--
-- The share_secret body is the prod definition read back with
-- pg_get_functiondef on 2026-12-15 (identical to 20260809000000); only the
-- gates marked CHANGED differ (user, role, and organisation targets).
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 1. The rule, in one place
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.secret_share_role_allowed(p_role_id uuid)
RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
    SELECT auth.uid() IS NOT NULL AND p_role_id IS NOT NULL AND (
        public.authorize('secret.share.role')
        OR EXISTS (
            SELECT 1
            FROM public.organisation_roles orl
            JOIN public.organisation_members m
              ON m.org_id = orl.org_id
             AND m.user_id = auth.uid()
             AND m.status = 'active'
            WHERE orl.role_id = p_role_id
              AND public.org_is_vetted(orl.org_id)
        )
    );
$$;

ALTER FUNCTION public.secret_share_role_allowed(uuid) OWNER TO postgres;
COMMENT ON FUNCTION public.secret_share_role_allowed(uuid) IS
    'Whether the CURRENT user may share a secret with this role: secret.share.role (any role), or the role belongs to a vetted organisation the caller is an active member of. Subject is always auth.uid().';
REVOKE ALL ON FUNCTION public.secret_share_role_allowed(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.secret_share_role_allowed(uuid) TO authenticated, service_role;


-- ----------------------------------------------------------------------------
-- 2. The picker's role list
-- ----------------------------------------------------------------------------
-- Returns {success, all_roles, data: [{id, name, description, org_id, org_name,
-- kind}]}. `name` is what to show: an organisation role's display name when it
-- has one. No identities: roles and organisation names the caller already sees
-- in their own Team page.
CREATE OR REPLACE FUNCTION public.list_shareable_secret_roles()
RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
    v_actor uuid := auth.uid();
    v_all boolean;
    v_rows jsonb;
BEGIN
    IF v_actor IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'Not authenticated');
    END IF;

    v_all := public.authorize('secret.share.role');

    SELECT COALESCE(jsonb_agg(row_to_json(t)::jsonb ORDER BY t.org_name NULLS FIRST, t.kind_rank, t.name), '[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT r.id,
               COALESCE(NULLIF(orl.display_name, ''), r.name) AS name,
               r.description,
               orl.org_id,
               o.name AS org_name,
               orl.kind,
               CASE orl.kind WHEN 'user' THEN 0 WHEN 'custom' THEN 1 WHEN 'admin' THEN 2 ELSE 3 END AS kind_rank
        FROM public.roles r
        LEFT JOIN public.organisation_roles orl ON orl.role_id = r.id
        LEFT JOIN public.organisations o ON o.id = orl.org_id
        WHERE v_all
           OR EXISTS (
                SELECT 1 FROM public.organisation_members m
                WHERE m.org_id = orl.org_id
                  AND m.user_id = v_actor
                  AND m.status = 'active'
                  AND public.org_is_vetted(orl.org_id))
        LIMIT 500
      ) t;

    RETURN jsonb_build_object('success', true, 'all_roles', v_all, 'data', v_rows);
END;
$$;

ALTER FUNCTION public.list_shareable_secret_roles() OWNER TO postgres;
COMMENT ON FUNCTION public.list_shareable_secret_roles() IS
    'Roles the caller may share a secret with: every role for secret.share.role holders, otherwise the roles of vetted organisations the caller is an active member of. Mirrors secret_share_role_allowed.';
REVOKE ALL ON FUNCTION public.list_shareable_secret_roles() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_shareable_secret_roles() TO authenticated, service_role;


-- ----------------------------------------------------------------------------
-- 3. share_secret: same signature and contract, recipient gates enforced
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.share_secret(
    p_secret_id uuid,
    p_target_user_id uuid DEFAULT NULL::uuid,
    p_target_role_id uuid DEFAULT NULL::uuid,
    p_notes text DEFAULT NULL::text,
    p_expires_at timestamp with time zone DEFAULT NULL::timestamp with time zone,
    p_target_org_id uuid DEFAULT NULL::uuid
) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $function$
DECLARE
    v_is_owner BOOLEAN;
    v_is_org_admin BOOLEAN;
    v_target_email TEXT;
    v_target_role_name TEXT;
    v_target_org_slug TEXT;
    v_secret_website TEXT;
    v_secret_org UUID;
    v_target_count INTEGER;
    v_via TEXT;
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'Not authenticated');
    END IF;

    IF NOT public.can_manage_secret(p_secret_id) THEN
        RETURN jsonb_build_object('success', false, 'error',
            'Unauthorized: You must be the owner, an organisation administrator, or an admin to share this secret');
    END IF;

    SELECT s.website, s.user_id = auth.uid(), s.org_id
      INTO v_secret_website, v_is_owner, v_secret_org
      FROM public.secrets s WHERE s.id = p_secret_id;

    IF v_secret_website IS NULL AND NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'Secret not found');
    END IF;

    v_is_org_admin := v_secret_org IS NOT NULL AND public.is_org_admin(v_secret_org);

    v_target_count := (CASE WHEN p_target_user_id IS NOT NULL THEN 1 ELSE 0 END)
                    + (CASE WHEN p_target_role_id IS NOT NULL THEN 1 ELSE 0 END)
                    + (CASE WHEN p_target_org_id  IS NOT NULL THEN 1 ELSE 0 END);
    IF v_target_count <> 1 THEN
        RETURN jsonb_build_object('success', false, 'error',
            'Must specify exactly one of target_user_id, target_role_id or target_org_id');
    END IF;

    IF p_target_user_id IS NOT NULL THEN
        -- CHANGED (20261215120000): sharing with yourself wrote a row that did nothing.
        -- The pickers hide the caller; this keeps any other caller from doing it too.
        IF p_target_user_id = auth.uid() THEN
            RETURN jsonb_build_object('success', false, 'error',
                'You already have this secret: share it with someone else.');
        END IF;

        -- CHANGED (20261215120000): a raw UUID must obey the same vetted-org
        -- boundary as list_shareable_recipients. Never use the paged search to
        -- authorize an id. Permission holders retain deployment-wide sharing.
        -- Check before looking up the user, so outsiders and unknown ids agree.
        IF NOT public.authorize('secret.share.role') AND NOT EXISTS (
            SELECT 1
            FROM public.organisation_members mine
            JOIN public.organisation_members recipient ON recipient.org_id = mine.org_id
            WHERE mine.user_id = auth.uid() AND mine.status = 'active'
              AND recipient.user_id = p_target_user_id AND recipient.status = 'active'
              AND public.org_is_vetted(mine.org_id)
        ) THEN
            RETURN jsonb_build_object('success', false, 'error',
                'Unauthorized: you can share with people in your own organisations.');
        END IF;

        SELECT u.email INTO v_target_email FROM auth.users u WHERE u.id = p_target_user_id;
        IF v_target_email IS NULL THEN
            RETURN jsonb_build_object('success', false, 'error', 'User not found');
        END IF;

        INSERT INTO public.secret_shares (
            secret_id, shared_with_user_id, shared_with_role_id, shared_with_org_id,
            shared_by, access_level, expires_at, notes
        ) VALUES (
            p_secret_id, p_target_user_id, NULL, NULL,
            auth.uid(), 'read', p_expires_at, p_notes
        )
        ON CONFLICT (secret_id, shared_with_user_id)
        DO UPDATE SET expires_at = EXCLUDED.expires_at, notes = EXCLUDED.notes, created_at = now();
    END IF;

    IF p_target_role_id IS NOT NULL THEN
        -- CHANGED (20261215120000): a GLOBAL role still needs secret.share.role (it
        -- fans out to the deployment); a role of a vetted organisation the caller
        -- belongs to does not (it reaches only that organisation's role holders).
        -- Still checked BEFORE the role lookup, so an unknown id is no oracle.
        IF NOT public.secret_share_role_allowed(p_target_role_id) THEN
            RETURN jsonb_build_object('success', false, 'error',
                'Unauthorized: you can share with the roles of your own organisations. '
                || 'Other roles need the secret.share.role permission.');
        END IF;

        SELECT r.name INTO v_target_role_name FROM public.roles r WHERE r.id = p_target_role_id;
        IF v_target_role_name IS NULL THEN
            RETURN jsonb_build_object('success', false, 'error', 'Role not found');
        END IF;

        INSERT INTO public.secret_shares (
            secret_id, shared_with_user_id, shared_with_role_id, shared_with_org_id,
            shared_by, access_level, expires_at, notes
        ) VALUES (
            p_secret_id, NULL, p_target_role_id, NULL,
            auth.uid(), 'read', p_expires_at, p_notes
        )
        ON CONFLICT (secret_id, shared_with_role_id)
        DO UPDATE SET expires_at = EXCLUDED.expires_at, notes = EXCLUDED.notes, created_at = now();
    END IF;

    IF p_target_org_id IS NOT NULL THEN
        SELECT o.slug INTO v_target_org_slug
        FROM public.organisations o WHERE o.id = p_target_org_id;
        IF v_target_org_slug IS NULL THEN
            RETURN jsonb_build_object('success', false, 'error', 'Organisation not found');
        END IF;

        -- You may only share INTO an organisation you belong to (anti-phishing).
        IF NOT public.is_org_member(p_target_org_id) THEN
            RETURN jsonb_build_object('success', false, 'error',
                'You can only share with an organisation you belong to');
        END IF;

        -- CHANGED (20261215120000): every account is a member of the system org
        -- and anyone can join an open org, so membership alone made those a
        -- one-click broadcast. They now need secret.share.role, like a global role.
        IF NOT public.org_is_vetted(p_target_org_id)
           AND NOT public.authorize('secret.share.role') THEN
            RETURN jsonb_build_object('success', false, 'error',
                'Unauthorized: sharing with this organisation reaches everyone who can join it. '
                || 'Share with a person or one of your organisation''s roles instead.');
        END IF;

        INSERT INTO public.secret_shares (
            secret_id, shared_with_user_id, shared_with_role_id, shared_with_org_id,
            shared_by, access_level, expires_at, notes
        ) VALUES (
            p_secret_id, NULL, NULL, p_target_org_id,
            auth.uid(), 'read', p_expires_at, p_notes
        )
        ON CONFLICT (secret_id, shared_with_org_id)
        DO UPDATE SET expires_at = EXCLUDED.expires_at, notes = EXCLUDED.notes, created_at = now();
    END IF;

    v_via := CASE WHEN v_is_owner THEN 'owner'
                  WHEN v_is_org_admin THEN 'org_admin'
                  ELSE 'admin_override' END;

    INSERT INTO public.secret_access_log (
        secret_id, user_id, operation, access_granted_via, metadata
    ) VALUES (
        p_secret_id, auth.uid(), 'share', v_via,
        jsonb_build_object(
            'target_user_id', p_target_user_id,
            'target_role_id', p_target_role_id,
            'target_org_id', p_target_org_id,
            'target_email', v_target_email,
            'target_role_name', v_target_role_name,
            'target_org_slug', v_target_org_slug,
            'secret_website', v_secret_website,
            'expires_at', p_expires_at,
            'notes', p_notes
        )
    );

    RETURN jsonb_build_object(
        'success', true,
        'message', 'Secret shared successfully',
        'target_email', v_target_email,
        'target_role', v_target_role_name,
        'target_org', v_target_org_slug
    );
END;
$function$;

ALTER FUNCTION public.share_secret(uuid,uuid,uuid,text,timestamp with time zone,uuid) OWNER TO postgres;
COMMENT ON FUNCTION public.share_secret(uuid,uuid,uuid,text,timestamp with time zone,uuid) IS 'Shares a secret with exactly one of a user, a role, or an organisation. Authorization is can_manage_secret. User targets: another active member of a shared vetted organisation, or any other user for secret.share.role holders. Role targets: secret.share.role for any role, or a role of a vetted organisation the caller belongs to (secret_share_role_allowed). Organisation targets: membership, and a non-vetted (system or open-join) organisation additionally needs secret.share.role.';
REVOKE EXECUTE ON FUNCTION public.share_secret(uuid,uuid,uuid,text,timestamp with time zone,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.share_secret(uuid,uuid,uuid,text,timestamp with time zone,uuid) TO authenticated, service_role;

-- Authenticated clients must use the checked, audited share_secret/unshare_secret
-- entry points. The inherited table policies checked only secret management,
-- allowing direct writes to bypass recipient gates and forge shared_by. Definer
-- RPCs execute as postgres; service_role retains its server-side privileges.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
    ON TABLE public.secret_shares FROM PUBLIC, anon, authenticated;
DROP POLICY IF EXISTS secret_shares_insert ON public.secret_shares;
DROP POLICY IF EXISTS secret_shares_update ON public.secret_shares;
DROP POLICY IF EXISTS secret_shares_delete ON public.secret_shares;
