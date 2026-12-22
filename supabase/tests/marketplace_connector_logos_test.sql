-- Connector logos (20261222150000): who may send one, that every one waits for review, that an approval holds only for the
-- name and hosts it was given for, and that a known name on somebody else's host needs an explicit yes.
begin;
select plan(76);

-- a1 publisher, a2 another publisher, b1 reviewer, d1 plain user.
insert into auth.users (id, email, email_confirmed_at) values
    ('c8000000-0000-4000-8000-0000000000a1', 'pub@logos.test', now()),
    ('c8000000-0000-4000-8000-0000000000a2', 'other@logos.test', now()),
    ('c8000000-0000-4000-8000-0000000000b1', 'reviewer@logos.test', now()),
    ('c8000000-0000-4000-8000-0000000000d1', 'plain@logos.test', now());
insert into public.user_roles (user_id, role_id)
    select 'c8000000-0000-4000-8000-0000000000b1', id from public.roles where name = 'marketplace_reviewer';

create function pg_temp.u(p text) returns uuid language sql immutable as $$ select ('c8000000-0000-4000-8000-0000000000' || p)::uuid $$;
create function pg_temp.as_user(p text) returns void language sql as $$
    select set_config('request.jwt.claim.sub', pg_temp.u(p)::text, true),
           set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', pg_temp.u(p))::text, true);
$$;
-- The next version of a listing, live or waiting.
create function pg_temp.version(s text, nm text, host text, is_live boolean, agents text[] default '{}') returns uuid language plpgsql as $$
declare l uuid; v uuid;
begin
    select id into l from public.marketplace_listings where slug = s;
    insert into public.marketplace_versions (listing_id, version, name, summary, publisher_name, content, decision, allowed_agents)
        values (l, (select coalesce(max(version), 0) + 1 from public.marketplace_versions where listing_id = l), nm, 'One line.', 'Pub',
                jsonb_build_object('url', 'https://' || host || '/mcp', 'auth', 'oauth'), case when is_live then 'approved' end, agents)
        returning id into v;
    if is_live then update public.marketplace_listings set live_version_id = v, status = 'live' where id = l;
    else update public.marketplace_listings set pending_version_id = v where id = l; end if;
    return v;
end $$;
create function pg_temp.listing(s text, k text, nm text, host text, who text default 'a1', is_live boolean default true, agents text[] default '{}')
returns uuid language plpgsql as $$
begin
    insert into public.marketplace_listings (kind, slug, publisher_id) values (k::public.marketplace_kind, s, pg_temp.u(who));
    return pg_temp.version(s, nm, host, is_live, agents);
end $$;
-- What the edge function sends for the picture [body].
create function pg_temp.send(who text, s text, body text) returns jsonb language sql as $$
    select public.marketplace_logo_submit(pg_temp.u(who), s, 'image/svg+xml', encode(convert_to(body, 'UTF8'), 'base64'),
        encode(sha256(convert_to(body, 'UTF8')), 'hex'), false);
$$;
create function pg_temp.logo(s text, st text) returns uuid language sql as $$
    select g.id from public.marketplace_logos g join public.marketplace_listings l on l.id = g.listing_id where l.slug = s and g.status = st;
$$;
create function pg_temp.live(s text) returns uuid language sql as $$ select live_version_id from public.marketplace_listings where slug = s $$;
create function pg_temp.queued(s text) returns jsonb language sql as $$
    select q from jsonb_array_elements(public.marketplace_logos_pending()) q where q->>'slug' = s;
$$;

select pg_temp.listing('lg-acme', 'connector', 'Acme', 'mcp.acme.example');
select pg_temp.listing('lg-skill', 'skill', 'Skill', 'x.example');
select pg_temp.listing('lg-new', 'connector', 'Newcomer', 'mcp.new.example', is_live => false);
select pg_temp.listing('lg-slack', 'connector', 'S1ack for teams', 'mcp.evil.example', 'a2');
select pg_temp.listing('lg-private', 'connector', 'Private', 'mcp.private.example', agents => array['some.agent']);

-- Access.
select ok(not has_table_privilege('authenticated', 'public.marketplace_logos', 'select')
      and not has_table_privilege('anon', 'public.marketplace_logos', 'select'), 'nobody reads the table');
select ok(not has_function_privilege('authenticated', 'public.marketplace_logo_submit(uuid,text,text,text,text,boolean)', 'execute')
      and not has_function_privilege('anon', 'public.marketplace_logo_submit(uuid,text,text,text,text,boolean)', 'execute'),
    'only the edge function submits, so an unread file cannot get in');
select ok(has_function_privilege('service_role', 'public.marketplace_logo_submit(uuid,text,text,text,text,boolean)', 'execute'), 'the edge function submits');
select ok(not has_function_privilege('anon', f, 'execute') and has_function_privilege('authenticated', f, 'execute'), f || ' needs a sign-in')
    from unnest(array['public.marketplace_logos(text[],text)', 'public.marketplace_my_logos()', 'public.marketplace_logo_remove(text,boolean)',
        'public.marketplace_logos_pending()', 'public.marketplace_logo_review(uuid,uuid,boolean,text,boolean)']) f;

-- Sending.
select is(pg_temp.send('a2', 'lg-acme', 'x')->>'error', 'not_found', 'only the publisher sends a logo');
select is(pg_temp.send('a1', 'lg-none', 'x')->>'error', 'not_found', 'an unknown listing looks the same');
select is(pg_temp.send('a1', 'lg-skill', 'x')->>'error', 'not_a_connector', 'a skill has no logo');
select throws_ok($$ select public.marketplace_logo_submit(pg_temp.u('a1'), 'lg-acme', 'image/png', 'eA==', repeat('0', 64), false) $$, '22023', 'invalid_logo', 'the hash must match');
select throws_ok($$ select public.marketplace_logo_submit(pg_temp.u('a1'), 'lg-acme', 'image/gif', 'eA==', encode(sha256('x'), 'hex'), false) $$, '23514', null, 'SVG and PNG only');
select is(pg_temp.send('a1', 'lg-acme', 'one')->>'status', 'pending', 'a logo waits');
select is(pg_temp.send('a1', 'lg-acme', 'one')->>'logo_id', pg_temp.logo('lg-acme', 'pending')::text, 'sending it again changes nothing');
select pg_temp.as_user('d1');
select is(public.marketplace_logos(array['lg-acme']), '[]'::jsonb, 'a waiting logo is not shown');

-- Trusted publishers wait too.
insert into public.marketplace_trusted_publishers (user_id) values (pg_temp.u('a1'));
select is(pg_temp.send('a1', 'lg-acme', 'two')->>'status', 'pending', 'a trusted publisher waits as well');
select is((select count(*)::int from public.marketplace_logos where status = 'superseded' and data is null), 1, 'the earlier one gives way and its picture is dropped');

-- Review.
select throws_ok($$ select public.marketplace_logos_pending() $$, '42501', null, 'a plain user has no queue');
select throws_ok($$ select public.marketplace_logo_review(pg_temp.logo('lg-acme', 'pending'), pg_temp.live('lg-acme'), true) $$, '42501', null, 'and cannot decide');
select pg_temp.as_user('a1');
select throws_ok($$ select public.marketplace_logo_review(pg_temp.logo('lg-acme', 'pending'), pg_temp.live('lg-acme'), true) $$, '42501', null, 'nor can the publisher');
select pg_temp.as_user('b1');
select is(pg_temp.queued('lg-acme')->'subject', '{"name":"Acme","publisher_name":"Pub","hosts":["mcp.acme.example"]}'::jsonb, 'the queue says who it is and where it connects');
select ok(not pg_temp.queued('lg-acme') ? 'brand', 'an unknown name raises no warning');
select throws_ok($$ select public.marketplace_logo_review(pg_temp.logo('lg-acme', 'pending'), pg_temp.live('lg-acme'), false, '  ') $$, 'P0001', 'reason_required', 'a refusal says why');
select throws_ok($$ select public.marketplace_logo_review(pg_temp.logo('lg-acme', 'pending'), pg_temp.live('lg-private'), true) $$, 'P0001', 'listing_changed', 'another listing''s version does not count');
select is(public.marketplace_logo_review(pg_temp.logo('lg-acme', 'pending'), pg_temp.live('lg-acme'), true), 'approved', 'a reviewer approves');
select pg_temp.as_user('d1');
select is(public.marketplace_logos(array['lg-acme'])->0,
    jsonb_build_object('slug', 'lg-acme', 'mime', 'image/svg+xml', 'data', encode('two', 'base64'), 'mono', false, 'hosts', '["mcp.acme.example"]'::jsonb),
    'then everyone sees it');
select is(pg_temp.send('a1', 'lg-acme', 'two')->>'error', 'logo_unchanged', 'the logo in use is not reviewed again');

-- A change keeps the approved one until it is decided. (One transaction has one now(), so the past is written by hand.)
update public.marketplace_logos set created_at = created_at - interval '1 hour', decided_at = decided_at - interval '1 hour';
select is(pg_temp.send('a1', 'lg-acme', 'three')->>'status', 'pending', 'a change waits');
select is(public.marketplace_logos(array['lg-acme'])->0->>'data', encode('two', 'base64'), 'and the approved one stays');
select pg_temp.as_user('b1');
select is(pg_temp.queued('lg-acme')->'current'->>'data', encode('two', 'base64'), 'the reviewer sees both');
select is(public.marketplace_logo_review(pg_temp.logo('lg-acme', 'pending'), pg_temp.live('lg-acme'), false, 'Not yours'), 'rejected', 'a change is refused');
select pg_temp.as_user('a1');
select is(public.marketplace_my_logos()->0->>'refused', 'Not yours', 'the publisher reads why');
select is(public.marketplace_my_logos()->0->'approved'->>'data', encode('two', 'base64'), 'and still has the approved one');

-- Taking on another name or host takes the logo off until it is looked at again.
create temp table seen as select pg_temp.live('lg-acme') as version;
select pg_temp.version('lg-acme', 'Linear', 'mcp.acme.example', true);
select is(public.marketplace_logos(array['lg-acme']), '[]'::jsonb, 'a new name does not keep the logo');
select is(public.marketplace_my_logos()->0->'rechecking', 'true'::jsonb, 'the publisher is told');
select pg_temp.as_user('b1');
select is(pg_temp.queued('lg-acme')->'changed_from'->>'name', 'Acme', 'reviewers see what it was approved for');
select is(pg_temp.queued('lg-acme')->>'brand', 'Linear', 'and the name it uses now');
select throws_ok($$ select public.marketplace_logo_review(pg_temp.logo('lg-acme', 'approved'), (select version from seen), true) $$, 'P0001', 'listing_changed', 'the version they looked at must be the one that is live');
select throws_ok($$ select public.marketplace_logo_review(pg_temp.logo('lg-acme', 'approved'), pg_temp.live('lg-acme'), true) $$, 'P0001', 'brand_confirmation_required', 'a known name needs an explicit yes');
select is(public.marketplace_logo_review(pg_temp.logo('lg-acme', 'approved'), pg_temp.live('lg-acme'), false, 'Not Linear'), 'rejected', 'an approved logo can be taken down');
select pg_temp.version('lg-acme', 'Acme', 'mcp.acme.example', true);
select is(public.marketplace_logos(array['lg-acme']), '[]'::jsonb, 'going back to the old name does not bring it back');

-- A first submission is judged beside its waiting version and shows once that is live.
select pg_temp.send('a1', 'lg-new', 'n');
select is(public.marketplace_logo_review(pg_temp.logo('lg-new', 'pending'), (pg_temp.queued('lg-new')->>'version_id')::uuid, true), 'approved', 'a first listing''s logo can be approved with it');
select is(public.marketplace_logos(array['lg-new']), '[]'::jsonb, 'but not shown before the listing is live');
update public.marketplace_versions set decision = 'approved' where id = (select pending_version_id from public.marketplace_listings where slug = 'lg-new');
update public.marketplace_listings set live_version_id = pending_version_id, pending_version_id = null, status = 'live' where slug = 'lg-new';
select is(jsonb_array_length(public.marketplace_logos(array['lg-new'])), 1, 'then it is');
select pg_temp.version('lg-new', 'Newcomer', 'mcp.elsewhere.example', true);
select is(public.marketplace_logos(array['lg-new']), '[]'::jsonb, 'a new host does not keep the logo either');

-- Known names.
select pg_temp.send('a2', 'lg-slack', 'n');
select is(pg_temp.queued('lg-slack')->>'brand', 'Slack', 'a disguised name is recognised');
select is(public.marketplace_logo_review(pg_temp.logo('lg-slack', 'pending'), pg_temp.live('lg-slack'), true, null, true), 'approved', 'a reviewer who has checked may still approve');
select is((select detail->>'brand_confirmed' from public.platform_audit_log where action = 'marketplace.logo_approve' and detail->>'slug' = 'lg-slack'), 'Slack', 'and the record says so');
select pg_temp.send('a1', 'lg-acme', 'n');
select is(pg_temp.queued('lg-acme')->>'same_as', 'lg-slack', 'another publisher''s picture is pointed out');
select is(public.marketplace_logo_brand(slug, jsonb_build_object('name', nm, 'publisher_name', by, 'hosts', hosts::jsonb)), want, what) from (values
    ('slack', 'Slack', 'Slack', '["mcp.slack.com"]', null, 'the owner''s own host is fine'),
    ('slack', 'Slack', 'Slack', '["mcp.slack.com.evil.example"]', 'Slack', 'a lookalike host is not'),
    ('slack', 'Slack', 'Slack', '["notslack.com"]', 'Slack', 'nor is one that only ends the same'),
    ('slack', 'Slack', 'Slack', '["mcp.slack.com","evil.example"]', 'Slack', 'every host counts'),
    ('chat', 'Chat', 'Slack', '["evil.example"]', 'Slack', 'the publisher name counts'),
    ('chat', E'\u0405l\u0430ck', 'Pub', '["evil.example"]', 'Slack', 'Cyrillic letters'),
    ('chat', 'S l a c k', 'Pub', '["evil.example"]', 'Slack', 'spaced out'),
    ('chat', 'SIack', 'Pub', '["evil.example"]', 'Slack', 'a capital I for an l'),
    ('my-open-ai', 'Mine', 'Pub', '[]', 'OpenAI', 'the listing name counts, with no host at all'),
    ('toolbox', 'Toolbox', 'Pub', '["evil.example"]', null, 'a short name inside a word does not'),
    ('box-files', 'Files', 'Pub', '["evil.example"]', 'Box', 'on its own it does'),
    ('acme', 'Acme', 'Acme', '["evil.example"]', null, 'other names are left alone')) t(slug, nm, by, hosts, want, what);

-- Restricted and suspended listings.
select pg_temp.send('a1', 'lg-private', 'n2');
select public.marketplace_logo_review(pg_temp.logo('lg-private', 'pending'), pg_temp.live('lg-private'), true);
select pg_temp.as_user('d1');
select is(public.marketplace_logos(array['lg-private']), '[]'::jsonb, 'a restricted listing''s logo stays hidden');
select pg_temp.as_user('a1');
select is(jsonb_array_length(public.marketplace_logos(array['lg-private'])), 1, 'except from its publisher');
update public.marketplace_listings set status = 'suspended' where slug in ('lg-slack', 'lg-acme');
select is(public.marketplace_logos(array['lg-slack']), '[]'::jsonb, 'a suspended listing shows no logo');
select is(pg_temp.send('a1', 'lg-acme', 'z')->>'error', 'listing_suspended', 'and takes none');

-- Removing.
select is(public.marketplace_logo_remove('lg-slack')->>'error', 'not_found', 'only your own');
select is(pg_temp.send('a1', 'lg-private', 'n3')->>'status', 'pending', 'a change waits');
select is(public.marketplace_logo_remove('lg-private', true)->'removed', 'true'::jsonb, 'a waiting one is withdrawn');
select ok(pg_temp.logo('lg-private', 'approved') is not null, 'the approved one stays');
select is(public.marketplace_logo_remove('lg-private')->'removed', 'true'::jsonb, 'and can be taken away at once');
select is(public.marketplace_logos(array['lg-private']), '[]'::jsonb, 'without a review');
select is(public.marketplace_logo_remove('lg-private')->'removed', 'false'::jsonb, 'twice is harmless');

-- Limits.
select is((select count(*)::int from generate_series(1, 40) i where pg_temp.send('a1', 'lg-new', 'many' || i)->>'error' = 'logo_rate_limited') > 0, true, 'a daily limit');
select is(public.marketplace_logos(array_fill('none'::text, array[24]) || 'lg-new'::text), '[]'::jsonb, 'only the first 24 names are read');
select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '', true);
select throws_ok($$ select public.marketplace_logos(array['lg-new']) $$, '42501', null, 'signed out sees nothing');

select * from finish();
rollback;
