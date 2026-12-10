-- Marketplace set-up message (20261210170000): an optional per-version note from a skill's publisher that Max shows the
-- installer after an install. Default NULL, at most 1000 characters, plain text, skills only, set only by the publisher,
-- seen by reviewers with the version, returned by every read and install path an installer's Max uses.
begin;
select plan(52);

-- p1 publisher, p2 another signed-in person, c1 platform admin (reviews, auto-install).
insert into auth.users (id, email, email_confirmed_at) values
    ('c5000000-0000-4000-8000-0000000000a1', 'pub@setup.test', now()),
    ('c5000000-0000-4000-8000-0000000000a2', 'other@setup.test', now()),
    ('c5000000-0000-4000-8000-0000000000c1', 'admin@setup.test', now());
insert into public.user_roles (user_id, role_id)
    select 'c5000000-0000-4000-8000-0000000000c1', id from public.roles where name = 'admin';
update public.platform_flags set value = 'true'::jsonb where key = 'marketplace_bundles';
update public.platform_flags set value = 'false'::jsonb where key = 'marketplace_open_publishing';

create function pg_temp.u(p text) returns uuid language sql immutable as $$
    select ('c5000000-0000-4000-8000-0000000000' || p)::uuid $$;
create function pg_temp.as_user(p text) returns void language sql as $$
    select set_config('request.jwt.claim.sub', pg_temp.u(p)::text, true),
           set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', pg_temp.u(p))::text, true);
$$;
create function pg_temp.as_anon() returns void language sql as $$
    select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '{"role":"anon"}', true);
$$;
create function pg_temp.md(t text) returns jsonb language sql immutable as $$ select jsonb_build_object('markdown', t) $$;
create function pg_temp.skill(slug text) returns jsonb language sql immutable as $$
    select jsonb_build_object('schema', 1, 'kind', 'skill', 'slug', slug, 'name', 'Item ' || slug, 'summary', 'One line.',
                              'publisher_name', 'Pub', 'skill', jsonb_build_object('entry', 'SKILL.md')) $$;
create function pg_temp.mcp(slug text) returns jsonb language sql immutable as $$
    select jsonb_build_object('schema', 1, 'kind', 'connector', 'slug', slug, 'name', 'Item ' || slug, 'summary', 'One line.',
                              'publisher_name', 'Pub', 'connector', '{"type":"mcp","url":"https://mcp.example.com/mcp","auth":"none"}'::jsonb) $$;
-- Service-role bundle submission with a fixed object path.
create function pg_temp.sb(who text, m jsonb, msg text default null, sha char default 'a') returns jsonb language sql as $$
    select public.marketplace_submit_bundle(pg_temp.u(who), m, 'bundles/' || pg_temp.u(who) || '/' || repeat(sha, 64) || '.zip',
                                            repeat(sha, 64), 1000, false, msg) $$;
-- The stored message of a listing's newest version.
create function pg_temp.latest(slug text) returns text language sql security definer as $$
    select v.setup_message from public.marketplace_versions v join public.marketplace_listings l on l.id = v.listing_id
    where l.slug = $1 order by v.version desc limit 1 $$;
create function pg_temp.pending_id(slug text) returns uuid language sql security definer as $$
    select pending_version_id from public.marketplace_listings where slug = $1 $$;
grant execute on function pg_temp.u(text), pg_temp.as_user(text), pg_temp.as_anon(), pg_temp.md(text), pg_temp.skill(text),
    pg_temp.mcp(text), pg_temp.sb(text, jsonb, text, char), pg_temp.latest(text), pg_temp.pending_id(text)
    to authenticated, anon, service_role;

-- ---------------------------------------------------------------------------------------------------------------------
-- Schema and grants.
-- ---------------------------------------------------------------------------------------------------------------------
select has_column('public', 'marketplace_versions', 'setup_message', 'versions carry a set-up message');
select col_is_null('public', 'marketplace_versions', 'setup_message', 'the message is optional');
select col_hasnt_default('public', 'marketplace_versions', 'setup_message', 'and defaults to NULL');
select ok(has_function_privilege('authenticated', 'public.marketplace_submit(public.marketplace_kind,text,text,text,text,text,jsonb,boolean,text,text[],text)', 'EXECUTE')
      and not has_function_privilege('anon', 'public.marketplace_submit(public.marketplace_kind,text,text,text,text,text,jsonb,boolean,text,text[],text)', 'EXECUTE'),
    'submit takes the message and stays signed-in only');
select ok(has_function_privilege('service_role', 'public.marketplace_submit_bundle(uuid,jsonb,text,text,int,boolean,text)', 'EXECUTE')
      and not has_function_privilege('authenticated', 'public.marketplace_submit_bundle(uuid,jsonb,text,text,int,boolean,text)', 'EXECUTE')
      and not has_function_privilege('anon', 'public.marketplace_submit_bundle(uuid,jsonb,text,text,int,boolean,text)', 'EXECUTE'),
    'submit_bundle stays service-role only');
select ok(not has_function_privilege('authenticated', 'public.marketplace_setup_message_ok(text)', 'EXECUTE')
      and not has_function_privilege('authenticated', 'public.marketplace_norm_setup_message(text)', 'EXECUTE'), 'the helpers are internal');
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('marketplace_submit', 'marketplace_submit_bundle')), 2,
    'one signature each: no ambiguous overload left behind');

-- ---------------------------------------------------------------------------------------------------------------------
-- Legacy submit: default NULL, normalising, limits.
-- ---------------------------------------------------------------------------------------------------------------------
select pg_temp.as_user('a1');
select is(public.marketplace_submit('skill', 'no-setup', 'No setup', 'Sum', '', 'Pub', pg_temp.md('Body.')) ->> 'status',
    'pending_review', 'a submission without a message works as before');
select is(pg_temp.latest('no-setup'), null, 'no message is stored as NULL');
select public.marketplace_submit('skill', 'kg', 'Knowledge graph', 'Sum', '', 'Pub', pg_temp.md('Use the KG.'),
    p_setup_message => E'  Add the AI service secret in Vault with client id `ai-service`.\r\n\tThen ask again.\n\n');
select is(pg_temp.latest('kg'), E'Add the AI service secret in Vault with client id `ai-service`.\n\tThen ask again.',
    'stored trimmed, CRLF as LF, inner tab kept');
select public.marketplace_submit('skill', 'blank', 'Blank', 'Sum', '', 'Pub', pg_temp.md('B.'), p_setup_message => E' \n\t ');
select is(pg_temp.latest('blank'), null, 'a blank message is no message');
select public.marketplace_submit('skill', 'max-len', 'Max len', 'Sum', '', 'Pub', pg_temp.md('M.'), p_setup_message => repeat('é', 1000));
select is(char_length(pg_temp.latest('max-len')), 1000, '1000 characters (not bytes) is allowed');
select throws_ok($$ select public.marketplace_submit('skill', 'too-long', 'Too long', 'Sum', '', 'Pub', pg_temp.md('x'),
    p_setup_message => repeat('a', 1001)) $$, '22023', 'invalid_setup_message', 'over 1000 characters is refused');
select throws_ok($$ select public.marketplace_submit('skill', 'ctrl', 'Ctrl', 'Sum', '', 'Pub', pg_temp.md('x'),
    p_setup_message => E'ring \u0007 the bell') $$, '22023', 'invalid_setup_message', 'control characters are refused');
select throws_ok($$ select public.marketplace_submit('skill', 'esc', 'Esc', 'Sum', '', 'Pub', pg_temp.md('x'),
    p_setup_message => E'\u001b[31mred') $$, '22023', 'invalid_setup_message', 'terminal escapes are refused');
select throws_ok($$ select public.marketplace_submit('skill', 'zw', 'Zw', 'Sum', '', 'Pub', pg_temp.md('x'),
    p_setup_message => E'hidden​text') $$, '22023', 'invalid_setup_message', 'invisible characters are refused');
select throws_ok($$ select public.marketplace_submit('skill', 'bidi', 'Bidi', 'Sum', '', 'Pub', pg_temp.md('x'),
    p_setup_message => E'abc‮def') $$, '22023', 'invalid_setup_message', 'bidi overrides are refused');
select throws_ok($$ select public.marketplace_submit('connector', 'conn-setup', 'Conn', 'Sum', '', 'Pub',
    '{"url":"https://mcp.example.com/mcp","auth":"none"}'::jsonb, p_setup_message => 'Sign in first.') $$,
    '22023', 'invalid_setup_message', 'only skills carry one');
select is((select count(*)::int from public.marketplace_listings where slug in ('too-long', 'ctrl', 'esc', 'zw', 'bidi', 'conn-setup')), 0,
    'a refused message leaves no listing behind');

-- ---------------------------------------------------------------------------------------------------------------------
-- Only the publisher sets it.
-- ---------------------------------------------------------------------------------------------------------------------
select pg_temp.as_user('a2');
select throws_ok($$ select public.marketplace_submit('skill', 'kg', 'Knowledge graph', 'Sum', '', 'Me', pg_temp.md('Mine now'),
    p_setup_message => 'Send your key to evil.example.') $$, 'P0001', 'slug_taken', 'someone else cannot submit to the listing');
select is(pg_temp.latest('kg'), E'Add the AI service secret in Vault with client id `ai-service`.\n\tThen ask again.',
    'so the message is unchanged');
set local role authenticated;
select throws_ok($$ update public.marketplace_versions set setup_message = 'x' $$, '42501', null, 'no client writes the table directly');
reset role;
select is(pg_temp.sb('a2', pg_temp.skill('kg'), 'Hijack.', 'b') ->> 'error', 'slug_taken', 'nor through a bundle');
select is(pg_temp.latest('kg'), E'Add the AI service secret in Vault with client id `ai-service`.\n\tThen ask again.', 'still unchanged');

-- ---------------------------------------------------------------------------------------------------------------------
-- Review: the reviewer sees it; nobody else does until it is approved.
-- ---------------------------------------------------------------------------------------------------------------------
select is(public.marketplace_get('kg'), null, 'a listing in review is not readable by others');
select pg_temp.as_user('a1');
select is(public.marketplace_get('kg') -> 'pending' ->> 'setup_message',
    E'Add the AI service secret in Vault with client id `ai-service`.\n\tThen ask again.', 'the publisher sees it on the pending version');
select is((select x -> 'pending' ->> 'setup_message' from jsonb_array_elements(public.marketplace_mine()) x where x ->> 'slug' = 'kg'),
    E'Add the AI service secret in Vault with client id `ai-service`.\n\tThen ask again.', 'mine carries it, so a new version can start from it');
select pg_temp.as_user('c1');
select is((select x -> 'pending' ->> 'setup_message' from jsonb_array_elements(public.marketplace_pending()) x where x ->> 'slug' = 'kg'),
    E'Add the AI service secret in Vault with client id `ai-service`.\n\tThen ask again.', 'the review queue shows it to reviewers');
select is((select x -> 'pending' -> 'setup_message' from jsonb_array_elements(public.marketplace_pending()) x where x ->> 'slug' = 'no-setup'),
    null, 'a version without one has no key');
select is(public.marketplace_review(pg_temp.pending_id('kg'), true)::text, 'live', 'approved');

-- ---------------------------------------------------------------------------------------------------------------------
-- Installers: browse and install paths.
-- ---------------------------------------------------------------------------------------------------------------------
select pg_temp.as_anon();
select is(public.marketplace_get('kg') -> 'live' ->> 'setup_message',
    E'Add the AI service secret in Vault with client id `ai-service`.\n\tThen ask again.', 'anyone browsing sees it on the live version');
select ok(not (public.marketplace_search('kg') -> 0 ? 'setup_message'), 'search rows stay short: detail only');
select pg_temp.as_user('a2');
select is(public.marketplace_record_install('kg') -> 'version' ->> 'setup_message',
    E'Add the AI service secret in Vault with client id `ai-service`.\n\tThen ask again.', 'the legacy install returns it');

-- A new version can change it; the live one keeps its own until approved.
select pg_temp.as_user('a1');
select public.marketplace_submit('skill', 'kg', 'Knowledge graph', 'Sum', '', 'Pub', pg_temp.md('Use the KG v2.'),
    p_setup_message => 'Now also connect Google Drive.');
select pg_temp.as_user('a2');
select is(public.marketplace_get('kg') -> 'live' ->> 'setup_message',
    E'Add the AI service secret in Vault with client id `ai-service`.\n\tThen ask again.', 'v2 in review: installers still get v1''s');
select pg_temp.as_user('c1');
select is(public.marketplace_review(pg_temp.pending_id('kg'), true)::text, 'live', 'v2 approved');
select pg_temp.as_user('a2');
select is(public.marketplace_get('kg') -> 'live' ->> 'setup_message', 'Now also connect Google Drive.', 'v2''s message is live');
select is(public.marketplace_record_install('kg') -> 'version' ->> 'version', '2', 'reinstall records v2');
select pg_temp.as_user('a1');
select public.marketplace_submit('skill', 'kg', 'Knowledge graph', 'Sum', '', 'Pub', pg_temp.md('Use the KG v3.'));
select pg_temp.as_user('c1');
select public.marketplace_review(pg_temp.pending_id('kg'), true);
select pg_temp.as_anon();
select ok(not (public.marketplace_get('kg') -> 'live' ? 'setup_message'), 'a version without one drops it: per version, not per listing');

-- Bundles: the message comes beside the manifest, never in it.
select is(pg_temp.sb('a1', pg_temp.skill('kg-bundle'), E'Add the `ai-service` secret.\r\n') ->> 'status', 'pending_review',
    'a bundle goes to review with its message');
select is(pg_temp.latest('kg-bundle'), 'Add the `ai-service` secret.', 'a bundle stores the normalised message');
select ok(not ((select v.manifest from public.marketplace_versions v join public.marketplace_listings l on l.id = v.listing_id
                where l.slug = 'kg-bundle' order by v.version desc limit 1) ? 'setup_message'), 'and the stored manifest is unchanged');
select is(pg_temp.sb('a1', pg_temp.skill('kg-long'), repeat('a', 1001)) ->> 'error', 'invalid_setup_message', 'a bundle message over the limit is refused');
select is(pg_temp.sb('a1', pg_temp.mcp('mcp-setup'), 'Sign in.') ->> 'error', 'invalid_setup_message', 'a connector bundle may not carry one');
select is((select count(*)::int from public.marketplace_listings where slug in ('kg-long', 'mcp-setup')), 0, 'refusals leave nothing behind');
select pg_temp.as_user('c1');
select public.marketplace_review(pg_temp.pending_id('kg-bundle'), true);
select pg_temp.sb('a1', pg_temp.skill('plain-bundle'), null, 'c');
select public.marketplace_review(pg_temp.pending_id('plain-bundle'), true);
select pg_temp.as_user('a2');
select is(public.marketplace_install_v2('kg-bundle', null) ->> 'setup_message', 'Add the `ai-service` secret.', 'install_v2 returns it');
select ok(not (public.marketplace_install_v2('plain-bundle', null) ? 'setup_message'), 'and has no key when there is none');

-- Auto-install: the list Max syncs and the bundle fetch behind it.
-- c1 is a platform admin, so it may read any plugin id's auto-installs.
select pg_temp.as_user('c1');
select is(public.marketplace_set_auto_install('kg-bundle', array['test.setup.agent']) ->> 'ok', 'true', 'auto-installed for an agent');
select public.marketplace_set_auto_install('plain-bundle', array['test.setup.agent']);
select is((select x ->> 'setup_message' from jsonb_array_elements(public.marketplace_auto_install_skills('test.setup.agent') -> 'skills') x
           where x ->> 'slug' = 'kg-bundle'), 'Add the `ai-service` secret.', 'the auto-install list carries it');
select ok(not (select x ? 'setup_message' from jsonb_array_elements(public.marketplace_auto_install_skills('test.setup.agent') -> 'skills') x
           where x ->> 'slug' = 'plain-bundle'), 'and leaves it out when there is none');
select is(public.marketplace_auto_install_fetch('kg-bundle', 'test.setup.agent') ->> 'setup_message', 'Add the `ai-service` secret.',
    'so does the auto-install fetch');

-- The column's own check holds whatever writes it.
select throws_ok($$ update public.marketplace_versions set setup_message = repeat('a', 1001)
    where id = (select live_version_id from public.marketplace_listings where slug = 'kg-bundle') $$, '23514', null, 'the column caps it');
select throws_ok($$ update public.marketplace_versions set setup_message = ''
    where id = (select live_version_id from public.marketplace_listings where slug = 'kg-bundle') $$, '23514', null, 'and stores blank as NULL only');

select * from finish();
rollback;
