-- pgTAP tests for 20261218120000_optimist_admin_role.
begin;
select plan(6);

insert into auth.users (id, email, email_confirmed_at) values
    ('d7000000-0000-4000-8000-00000000000a', 'global-admin@oa.test', now()),
    ('d7000000-0000-4000-8000-00000000000b', 'oncoemr-admin@oa.test', now()),
    ('d7000000-0000-4000-8000-00000000000c', 'plain@oa.test', now());
insert into public.user_roles (user_id, role_id)
    select 'd7000000-0000-4000-8000-00000000000a', id from public.roles where name = 'admin';
insert into public.user_roles (user_id, role_id)
    select 'd7000000-0000-4000-8000-00000000000b', id from public.roles where name = 'optimist-admin';

select is((select is_system from public.roles where name = 'optimist-admin'), true, 'optimist-admin is a system role');
select is((select count(*)::int from public.role_permissions rp join public.roles r on r.id = rp.role_id where r.name = 'optimist-admin'), 0,
    'optimist-admin carries no permissions');

-- The connector's call: user_has_role(own id, 'optimist-admin') with the person's own session.
select set_config('request.jwt.claims', '{"role":"authenticated","sub":"d7000000-0000-4000-8000-00000000000b"}', true);
set local role authenticated;
select is(public.user_has_role('d7000000-0000-4000-8000-00000000000b', 'optimist-admin'), true, 'a holder sees it on themselves');
select is(public.platform_access(), null, 'holding it gives no platform console access');
reset role;

select set_config('request.jwt.claims', '{"role":"authenticated","sub":"d7000000-0000-4000-8000-00000000000a"}', true);
set local role authenticated;
select is(public.user_has_role('d7000000-0000-4000-8000-00000000000a', 'optimist-admin'), false, 'a global admin does not hold it implicitly');
reset role;

select set_config('request.jwt.claims', '{"role":"authenticated","sub":"d7000000-0000-4000-8000-00000000000c"}', true);
set local role authenticated;
select is(public.user_has_role('d7000000-0000-4000-8000-00000000000b', 'optimist-admin'), false, 'a plain session cannot read another person''s roles');
reset role;

select * from finish();
rollback;
