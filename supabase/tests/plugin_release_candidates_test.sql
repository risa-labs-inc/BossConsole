-- Release candidates (20261222130000): a jar CI uploaded while its tests run.
-- What must hold: a candidate is on no catalogue surface until it is promoted,
-- promote creates the version from the same bytes in one step, repeats change
-- nothing, final states stay final, and no client role can touch any of it.
--
-- Run against a disposable migrated database with: supabase test db
-- All synthetic fixtures are rolled back.

begin;
select plan(49);

insert into public.plugins (id, plugin_id, display_name, author_name, published, visibility, description, required_permissions)
values ('e9220000-0000-0000-0000-000000000001', 'test.candidates', 'Old name', 'tester', true, 'public', 'Old text', array['old.permission']),
       ('e9220000-0000-0000-0000-000000000002', 'test.candidates.other', 'Other', 'tester', true, 'public', '', '{}');
insert into public.plugin_versions (plugin_id, version, jar_path, sha256, jar_size, published_at)
values ('e9220000-0000-0000-0000-000000000001', '1.0.0', 'test/candidates-1.0.0.jar', repeat('a', 64), 1024, now() - interval '2 days');
update public.plugins set kind = 'max-app' where plugin_id = 'test.candidates.other';

create temporary table got (step text primary key, r jsonb);
create function pg_temp.make(p_version text, p_sha text, p_commit text) returns jsonb language sql as $$
    select public.plugin_candidate_create('e9220000-0000-0000-0000-000000000001', p_version, repeat(p_sha, 64), 2048,
                                          'owner/repo', repeat(p_commit, 40), '2026-12-22 12:00:00+00') $$;
create function pg_temp.id(p_step text) returns uuid language sql as $$
    select (r #>> '{candidate,id}')::uuid from got where step = p_step $$;

-- ---------------------------------------------------------------------------
-- Create
-- ---------------------------------------------------------------------------
insert into got values ('a', pg_temp.make('1.1.0', 'b', 'c'));
select is((select r ->> 'created' from got where step = 'a'), 'true', 'create: a new build gets a candidate');
select is((select r #>> '{candidate,state}' from got where step = 'a'), 'uploading', 'create: it starts as uploading');
select is((select r #>> '{candidate,jar_path}' from got where step = 'a'),
          'candidates/test.candidates/1.1.0/' || pg_temp.id('a') || '.jar', 'create: the object path is its own');
insert into got values ('a2', pg_temp.make('1.1.0', 'b', 'c'));
select is(pg_temp.id('a2'), pg_temp.id('a'), 'create: the same build again returns the same candidate');
select is((select r ->> 'created' from got where step = 'a2'), 'false', 'create: and says it did not create one');
insert into got values ('b', pg_temp.make('1.1.0', 'd', 'e'));
select isnt(pg_temp.id('b'), pg_temp.id('a'), 'create: another build of the same version is another candidate');
select is(pg_temp.make('1.0.0', 'b', 'c') ->> 'error', 'version_exists', 'create: a published version is refused');
select is(public.plugin_candidate_create('e9220000-0000-0000-0000-000000000002', '1.0.0', repeat('a', 64), 1, 'o/r', repeat('c', 40)) ->> 'error',
          'plugin_not_found', 'create: a Max app has no candidates');
select is(public.plugin_candidate_create(gen_random_uuid(), '1.0.0', repeat('a', 64), 1, 'o/r', repeat('c', 40)) ->> 'error',
          'plugin_not_found', 'create: an unknown plugin is refused');
select throws_ok($$select pg_temp.make('1.1.0-rc1', 'b', 'c')$$, '23514', null, 'create: the version must be x.y.z');

-- ---------------------------------------------------------------------------
-- Ready
-- ---------------------------------------------------------------------------
select is(public.plugin_candidate_promote(pg_temp.id('a'), repeat('b', 64), 'sig') ->> 'error',
          'candidate_not_ready', 'promote: refused before the bytes are verified');
select is(public.plugin_candidate_ready(pg_temp.id('a'), repeat('0', 64), 2048, '{}') ->> 'error',
          'sha256_mismatch', 'ready: other bytes are refused');
insert into got values ('a-ready', public.plugin_candidate_ready(pg_temp.id('a'), repeat('b', 64), 4096, jsonb_build_object(
    'displayName', 'New name', 'type', 'service', 'apiVersion', '2.0', 'minBossVersion', '9.1.0', 'minApiVersion', '1.0.40',
    'dependencies', '[{"pluginId":"x.y","versionRange":"1"}]'::jsonb, 'requiredPermissions', '["new.permission"]'::jsonb)));
select is((select r #>> '{candidate,state}' from got where step = 'a-ready'), 'ready', 'ready: verified');
select is((select r ->> 'changed' from got where step = 'a-ready'), 'true', 'ready: this call made it so');
select is((select r #>> '{candidate,jar_size}' from got where step = 'a-ready'), '4096', 'ready: records the size the store saw');
select is((select expires_at - ready_at from public.plugin_release_candidates where id = pg_temp.id('a')),
          interval '24 hours', 'ready: valid for a day');
select is(public.plugin_candidate_ready(pg_temp.id('a'), repeat('b', 64), 4096, '{}') ->> 'changed', 'false', 'ready: a repeat changes nothing');

-- A ready candidate is on no surface.
select is((select latest_version from public.plugins_with_latest_version where plugin_id = 'test.candidates'), '1.0.0',
          'view: latest is still the released version');
select is((select latest_version from public.get_plugin_with_stats('test.candidates')), '1.0.0', 'detail: latest is still the released version');
select is((select count(*) from public.get_plugin_versions('test.candidates')), 1::bigint, 'version list: the candidate is absent');
select is((select elem ->> 'version' from public.search_plugins('test.candidates') s, jsonb_array_elements(s.plugins) elem
            where elem ->> 'pluginId' = 'test.candidates'), '1.0.0', 'search: the candidate is absent');
select is((select display_name from public.plugins where plugin_id = 'test.candidates'), 'Old name', 'plugin row: untouched before promote');

-- ---------------------------------------------------------------------------
-- Promote
-- ---------------------------------------------------------------------------
select is(public.plugin_candidate_promote(pg_temp.id('a'), repeat('0', 64), 'sig') ->> 'error', 'sha256_mismatch',
          'promote: the caller must name the bytes');
insert into got values ('a-promoted', public.plugin_candidate_promote(pg_temp.id('a'), repeat('b', 64), 'sig', 'Notes'));
select is((select r #>> '{candidate,state}' from got where step = 'a-promoted'), 'promoted', 'promote: done');
select is((select latest_version from public.get_plugin_with_stats('test.candidates')), '1.1.0', 'promote: it is the latest version now');
select results_eq(
    $$select id::text, sha256, jar_size, jar_path, signature, changelog, min_boss_version, min_ipc_version, min_api_version,
             channel, review_status, jsonb_array_length(dependencies)
        from public.plugin_versions where version = '1.1.0' and plugin_id = 'e9220000-0000-0000-0000-000000000001'$$,
    $$select r #>> '{candidate,version_id}', repeat('b', 64), 4096::bigint, r #>> '{candidate,jar_path}', 'sig', 'Notes', '9.1.0',
             '1.0.0', '1.0.40', 'stable', 'approved', 1 from got where step = 'a-promoted'$$,
    'promote: the version row is finalized, signed, approved and points at the same object');
select results_eq(
    $$select display_name, description, type, api_version, required_permissions from public.plugins where plugin_id = 'test.candidates'$$,
    $$values ('New name', 'Old text', 'service', '2.0', array['new.permission'])$$,
    'promote: the plugin row takes the manifest, and keeps what the manifest leaves out');
select is(public.plugin_candidate_promote(pg_temp.id('a'), repeat('b', 64), 'other', 'Other') ->> 'changed', 'false',
          'promote: a repeat changes nothing');
select is((select signature from public.plugin_versions where version = '1.1.0' and plugin_id = 'e9220000-0000-0000-0000-000000000001'),
          'sig', 'promote: and leaves the version row alone');
select is(public.plugin_candidate_withdraw(pg_temp.id('a'), 'manual') ->> 'error', 'already_promoted', 'withdraw: a release cannot be withdrawn');

-- The other build of the same version lost.
select public.plugin_candidate_ready(pg_temp.id('b'), repeat('d', 64), 1, '{}');
select is(public.plugin_candidate_promote(pg_temp.id('b'), repeat('d', 64), 'sig') ->> 'error', 'version_exists',
          'promote: one version, one set of bytes');
select is((select state from public.plugin_release_candidates where id = pg_temp.id('b')), 'ready', 'promote: a refusal moves nothing');

-- ---------------------------------------------------------------------------
-- Withdraw
-- ---------------------------------------------------------------------------
insert into got values ('b-withdrawn', public.plugin_candidate_withdraw(pg_temp.id('b'), 'tests_failed'));
select is((select r ->> 'was_ready' from got where step = 'b-withdrawn'), 'true', 'withdraw: says it had been announced');
select is(public.plugin_candidate_withdraw(pg_temp.id('b'), 'manual') ->> 'changed', 'false', 'withdraw: a repeat changes nothing');
select is((select withdraw_reason from public.plugin_release_candidates where id = pg_temp.id('b')), 'tests_failed', 'withdraw: the first reason stays');
select is(public.plugin_candidate_ready(pg_temp.id('b'), repeat('d', 64), 1, '{}') ->> 'error', 'candidate_withdrawn', 'ready: withdrawn is final');
select is(public.plugin_candidate_promote(pg_temp.id('b'), repeat('d', 64), 'sig') ->> 'error', 'candidate_withdrawn', 'promote: withdrawn is final');
insert into got values ('c', pg_temp.make('1.2.0', 'f', 'f'));
select is(public.plugin_candidate_withdraw(pg_temp.id('c'), 'cancelled') ->> 'was_ready', 'false', 'withdraw: one never announced says so');
insert into got values ('c2', pg_temp.make('1.2.0', 'f', 'f'));
select isnt(pg_temp.id('c2'), pg_temp.id('c'), 'create: a withdrawn build can be tried again');
select throws_ok(format('select public.plugin_candidate_withdraw(%L, %L)', pg_temp.id('c2'), 'because'), '23514', null, 'withdraw: only known reasons');
select is(public.plugin_candidate_withdraw(gen_random_uuid(), 'manual') ->> 'error', 'candidate_not_found', 'withdraw: unknown id');

-- ---------------------------------------------------------------------------
-- Expiry
-- ---------------------------------------------------------------------------
select public.plugin_candidate_ready(pg_temp.id('c2'), repeat('f', 64), 1, '{}');
update public.plugin_release_candidates set expires_at = now() where id = pg_temp.id('c2');
select is(public.plugin_candidate_promote(pg_temp.id('c2'), repeat('f', 64), 'sig') ->> 'error', 'candidate_expired', 'promote: an expired candidate is refused');
insert into got values ('d', pg_temp.make('1.3.0', '9', '9'));
select is((select r ->> 'removed' from got where step = 'd'),
          (select jsonb_build_array(jar_path)::text from public.plugin_release_candidates where id = pg_temp.id('c2')),
          'create: closes the expired one and names its object for deletion');
select is((select withdraw_reason from public.plugin_release_candidates where id = pg_temp.id('c2')), 'expired', 'create: with its own reason');

-- ---------------------------------------------------------------------------
-- Access: the service role calls the functions; clients can do nothing.
-- ---------------------------------------------------------------------------
select ok((select relrowsecurity from pg_class where oid = 'public.plugin_release_candidates'::regclass), 'RLS is on');
select ok(not exists (select 1 from unnest(array['anon', 'authenticated']) r, unnest(array['SELECT', 'INSERT', 'UPDATE', 'DELETE']) p
                       where has_table_privilege(r, 'public.plugin_release_candidates', p)), 'clients hold no table privilege');
select ok(not exists (select 1 from pg_proc f, unnest(array['anon', 'authenticated']) r
                       where f.pronamespace = 'public'::regnamespace and f.proname like 'plugin\_candidate\_%'
                         and has_function_privilege(r, f.oid, 'EXECUTE')), 'clients cannot call the functions');
select is((select count(*) from pg_proc f where f.pronamespace = 'public'::regnamespace and f.proname like 'plugin\_candidate\_%'
              and f.prosecdef and has_function_privilege('service_role', f.oid, 'EXECUTE')), 4::bigint, 'the service role can call all four');
set local role service_role;
select lives_ok($$select * from public.plugin_release_candidates limit 1$$, 'the service role can read candidates');
reset role;

select * from finish();
rollback;
