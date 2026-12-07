-- my_agent_build_orgs(): orgs where the caller holds agents.publish or agents.evolve (admins and owners included).
begin;
select plan(8);

-- a1 owner A, a2 agent manager A (publish), a3 agent editor A (view/edit), a4 plain member A, b1 owner B.
insert into auth.users (id, email, email_confirmed_at) values
    ('cf000000-0000-4000-8000-0000000000a1', 'owner@build.test', now()),
    ('cf000000-0000-4000-8000-0000000000a2', 'manager@build.test', now()),
    ('cf000000-0000-4000-8000-0000000000a3', 'editor@build.test', now()),
    ('cf000000-0000-4000-8000-0000000000a4', 'member@build.test', now()),
    ('cf000000-0000-4000-8000-0000000000b1', 'other@build.test', now());

select set_config('request.jwt.claims', '{"role":"service_role"}', true);
select public.create_organisation_internal(p_slug => 'builda', p_name => 'Build A', p_description => null,
    p_owner_id => 'cf000000-0000-4000-8000-0000000000a1', p_domain => null, p_visibility => 'private', p_join_policy => 'invite_only');
select public.create_organisation_internal(p_slug => 'buildb', p_name => 'Build B', p_description => null,
    p_owner_id => 'cf000000-0000-4000-8000-0000000000b1', p_domain => null, p_visibility => 'private', p_join_policy => 'invite_only');
select set_config('request.jwt.claims', '', true);

create temp table ids (k text primary key, id uuid) on commit drop;
grant all on ids to authenticated;
insert into ids select 'org', id from public.organisations where slug = 'builda';
insert into ids select 'orgb', id from public.organisations where slug = 'buildb';
insert into ids select 'manager', orl.role_id from public.organisation_roles orl
    where orl.org_id = (select id from ids where k = 'org') and orl.preset = 'agent_manager';
insert into ids select 'editor', orl.role_id from public.organisation_roles orl
    where orl.org_id = (select id from ids where k = 'org') and orl.preset = 'agent_editor';

create function pg_temp.id(p text) returns uuid language sql stable as $$ select id from ids where k = p $$;
create function pg_temp.u(p text) returns uuid language sql immutable as $$
    select ('cf000000-0000-4000-8000-0000000000' || p)::uuid $$;
create function pg_temp.as_user(p text) returns void language sql as $$
    select set_config('request.jwt.claim.sub', pg_temp.u(p)::text, true),
           set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', pg_temp.u(p))::text, true);
$$;
create function pg_temp.build_orgs() returns uuid[] language sql as $$
    select coalesce(array_agg((e ->> 'org_id')::uuid order by e ->> 'name'), '{}') from jsonb_array_elements(public.my_agent_build_orgs()) e
$$;
grant execute on function pg_temp.id(text), pg_temp.u(text), pg_temp.as_user(text), pg_temp.build_orgs() to authenticated;

insert into public.organisation_members (org_id, user_id, status, joined_at, join_source)
    select pg_temp.id('org'), pg_temp.u(x), 'active', now(), 'admin' from unnest(array['a2', 'a3', 'a4']) x;
insert into public.user_roles (user_id, role_id) values (pg_temp.u('a2'), pg_temp.id('manager')), (pg_temp.u('a3'), pg_temp.id('editor'));

set local role authenticated;
select pg_temp.as_user('a1');
select is(pg_temp.build_orgs(), array[pg_temp.id('org')], 'the org owner can build in their org only');
select is(public.my_agent_build_orgs() -> 0 ->> 'slug', 'builda', 'each entry carries the org slug');
select pg_temp.as_user('a2');
select is(pg_temp.build_orgs(), array[pg_temp.id('org')], 'an agent manager (publish, no evolve) can build');
select pg_temp.as_user('a3');
select is(pg_temp.build_orgs(), '{}'::uuid[], 'an agent editor (view/edit) cannot build');
select pg_temp.as_user('a4');
select is(pg_temp.build_orgs(), '{}'::uuid[], 'an ordinary member gets nothing');
select pg_temp.as_user('b1');
select is(pg_temp.build_orgs(), array[pg_temp.id('orgb')], 'another org''s owner sees only their own org');
select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{"role":"authenticated"}', true);
select is(public.my_agent_build_orgs(), '[]'::jsonb, 'no caller, no orgs');
reset role;

set local role anon;
select throws_ok($$ select public.my_agent_build_orgs() $$, '42501', null, 'anon cannot call it');
reset role;

select * from finish();
rollback;
