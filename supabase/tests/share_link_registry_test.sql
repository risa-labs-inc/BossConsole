-- pgTAP tests for 20261214120000_share_link_registry: register/update/preview/admit/admitted RPCs, grants, caps, audit.
-- Run with: supabase test db
begin;
select plan(84);

-- o1 owner (has a name), o2 another owner, o3 rate-limited owner; v1..v6 visitors:
-- v4 has a revoked A2A link with o1, v5 a pending request to o1, v6 a declined one from o1.
insert into auth.users (id, email, email_confirmed_at, raw_user_meta_data) values
    ('e5100000-0000-4000-8000-0000000000a1', 'olivia@share-sl.test', now(), '{"full_name":"Olivia Owner"}'),
    ('e5100000-0000-4000-8000-0000000000a2', 'otto@share-sl.test', now(), '{}'),
    ('e5100000-0000-4000-8000-0000000000a3', 'oona@share-sl.test', now(), '{}'),
    ('e5100000-0000-4000-8000-0000000000b1', 'vic@share-sl.test', now(), '{}'),
    ('e5100000-0000-4000-8000-0000000000b2', 'val@share-sl.test', now(), '{}'),
    ('e5100000-0000-4000-8000-0000000000b4', 'vera@share-sl.test', now(), '{}'),
    ('e5100000-0000-4000-8000-0000000000b5', 'vito@share-sl.test', now(), '{}'),
    ('e5100000-0000-4000-8000-0000000000b6', 'viv@share-sl.test', now(), '{}');

create function pg_temp.u(p text) returns uuid language sql immutable as $$
    select ('e5100000-0000-4000-8000-0000000000' || p)::uuid $$;

insert into public.fluck_peer_links (requester_id, recipient_id, status, responded_at) values
    (pg_temp.u('a1'), pg_temp.u('b4'), 'revoked', now()),
    (pg_temp.u('b5'), pg_temp.u('a1'), 'pending', null),
    (pg_temp.u('a1'), pg_temp.u('b6'), 'declined', now());

-- The owners' pods: share links may only route to the caller's own fluck_web_instances.
insert into public.fluck_web_instances (user_id, instance_id, label, agent_name, endpoint_url) values
    (pg_temp.u('a1'), 'aaaa-max', 'Pod', 'Max', 'https://aaaa.share-sl.test'),
    (pg_temp.u('a1'), 'aaaa2-max', 'Pod 2', 'Max', 'https://aaaa2.share-sl.test'),
    (pg_temp.u('a2'), 'bbbb-max', 'Pod', 'Max', 'https://bbbb.share-sl.test'),
    (pg_temp.u('a3'), 'cccc-max', 'Pod', 'Max', 'https://cccc.share-sl.test');

-- The provisioner is authoritative for hosted pod ownership; clients can forge heartbeat rows.
insert into public.platform_inventory_sources
    (deployment,last_snapshot_id,last_attempt_at,runtime_available,optimist_configured,max_configured)
values ('share-sl-test',gen_random_uuid(),now(),true,true,true),
       ('share-sl-test-alt',gen_random_uuid(),now(),true,true,true);
insert into public.platform_pod_inventory
    (deployment,instance_id,state,capacity,tier,runtime_state,health,started_at)
values ('share-sl-test','aaaa','active',1,'standard','running','healthy',0),
       ('share-sl-test-alt','aaaa2','active',1,'standard','running','healthy',0),
       ('share-sl-test','bbbb','active',1,'standard','running','healthy',0),
       ('share-sl-test','cccc','active',1,'standard','running','healthy',0);
insert into public.platform_pod_owners(deployment,instance_id,user_id,state)
values ('share-sl-test','aaaa',pg_temp.u('a1'),'assigned'),
       ('share-sl-test-alt','aaaa2',pg_temp.u('a1'),'assigned'),
       ('share-sl-test','bbbb',pg_temp.u('a2'),'assigned'),
       ('share-sl-test','cccc',pg_temp.u('a3'),'assigned');

create temp table hs (k text primary key, h text) on commit drop;
insert into hs select k, encode(extensions.digest('share-sl-token-' || k, 'sha256'), 'hex')
    from unnest(array['g1', 'r1', 'e1', 'f1', 'unknown', 'capnew', 'o3new']) k;
insert into hs values ('cap7', encode(extensions.digest('share-sl-cap-7', 'sha256'), 'hex'));
grant select on hs to authenticated, anon;
create function pg_temp.h(p text) returns text language sql stable as $$ select h from hs where k = p $$;
create function pg_temp.as_user(p text) returns void language sql as $$
    select set_config('request.jwt.claim.sub', pg_temp.u(p)::text, true),
           set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', pg_temp.u(p))::text, true);
$$;
grant execute on function pg_temp.u(text), pg_temp.h(text), pg_temp.as_user(text) to authenticated, anon;

-- ---- shape and grants ----
select ok((select bool_and(relrowsecurity) from pg_class where oid in
    ('public.share_links'::regclass, 'public.share_link_admissions'::regclass, 'public.share_link_events'::regclass)),
    'all three tables enable RLS');
select ok(not exists (select 1 from unnest(array['anon', 'authenticated']) r,
                          unnest(array['public.share_links', 'public.share_link_admissions', 'public.share_link_events']) t,
                          unnest(array['SELECT', 'INSERT', 'UPDATE', 'DELETE']) pr
                      where has_table_privilege(r, t, pr)),
    'clients hold no table privileges');
select ok(not exists (select 1 from pg_policies where tablename in ('share_links', 'share_link_admissions', 'share_link_events')),
    'no client policies');
select ok((select bool_and(prosecdef and 'search_path=""' = any(proconfig)) from pg_proc where oid in (
    'public.share_link_register(text,text,text,text,timestamptz,int)'::regprocedure,
    'public.share_link_update(text,text,timestamptz,int,boolean)'::regprocedure,
    'public.share_link_preview(text)'::regprocedure, 'public.share_link_admit(text,text)'::regprocedure,
    'public.share_link_admitted(text)'::regprocedure)), 'RPCs are security definer with an empty search_path');
select ok(has_function_privilege('anon', 'public.share_link_preview(text)', 'EXECUTE')
      and has_function_privilege('authenticated', 'public.share_link_preview(text)', 'EXECUTE'),
    'anon and authenticated can preview');
select ok(not has_function_privilege('anon', 'public.share_link_register(text,text,text,text,timestamptz,int)', 'EXECUTE')
      and not has_function_privilege('anon', 'public.share_link_update(text,text,timestamptz,int,boolean)', 'EXECUTE')
      and not has_function_privilege('anon', 'public.share_link_admit(text,text)', 'EXECUTE')
      and not has_function_privilege('anon', 'public.share_link_admitted(text)', 'EXECUTE'),
    'anon cannot call register/update/admit/admitted');
select ok(has_function_privilege('authenticated', 'public.share_link_register(text,text,text,text,timestamptz,int)', 'EXECUTE')
      and has_function_privilege('authenticated', 'public.share_link_update(text,text,timestamptz,int,boolean)', 'EXECUTE')
      and has_function_privilege('authenticated', 'public.share_link_admit(text,text)', 'EXECUTE')
      and has_function_privilege('authenticated', 'public.share_link_admitted(text)', 'EXECUTE'),
    'authenticated can call register/update/admit/admitted');
select ok(not exists (select 1 from unnest(array['anon', 'authenticated']) r,
                          unnest(array['public.share_link_clean_text(text,int)', 'public.share_link_audit(text,text,uuid,uuid,jsonb)',
                                       'public.share_link_state(public.share_links)']) f
                      where has_function_privilege(r, f, 'EXECUTE')),
    'internal helpers are not client-callable');
select is((select provolatile::text from pg_proc where oid = 'public.share_link_preview(text)'::regprocedure), 's',
    'preview is STABLE');

-- ---- clients reach nothing directly ----
set local role anon;
select throws_ok($q$ select public.share_link_register(pg_temp.h('g1'), 'group', 'x-max', 't') $q$, '42501', null,
    'anon cannot register');
select throws_ok($q$ select public.share_link_admit_group(pg_temp.h('g1'), 'vic@share-sl.test') $q$, '42501', null,
    'anon cannot admit');
select throws_ok($q$ select public.share_link_admitted(pg_temp.h('g1')) $q$, '42501', null, 'anon cannot ask admitted');
select throws_ok($q$ select 1 from public.share_links $q$, '42501', null, 'anon cannot read share_links');
reset role;
select pg_temp.as_user('a1');
set local role authenticated;
select throws_ok($q$ select 1 from public.share_links $q$, '42501', null, 'authenticated cannot read share_links');
select throws_ok($q$ select 1 from public.share_link_admissions $q$, '42501', null, 'authenticated cannot read admissions');
select throws_ok($q$ select 1 from public.share_link_events $q$, '42501', null, 'authenticated cannot read events');
select throws_ok($q$ insert into public.share_link_events (token_ref, event) values ('aaaaaaaaaaaa', 'register') $q$,
    '42501', null, 'authenticated cannot write events');

-- ---- register ----
select is(public.share_link_register(pg_temp.h('g1'), 'group', 'aaaa-max', E'  Team\x01 Rocket\n  ', '2099-01-01T00:00:00Z', 50),
    '{"ok":true}'::jsonb, 'owner registers a group link');
select is(public.share_link_register('ABC', 'group', 'aaaa-max', 't'), '{"ok":false,"error":"invalid"}'::jsonb, 'malformed hash is invalid');
select is(public.share_link_register(pg_temp.h('unknown'), 'chat', 'aaaa-max', 't'), '{"ok":false,"error":"invalid"}'::jsonb,
    'unknown kind is invalid');
select is(public.share_link_register(pg_temp.h('unknown'), 'group', 'bad id/x', 't'), '{"ok":false,"error":"invalid"}'::jsonb,
    'bad instance id is invalid');
select is(public.share_link_register(pg_temp.h('unknown'), 'group', 'aaaa-max', 't', null, 0), '{"ok":false,"error":"invalid"}'::jsonb,
    'max_uses 0 is invalid');
reset role;
select is((select row(title, inviter_name, kind, instance_id, max_uses, uses, owner_id = pg_temp.u('a1'))::text
           from public.share_links where token_hash = pg_temp.h('g1')),
    '("Team Rocket",Olivia,group,aaaa-max,50,0,t)', 'title is cleaned, inviter is the owner''s first name');

select pg_temp.as_user('a2');
set local role authenticated;
select is(public.share_link_register(pg_temp.h('g1'), 'group', 'bbbb-max', 'Mine now'),
    '{"ok":false,"error":"token_taken"}'::jsonb, 'another owner cannot take a registered token');
select is(public.share_link_update(pg_temp.h('g1'), 'Hijack'), '{"ok":false,"error":"not_found"}'::jsonb,
    'another owner cannot update it (not_found)');
select is(public.share_link_update(pg_temp.h('g1'), null, null, null, true), '{"ok":false,"error":"not_found"}'::jsonb,
    'another owner cannot revoke it (not_found)');
reset role;

select pg_temp.as_user('a1');
set local role authenticated;
select is(public.share_link_register(pg_temp.h('g1'), 'group', 'aaaa2-max', repeat('x', 200), '2099-01-01T00:00:00Z', 2),
    '{"ok":true}'::jsonb, 'the owner re-registers (refresh)');
reset role;
select is((select row(char_length(title), instance_id, max_uses, owner_id = pg_temp.u('a1'))::text
           from public.share_links where token_hash = pg_temp.h('g1')),
    '(120,aaaa2-max,2,t)', 're-register refreshes instance and cap, cuts the title to 120');

select pg_temp.as_user('a1');
set local role authenticated;
select is(public.share_link_register(pg_temp.h('unknown'), 'group', 'zzzz-max', 't'),
    '{"ok":false,"error":"instance_unknown"}'::jsonb, 'an unknown instance is refused');
select is(public.share_link_register(pg_temp.h('unknown'), 'group', 'bbbb-max', 't'),
    '{"ok":false,"error":"instance_unknown"}'::jsonb, 'another user''s instance is refused');
select is(public.share_link_register(pg_temp.h('g1'), 'group', 'bbbb-max', 'Moved', '2099-01-01T00:00:00Z', 2),
    '{"ok":false,"error":"instance_unknown"}'::jsonb, 'a refresh to another user''s instance is refused');
reset role;
select is((select row(instance_id, char_length(title))::text from public.share_links where token_hash = pg_temp.h('g1')),
    '(aaaa2-max,120)', 'the refused refresh changed nothing');

select pg_temp.as_user('a1');
set local role authenticated;
select is(public.share_link_update(pg_temp.h('unknown'), 'x'), '{"ok":false,"error":"not_found"}'::jsonb,
    'updating an unknown link is not_found');
select is(public.share_link_update(pg_temp.h('g1'), ' Team Rocket '), '{"ok":true}'::jsonb, 'owner renames the link');
select is(public.share_link_update(pg_temp.h('g1'), null, null, 0), '{"ok":false,"error":"invalid"}'::jsonb,
    'update with a bad cap is invalid');

-- ---- preview ----
set local role anon;
select is(public.share_link_preview(pg_temp.h('unknown')), '{"state":"invalid"}'::jsonb, 'unknown token previews invalid');
select is(public.share_link_preview('not-a-hash'), '{"state":"invalid"}'::jsonb, 'malformed token previews invalid');
select is(public.share_link_preview(pg_temp.h('g1')) - 'expires_at',
    '{"state":"open","kind":"group","title":"Team Rocket","inviter_name":"Olivia","instance_id":"aaaa2-max"}'::jsonb,
    'open link previews title, inviter and instance (rename kept the expiry)');
select is((public.share_link_preview(pg_temp.h('g1'))->>'expires_at')::timestamptz, '2099-01-01T00:00:00Z'::timestamptz,
    'open preview carries the expiry');
select ok(not (public.share_link_preview(pg_temp.h('g1'))::text ~* '(owner|email|e5100000|share-sl\.test)'),
    'preview never carries an owner id or email');
reset role;

-- revoked, expired and capped links
select pg_temp.as_user('a1');
set local role authenticated;
select is(public.share_link_register(pg_temp.h('r1'), 'share', 'aaaa-max', 'Secret plan'), '{"ok":true}'::jsonb, 'register r1');
select is(public.share_link_register(pg_temp.h('e1'), 'brainstorm', 'aaaa-max', 'Old board', now() - interval '1 day'),
    '{"ok":true}'::jsonb, 'register an already-expired e1');
select is(public.share_link_register(pg_temp.h('f1'), 'page', 'aaaa-max', 'One seat', null, 1), '{"ok":true}'::jsonb,
    'register f1 with one use');
select is(public.share_link_update(pg_temp.h('r1'), null, null, null, true), '{"ok":true}'::jsonb, 'owner revokes r1');
select is(public.share_link_update(pg_temp.h('r1'), 'Back'), '{"ok":false,"error":"revoked"}'::jsonb, 'a revoke is final for updates');
select is(public.share_link_register(pg_temp.h('r1'), 'share', 'aaaa-max', 'Again'), '{"ok":false,"error":"revoked"}'::jsonb,
    'a revoke is final for re-registers');
reset role;
select pg_temp.as_user('a2');
set local role authenticated;
select is(public.share_link_register(pg_temp.h('r1'), 'share', 'bbbb-max', 'Mine'), '{"ok":false,"error":"token_taken"}'::jsonb,
    'a revoked token stays taken for others');
set local role anon;
select is(public.share_link_preview(pg_temp.h('r1')), '{"state":"revoked","kind":"share"}'::jsonb,
    'revoked preview: state and kind only');
select is(public.share_link_preview(pg_temp.h('e1')), '{"state":"expired","kind":"brainstorm"}'::jsonb,
    'expired preview: state and kind only');
reset role;

-- ---- admit ----
select pg_temp.as_user('a1');
set local role authenticated;
select is(public.share_link_admit_group(pg_temp.h('g1'), '  VIC@Share-SL.test '),
    jsonb_build_object('ok', true, 'already', false, 'subject_id', pg_temp.u('b1')), 'owner admits vic (email case-insensitive)');
reset role;
select is((select row(status, requester_id = pg_temp.u('a1'), recipient_id = pg_temp.u('b1'), responded_at is not null)::text
           from public.fluck_peer_links where least(requester_id, recipient_id) = least(pg_temp.u('a1'), pg_temp.u('b1'))
             and greatest(requester_id, recipient_id) = greatest(pg_temp.u('a1'), pg_temp.u('b1'))),
    '(accepted,t,t,t)', 'admit creates an accepted owner->visitor peer link');
select is((select count(*)::int from public.share_link_admissions where token_hash = pg_temp.h('g1') and subject_id = pg_temp.u('b1')),
    1, 'admission recorded');
select is((select uses from public.share_links where token_hash = pg_temp.h('g1')), 1, 'one use counted');

select pg_temp.as_user('a1');
set local role authenticated;
select is(public.share_link_admit_group(pg_temp.h('g1'), 'vic@share-sl.test'),
    jsonb_build_object('ok', true, 'already', true, 'subject_id', pg_temp.u('b1')), 'admitting vic again is already');
select is(public.share_link_admit_group(pg_temp.h('g1'), 'nobody@share-sl.test'), '{"ok":false,"error":"no_account"}'::jsonb,
    'unknown email is no_account');
select is(public.share_link_admit_group(pg_temp.h('g1'), 'olivia@share-sl.test'), '{"ok":false,"error":"self"}'::jsonb,
    'the owner cannot admit themselves');
select is(public.share_link_admit_group(pg_temp.h('g1'), 'vera@share-sl.test'), '{"ok":false,"error":"peer_revoked"}'::jsonb,
    'a revoked peer link is not overridden');
select is(public.share_link_admit_group(pg_temp.h('g1'), 'vito@share-sl.test'),
    jsonb_build_object('ok', true, 'already', false, 'subject_id', pg_temp.u('b5')), 'a pending peer request is accepted by admit');
reset role;
select is((select uses from public.share_links where token_hash = pg_temp.h('g1')), 2,
    'already, refusals and peer_revoked did not count uses');
select is((select string_agg(status, ',' order by status) from public.fluck_peer_links
           where pg_temp.u('a1') in (requester_id, recipient_id) and pg_temp.u('b5') in (requester_id, recipient_id)),
    'accepted', 'the pending row became accepted (no second row)');
select is((select count(*)::int from public.share_link_admissions where subject_id = pg_temp.u('b4')), 0,
    'no admission for the revoked peer');

select pg_temp.as_user('a1');
set local role authenticated;
select is(public.share_link_admit_group(pg_temp.h('g1'), 'viv@share-sl.test'), '{"ok":false,"error":"full"}'::jsonb,
    'cap of 2 reached: full');
select is(public.share_link_admit(pg_temp.h('f1'), 'viv@share-sl.test'),
    jsonb_build_object('ok', true, 'already', false, 'subject_id', pg_temp.u('b6')), 'declined peer link is accepted by admit');
select is(public.share_link_admit(pg_temp.h('f1'), 'val@share-sl.test'), '{"ok":false,"error":"full"}'::jsonb,
    'one-use link is full after one admission');
select is(public.share_link_admit(pg_temp.h('f1'), 'viv@share-sl.test'),
    jsonb_build_object('ok', true, 'already', true, 'subject_id', pg_temp.u('b6')), 'the admitted person is still already on a full link');
select is(public.share_link_admit(pg_temp.h('e1'), 'val@share-sl.test'), '{"ok":false,"error":"expired"}'::jsonb, 'expired link refuses');
select is(public.share_link_admit(pg_temp.h('r1'), 'val@share-sl.test'), '{"ok":false,"error":"revoked"}'::jsonb, 'revoked link refuses');
select is(public.share_link_admit(pg_temp.h('unknown'), 'val@share-sl.test'), '{"ok":false,"error":"invalid"}'::jsonb,
    'unknown link is invalid');
set local role anon;
select is(public.share_link_preview(pg_temp.h('f1')), '{"state":"full","kind":"page"}'::jsonb, 'full preview: state and kind only');
reset role;
select is((select status from public.fluck_peer_links where pg_temp.u('b6') in (requester_id, recipient_id)), 'accepted',
    'the declined row became accepted');

select pg_temp.as_user('a2');
set local role authenticated;
select is(public.share_link_admit(pg_temp.h('f1'), 'val@share-sl.test'), '{"ok":false,"error":"invalid"}'::jsonb,
    'a non-owner cannot admit');

-- ---- admitted ----
select pg_temp.as_user('b1');
select is(public.share_link_admitted(pg_temp.h('g1')),
    jsonb_build_object('admitted', true, 'owner_id', pg_temp.u('a1'), 'kind', 'group'), 'admitted visitor gets owner and kind');
select is(public.share_link_admitted(pg_temp.h('f1')), '{"admitted":false}'::jsonb, 'not admitted to another link');
select pg_temp.as_user('b2');
select is(public.share_link_admitted(pg_temp.h('g1')), '{"admitted":false}'::jsonb, 'a stranger is not admitted');
select pg_temp.as_user('a1');
select is(public.share_link_update(pg_temp.h('g1'), null, null, null, true), '{"ok":true}'::jsonb, 'owner revokes g1');
select pg_temp.as_user('b1');
select is(public.share_link_admitted(pg_temp.h('g1')), '{"admitted":false}'::jsonb, 'a revoked link admits nobody');
reset role;

-- ---- caps ----
insert into public.share_links (token_hash, kind, owner_id, instance_id)
    select encode(extensions.digest('share-sl-cap-' || i, 'sha256'), 'hex'), 'share', pg_temp.u('a2'), 'bbbb-max'
    from generate_series(1, 500) i;
insert into public.share_link_events (token_ref, event, actor_id)
    select 'abcdefabcdef', 'register', pg_temp.u('a3') from generate_series(1, 200);
select pg_temp.as_user('a2');
set local role authenticated;
select is(public.share_link_register(pg_temp.h('capnew'), 'share', 'bbbb-max', 'x'), '{"ok":false,"error":"rate_limited"}'::jsonb,
    '500 active links: a new one is rate_limited');
select is(public.share_link_register(pg_temp.h('cap7'), 'share', 'bbbb-max', 'y'),
    '{"ok":true}'::jsonb, 'an existing link can still be refreshed at the active cap');
select pg_temp.as_user('a3');
select is(public.share_link_register(pg_temp.h('o3new'), 'share', 'cccc-max', 'x'), '{"ok":false,"error":"rate_limited"}'::jsonb,
    '200 registrations in the hour: rate_limited');
reset role;

-- ---- audit ----
select ok(not exists (select 1 from public.share_link_events e join public.share_links l
                      on e::text like '%' || l.token_hash || '%'),
    'no event carries a full token hash');
select is((select string_agg(distinct event, ',' order by event) from public.share_link_events where token_ref = left(pg_temp.h('g1'), 12)),
    'admit,admit_refused,admitted_check,register,revoke,update', 'g1 events: every kind was audited');
select is((select string_agg(distinct detail->>'reason', ',' order by detail->>'reason') from public.share_link_events
           where event = 'admit_refused' and actor_id = pg_temp.u('a1')),
    'expired,full,no_account,peer_revoked,revoked,self', 'refusals carry their reasons');
select is((select count(*)::int from public.share_link_events where event = 'admit_refused' and actor_id = pg_temp.u('a2')
             and detail = '{"reason":"not_owner"}'), 1, 'a non-owner admit is audited as not_owner');
select is((select count(*)::int from public.share_link_events where event = 'admitted_check'), 1,
    'admitted_check is written only when admitted');

select * from finish();
rollback;
