-- pgTAP tests for 20261215120000_secret_share_org_roles.sql.
-- Run with: supabase test db
--
-- A plain member of a vetted organisation can now share a secret with one of
-- that organisation's roles, and can find their teammates to share with. Global
-- roles, other organisations' roles and the catch-all system organisation stay
-- behind secret.share.role. Share assertions check the secret_shares TABLE, not
-- just the RPC's message. Everything rolls back.

begin;
-- The DGX synthetic harness already provisions this named test key. Replace it
-- transactionally so this suite also runs against that isolated fixture database.
delete from vault.secrets where name='master_encryption_key';
select plan(67);

select vault.create_secret(
    'cGd0YXAtdGVzdC1rZXktMzItYnl0ZXMtYWVzLW9r',
    'master_encryption_key',
    'pgTAP test key (transaction-local)');

-- ---------------------------------------------------------------------------
-- Fixtures: org "pgtshare" (invite-only = vetted) with an owner, a member and a
-- teammate; an outsider in their own vetted org; an open org everyone can join.
-- ---------------------------------------------------------------------------
insert into auth.users (id, email, email_confirmed_at) values
    ('70000000-0000-0000-0000-000000000001', 'shareowner@pgtap.test',    now()),
    ('70000000-0000-0000-0000-000000000002', 'sharemember@pgtap.test',   now()),
    ('70000000-0000-0000-0000-000000000003', 'shareteammate@pgtap.test', now()),
    ('70000000-0000-0000-0000-000000000004', 'shareoutsider@pgtap.test', now()),
    ('70000000-0000-0000-0000-000000000005', 'sharenewcomer@pgtap.test', now());

select public.create_organisation_internal(
    p_slug=>'pgtshare', p_name=>'PGTap Share',
    p_owner_id=>'70000000-0000-0000-0000-000000000001',
    p_visibility=>'private', p_join_policy=>'invite_only');
select public.create_organisation_internal(
    p_slug=>'pgtother', p_name=>'PGTap Other',
    p_owner_id=>'70000000-0000-0000-0000-000000000004',
    p_visibility=>'private', p_join_policy=>'invite_only');
select public.create_organisation_internal(
    p_slug=>'pgtopen', p_name=>'PGTap Open',
    p_owner_id=>'70000000-0000-0000-0000-000000000004',
    p_visibility=>'public', p_join_policy=>'open');

create temporary table t_s (k text primary key, v uuid);
insert into t_s select 'org',   id from public.organisations where slug='pgtshare';
insert into t_s select 'other', id from public.organisations where slug='pgtother';
insert into t_s select 'open',  id from public.organisations where slug='pgtopen';
insert into t_s select 'role_org_user', role_id from public.organisation_roles
    where org_id=(select v from t_s where k='org') and kind='user';
insert into t_s select 'role_other_user', role_id from public.organisation_roles
    where org_id=(select v from t_s where k='other') and kind='user';
insert into t_s select 'role_global_user', id from public.roles where name='user';

-- Member and teammate join pgtshare and hold its member role; the member also
-- joins the open org (anyone can).
insert into public.organisation_members (org_id, user_id, status, joined_at, join_source)
select (select v from t_s where k='org'), u, 'active', now(), 'admin'
from unnest(array['70000000-0000-0000-0000-000000000002'::uuid,
                  '70000000-0000-0000-0000-000000000003'::uuid]) u
on conflict do nothing;
insert into public.organisation_members (org_id, user_id, status, joined_at, join_source)
values ((select v from t_s where k='open'), '70000000-0000-0000-0000-000000000002', 'active', now(), 'admin')
on conflict do nothing;
insert into public.user_roles (user_id, role_id)
select u, (select v from t_s where k='role_org_user')
from unnest(array['70000000-0000-0000-0000-000000000002'::uuid,
                  '70000000-0000-0000-0000-000000000003'::uuid]) u
on conflict do nothing;

select isnt((select v from t_s where k='role_org_user'), NULL, 'fixture: pgtshare has a member role');

-- ===========================================================================
-- Act as the plain member
-- ===========================================================================
select set_config('request.jwt.claims',
    '{"sub":"70000000-0000-0000-0000-000000000002","role":"authenticated"}', true);

select is(public.authorize('secret.share.role'), false, 'the member does not hold secret.share.role');

insert into t_s select 'secret',
    (public.create_secret('team.example.com','member','pw-team') ->> 'secret_id')::uuid;

-- The user picker: users_with_roles shows a plain user only themselves (the bug);
-- list_shareable_recipients finds the teammate.
-- The suite runs as postgres, which bypasses RLS; the view is security_invoker,
-- so take the client's role for this one read.
set local role authenticated;
select is((select count(*)::int from public.users_with_roles
           where email ilike '%shareteammate%'), 0,
    'BUG PIN: users_with_roles hides teammates from a plain user');
reset role;
select ok(
    (public.list_shareable_recipients('shareteammate', 10) -> 'data') @>
        '[{"email":"shareteammate@pgtap.test"}]'::jsonb,
    'list_shareable_recipients finds a teammate by email for a plain user');
select is(
    jsonb_array_length(public.list_shareable_recipients('shareoutsider', 10) -> 'data'), 0,
    'list_shareable_recipients does not reveal someone outside the caller''s organisations');

-- The role picker.
select is((public.list_shareable_secret_roles() ->> 'all_roles')::boolean, false,
    'list_shareable_secret_roles: a plain member does not get every role');
select ok(
    (public.list_shareable_secret_roles() -> 'data') @>
        jsonb_build_array(jsonb_build_object('id', (select v from t_s where k='role_org_user'),
                                             'org_name', 'PGTap Share')),
    'list_shareable_secret_roles offers the member''s own organisation role, labelled with the org');
select ok(
    not ((public.list_shareable_secret_roles() -> 'data') @>
        jsonb_build_array(jsonb_build_object('id', (select v from t_s where k='role_global_user')))),
    'list_shareable_secret_roles does not offer the global user role');
select ok(
    not ((public.list_shareable_secret_roles() -> 'data') @>
        jsonb_build_array(jsonb_build_object('id', (select v from t_s where k='role_other_user')))),
    'list_shareable_secret_roles does not offer another organisation''s role');

-- share_secret with roles.
select is(
    (public.share_secret(p_secret_id => (select v from t_s where k='secret'),
                         p_target_role_id => (select v from t_s where k='role_org_user')) ->> 'success')::boolean,
    true, 'a plain member CAN share their secret with their organisation''s role');
select is(
    (select count(*)::int from public.secret_shares
     where secret_id=(select v from t_s where k='secret')
       and shared_with_role_id=(select v from t_s where k='role_org_user')), 1,
    'and the organisation role share row exists');

select is(
    (public.share_secret(p_secret_id => (select v from t_s where k='secret'),
                         p_target_role_id => (select v from t_s where k='role_global_user')) ->> 'success')::boolean,
    false, 'a plain member still CANNOT share with a global role');
select is(
    (public.share_secret(p_secret_id => (select v from t_s where k='secret'),
                         p_target_role_id => (select v from t_s where k='role_other_user')) ->> 'success')::boolean,
    false, 'a plain member CANNOT share with another organisation''s role');
select is(
    (select count(*)::int from public.secret_shares
     where secret_id=(select v from t_s where k='secret')
       and shared_with_role_id in ((select v from t_s where k='role_global_user'),
                                   (select v from t_s where k='role_other_user'))), 0,
    'and neither refused role share wrote a row');
select alike(
    public.share_secret(p_secret_id => (select v from t_s where k='secret'),
                        p_target_role_id => '00000000-0000-0000-0000-0000000000ff') ->> 'error',
    '%secret.share.role%',
    'an unknown role id hits the permission check first (no role-existence oracle)');

-- Sharing with yourself (live test 2026-12-15: it wrote a row that did nothing).
select is(
    (public.share_secret(p_secret_id => (select v from t_s where k='secret'),
                         p_target_user_id => '70000000-0000-0000-0000-000000000002') ->> 'success')::boolean,
    false, 'sharing a secret with yourself is refused');
select is(
    (select count(*)::int from public.secret_shares
     where secret_id=(select v from t_s where k='secret')
       and shared_with_user_id='70000000-0000-0000-0000-000000000002'), 0,
    'and no self-share row was written');

-- Raw user UUIDs obey the picker boundary too, including before user lookup.
select is(
    (public.share_secret(p_secret_id => (select v from t_s where k='secret'),
        p_target_user_id => '70000000-0000-0000-0000-000000000003') ->> 'success')::boolean,
    true, 'a member can share directly with a vetted-org teammate');
select is((select count(*)::int from public.secret_shares where secret_id=(select v from t_s where k='secret')
    and shared_with_user_id='70000000-0000-0000-0000-000000000003'), 1, 'the direct teammate share wrote a row');
-- Remove it so later access assertions continue to exercise ROLE shares only.
delete from public.secret_shares where secret_id=(select v from t_s where k='secret')
    and shared_with_user_id='70000000-0000-0000-0000-000000000003';
select is((public.share_secret(p_secret_id => (select v from t_s where k='secret'),
    p_target_user_id => '70000000-0000-0000-0000-000000000004') ->> 'success')::boolean,
    false, 'an outsider UUID is refused even when they share an open org');
select is(public.share_secret(p_secret_id => (select v from t_s where k='secret'),
    p_target_user_id => '00000000-0000-0000-0000-0000000000ff') ->> 'error',
    public.share_secret(p_secret_id => (select v from t_s where k='secret'),
    p_target_user_id => '70000000-0000-0000-0000-000000000004') ->> 'error',
    'unknown and outsider UUIDs give the same refusal (no existence oracle)');
select is((public.share_secret(p_secret_id => (select v from t_s where k='secret'),
    p_target_user_id => '70000000-0000-0000-0000-000000000005') ->> 'success')::boolean,
    false, 'sharing only the system org is insufficient');
update public.organisation_members set status='pending'
where org_id=(select v from t_s where k='org') and user_id='70000000-0000-0000-0000-000000000003';
select is((public.share_secret(p_secret_id => (select v from t_s where k='secret'),
    p_target_user_id => '70000000-0000-0000-0000-000000000003') ->> 'success')::boolean,
    false, 'an inactive recipient is refused');
update public.organisation_members set status='active'
where org_id=(select v from t_s where k='org') and user_id='70000000-0000-0000-0000-000000000003';
update public.organisation_members set status='pending'
where org_id=(select v from t_s where k='org') and user_id='70000000-0000-0000-0000-000000000002';
select is((public.share_secret(p_secret_id => (select v from t_s where k='secret'),
    p_target_user_id => '70000000-0000-0000-0000-000000000003') ->> 'success')::boolean,
    false, 'an inactive sender cannot use a former vetted-org membership');
update public.organisation_members set status='active'
where org_id=(select v from t_s where k='org') and user_id='70000000-0000-0000-0000-000000000002';
select is((select count(*)::int from public.secret_shares where secret_id=(select v from t_s where k='secret')
    and shared_with_user_id is not null), 0, 'no refused direct share wrote a row');

-- share_secret with organisations.
select is(
    (public.share_secret(p_secret_id => (select v from t_s where k='secret'),
                         p_target_org_id => (select v from t_s where k='org')) ->> 'success')::boolean,
    true, 'a member can still share with their vetted organisation');
select is(
    (public.share_secret(p_secret_id => (select v from t_s where k='secret'),
                         p_target_org_id => (select v from t_s where k='open')) ->> 'success')::boolean,
    false, 'TIGHTENED: a member cannot share with an open-join organisation (anyone can join it)');
select is(
    (select count(*)::int from public.secret_shares
     where secret_id=(select v from t_s where k='secret')
       and shared_with_org_id=(select v from t_s where k='open')), 0,
    'and no open-org share row was written');

-- Direct writes run with the real PostgREST SQL role, not merely JWT claims.
-- Even valid targets go through the audited RPC; there is no table-write escape.
grant select on t_s to authenticated;
set local role authenticated;
select is(current_user::text, 'authenticated', 'direct-write regressions use the authenticated SQL role');
select throws_ok($sql$insert into public.secret_shares(secret_id,shared_with_user_id,shared_by)
    values ((select v from t_s where k='secret'),'70000000-0000-0000-0000-000000000004','70000000-0000-0000-0000-000000000004')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct INSERT refused: outsider');
select throws_ok($sql$update public.secret_shares set shared_with_user_id='70000000-0000-0000-0000-000000000004', shared_by='70000000-0000-0000-0000-000000000004'
    where secret_id=(select v from t_s where k='secret')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct UPDATE refused: outsider');
select throws_ok($sql$insert into public.secret_shares(secret_id,shared_with_user_id,shared_by)
    values ((select v from t_s where k='secret'),'70000000-0000-0000-0000-000000000002','70000000-0000-0000-0000-000000000004')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct INSERT refused: self');
select throws_ok($sql$update public.secret_shares set shared_with_user_id='70000000-0000-0000-0000-000000000002', shared_by='70000000-0000-0000-0000-000000000004'
    where secret_id=(select v from t_s where k='secret')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct UPDATE refused: self');
select throws_ok($sql$insert into public.secret_shares(secret_id,shared_with_role_id,shared_by)
    values ((select v from t_s where k='secret'),(select v from t_s where k='role_global_user'),'70000000-0000-0000-0000-000000000004')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct INSERT refused: global role');
select throws_ok($sql$update public.secret_shares set shared_with_role_id=(select v from t_s where k='role_global_user'), shared_by='70000000-0000-0000-0000-000000000004'
    where secret_id=(select v from t_s where k='secret')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct UPDATE refused: global role');
select throws_ok($sql$insert into public.secret_shares(secret_id,shared_with_org_id,shared_by)
    values ((select v from t_s where k='secret'),(select id from public.organisations where is_system limit 1),'70000000-0000-0000-0000-000000000004')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct INSERT refused: system org');
select throws_ok($sql$update public.secret_shares set shared_with_org_id=(select id from public.organisations where is_system limit 1), shared_by='70000000-0000-0000-0000-000000000004'
    where secret_id=(select v from t_s where k='secret')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct UPDATE refused: system org');
select throws_ok($sql$insert into public.secret_shares(secret_id,shared_with_org_id,shared_by)
    values ((select v from t_s where k='secret'),(select v from t_s where k='open'),'70000000-0000-0000-0000-000000000004')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct INSERT refused: open org');
select throws_ok($sql$update public.secret_shares set shared_with_org_id=(select v from t_s where k='open'), shared_by='70000000-0000-0000-0000-000000000004'
    where secret_id=(select v from t_s where k='secret')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct UPDATE refused: open org');
select throws_ok($sql$insert into public.secret_shares(secret_id,shared_with_user_id,shared_by)
    values ((select v from t_s where k='secret'),'70000000-0000-0000-0000-000000000003','70000000-0000-0000-0000-000000000004')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct INSERT refused: valid teammate with forged actor');
select throws_ok($sql$update public.secret_shares set shared_with_user_id='70000000-0000-0000-0000-000000000003', shared_by='70000000-0000-0000-0000-000000000004'
    where secret_id=(select v from t_s where k='secret')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct UPDATE refused: valid teammate with forged actor');
select throws_ok($sql$delete from public.secret_shares where secret_id=(select v from t_s where k='secret')$sql$,
    '42501', 'permission denied for table secret_shares', 'direct DELETE cannot bypass unshare audit');
select throws_ok($sql$insert into public.secret_access_log(secret_id,user_id,operation)
    values ((select v from t_s where k='secret'),'70000000-0000-0000-0000-000000000004','share')$sql$,
    '42501', 'permission denied for table secret_access_log', 'authenticated actor cannot forge audit rows');
select throws_ok('truncate public.secret_shares', '42501',
    'permission denied for table secret_shares', 'authenticated cannot erase shares outside the audited RPC');
select throws_ok('truncate public.secret_access_log', '42501',
    'permission denied for table secret_access_log', 'authenticated cannot erase share audit history');
select is((public.share_secret(p_secret_id=>(select v from t_s where k='secret'),
    p_target_user_id=>'70000000-0000-0000-0000-000000000003', p_notes=>'authenticated-regression')->>'success')::boolean,
    true, 'authenticated RPC still writes a valid teammate share');
select is((select shared_by from public.secret_shares where secret_id=(select v from t_s where k='secret')
    and shared_with_user_id='70000000-0000-0000-0000-000000000003'),
    '70000000-0000-0000-0000-000000000002'::uuid, 'RPC attribution is the authenticated caller');
select ok(exists(select 1 from public.secret_access_log where secret_id=(select v from t_s where k='secret')
    and operation='share' and user_id='70000000-0000-0000-0000-000000000002'
    and metadata->>'target_user_id'='70000000-0000-0000-0000-000000000003'
    and metadata->>'notes'='authenticated-regression'), 'RPC records the authenticated share audit');
select is((public.unshare_secret(p_secret_id=>(select v from t_s where k='secret'),
    p_target_user_id=>'70000000-0000-0000-0000-000000000003')->>'success')::boolean,
    true, 'authenticated unshare RPC still works without table DELETE');
select ok(exists(select 1 from public.secret_access_log where secret_id=(select v from t_s where k='secret')
    and operation='unshare' and user_id='70000000-0000-0000-0000-000000000002'), 'RPC records authenticated unshare audit');
select is((public.share_secret(p_secret_id=>(select v from t_s where k='secret'), p_target_user_id=>'70000000-0000-0000-0000-000000000004')->>'success')::boolean, false, 'authenticated RPC refuses outsider');
select is((public.share_secret(p_secret_id=>(select v from t_s where k='secret'), p_target_user_id=>'70000000-0000-0000-0000-000000000002')->>'success')::boolean, false, 'authenticated RPC refuses self');
select is((public.share_secret(p_secret_id=>(select v from t_s where k='secret'), p_target_role_id=>(select v from t_s where k='role_global_user'))->>'success')::boolean, false, 'authenticated RPC refuses global role');
select is((public.share_secret(p_secret_id=>(select v from t_s where k='secret'), p_target_role_id=>(select v from t_s where k='role_other_user'))->>'success')::boolean, false, 'authenticated RPC refuses other org role');
select is((public.share_secret(p_secret_id=>(select v from t_s where k='secret'), p_target_org_id=>(select id from public.organisations where is_system limit 1))->>'success')::boolean, false, 'authenticated RPC refuses system org');
select is((public.share_secret(p_secret_id=>(select v from t_s where k='secret'), p_target_org_id=>(select v from t_s where k='open'))->>'success')::boolean, false, 'authenticated RPC refuses open org');
select ok(has_table_privilege('service_role', 'public.secret_shares', 'INSERT,UPDATE,DELETE'), 'service_role keeps server-side share mutation privileges');
reset role;

-- ===========================================================================
-- Recipients
-- ===========================================================================
select set_config('request.jwt.claims',
    '{"sub":"70000000-0000-0000-0000-000000000003","role":"authenticated"}', true);
select is(
    (select count(*)::int from public.get_user_secrets_with_shared(50,0)
     where id=(select v from t_s where k='secret') and is_owner=false), 1,
    'the teammate (holder of the org role) sees the shared secret');

select set_config('request.jwt.claims',
    '{"sub":"70000000-0000-0000-0000-000000000004","role":"authenticated"}', true);
select is(
    (select count(*)::int from public.get_user_secrets_with_shared(50,0)
     where id=(select v from t_s where k='secret')), 0,
    'an outsider does not see it');

-- Membership changes follow the role (live test 2026-12-15): someone who joins later gets
-- the secret through the organisation role; someone removed from the organisation loses it.
reset role;
insert into public.organisation_members (org_id, user_id, status, joined_at, join_source)
values ((select v from t_s where k='org'), '70000000-0000-0000-0000-000000000005', 'active', now(), 'admin');
select public.assign_org_member_role_internal((select v from t_s where k='org'), '70000000-0000-0000-0000-000000000005');
select set_config('request.jwt.claims',
    '{"sub":"70000000-0000-0000-0000-000000000005","role":"authenticated"}', true);
select is(
    (select count(*)::int from public.get_user_secrets_with_shared(50,0)
     where id=(select v from t_s where k='secret')), 1,
    'a member who joins after the share gets it through the organisation role');

select set_config('request.jwt.claims',
    '{"sub":"70000000-0000-0000-0000-000000000001","role":"authenticated"}', true);
select is(
    (public.remove_organisation_member((select v from t_s where k='org'),
        '70000000-0000-0000-0000-000000000003') ->> 'success')::boolean,
    true, 'fixture: the owner removes the teammate from the organisation');
select set_config('request.jwt.claims',
    '{"sub":"70000000-0000-0000-0000-000000000003","role":"authenticated"}', true);
select is(
    (select count(*)::int from public.get_user_secrets_with_shared(50,0)
     where id=(select v from t_s where k='secret')), 0,
    'a removed member loses the role-shared secret');
select set_config('request.jwt.claims',
    '{"sub":"70000000-0000-0000-0000-000000000004","role":"authenticated"}', true);

-- ===========================================================================
-- Admins are unchanged
-- ===========================================================================
insert into public.user_roles (user_id, role_id)
select '70000000-0000-0000-0000-000000000004', id from public.roles where name='admin'
on conflict do nothing;
select is((public.list_shareable_secret_roles() ->> 'all_roles')::boolean, true,
    'a secret.share.role holder still gets every role');
select ok(public.secret_share_role_allowed((select v from t_s where k='role_global_user')),
    'and may still share with a global role');

select is((public.share_secret(p_secret_id => (select v from t_s where k='secret'),
    p_target_user_id => '70000000-0000-0000-0000-000000000001') ->> 'success')::boolean,
    true, 'a permission holder can still share with someone outside their vetted orgs');
select is((select count(*)::int from public.secret_shares where secret_id=(select v from t_s where k='secret')
    and shared_with_user_id='70000000-0000-0000-0000-000000000001'), 1, 'the admin direct share wrote a row');
select is((public.share_secret(p_secret_id => (select v from t_s where k='secret'),
    p_target_user_id => '70000000-0000-0000-0000-000000000004') ->> 'success')::boolean,
    false, 'permission holders cannot self-share either');

select * from finish();
rollback;
