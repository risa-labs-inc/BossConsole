-- Run with supabase test db. The actual write predicate is exercised after a stale preflight.
BEGIN;
SELECT plan(17);
INSERT INTO auth.users (id, email) VALUES
 ('f1c31300-0000-0000-0000-000000000001', 'registry-one@example.test'),
 ('f1c31300-0000-0000-0000-000000000002', 'registry-two@example.test');
SELECT ok(NOT has_function_privilege('anon', 'public.fluck_web_upsert_instance_if_owned(text,text,text,text,text,jsonb,text)', 'EXECUTE'), 'anon cannot conditionally heartbeat');
SELECT ok(NOT has_function_privilege('anon', 'public.fluck_web_delete_instance_if_owned(text,jsonb)', 'EXECUTE'), 'anon cannot conditionally delete');
SELECT ok((SELECT bool_and(NOT prosecdef AND 'search_path=""' = ANY(proconfig)) FROM pg_proc WHERE oid IN (
 'public.fluck_web_upsert_instance_if_owned(text,text,text,text,text,jsonb,text)'::regprocedure,
 'public.fluck_web_delete_instance_if_owned(text,jsonb)'::regprocedure)), 'conditional mutations retain invoker RLS and empty search path');
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'f1c31300-0000-0000-0000-000000000001', true);
SELECT is(public.fluck_web_upsert_instance_if_owned('pod', 'pod', 'Max', 'https://old.example', '1',
 '[{"agent_name":"Max","endpoint_url":"https://old.example"}]')->>'applied', 'true', 'vacant row admits the first identity');
-- The directory was read as ours, then a legacy engine replaced it before the conditional mutation.
SELECT public.fluck_web_upsert_instance('pod', 'pod', 'Optimist', 'https://other.example', '1');
SELECT is(public.fluck_web_upsert_instance_if_owned('pod', 'pod', 'Max', 'https://new.example', '1',
 '[{"agent_name":"Max","endpoint_url":"https://old.example"},{"agent_name":"Max","endpoint_url":"https://new.example"}]')->>'applied', 'false', 'stale preflight cannot overwrite a newer foreign row');
SELECT is(public.fluck_web_delete_instance_if_owned('pod', '[{"agent_name":"Max","endpoint_url":"https://old.example"}]')->>'applied', 'false', 'stale cleanup preflight cannot delete a newer foreign row');
SELECT is((SELECT agent_name FROM public.fluck_web_instances WHERE instance_id = 'pod'), 'Optimist', 'foreign row is intact');
SELECT public.fluck_web_upsert_instance('pod', 'pod', 'Max', 'https://OLD.example:443', '1');
SELECT is(public.fluck_web_upsert_instance_if_owned('pod', 'pod', 'Max', 'https://new.example', '1',
 '[{"agent_name":"Max","endpoint_url":"https://old.example/"},{"agent_name":"Max","endpoint_url":"https://new.example"}]')->>'applied', 'true', 'accepted identity permits rotation with normalized origin');
SELECT is((SELECT endpoint_url FROM public.fluck_web_instances WHERE instance_id = 'pod'), 'https://new.example', 'rotation writes the new address');
SELECT is(public.fluck_web_delete_instance_if_owned('pod', '[{"agent_name":"Max","endpoint_url":"https://old.example"},{"agent_name":"Max","endpoint_url":"https://new.example"}]')->>'applied', 'true', 'either accepted or uncertain attempted identity can be cleaned up');
SELECT is(public.fluck_web_delete_instance_if_owned('pod', '[{"agent_name":"Max","endpoint_url":"https://new.example"}]')->>'applied', 'false', 'vacant cleanup is an explicit no-op');
SELECT public.fluck_web_upsert_instance('pod', 'pod', 'Max', 'https://same.example', '1');
SELECT set_config('request.jwt.claim.sub', 'f1c31300-0000-0000-0000-000000000002', true);
SELECT is(public.fluck_web_delete_instance_if_owned('pod', '[{"agent_name":"Max","endpoint_url":"https://same.example"}]')->>'applied', 'false', 'another account cannot delete even with the same identity');
SELECT is(public.fluck_web_upsert_instance_if_owned('pod', 'pod', 'Max', 'https://same.example', '1',
 '[{"agent_name":"Max","endpoint_url":"https://same.example"}]')->>'applied', 'true', 'another account writes only its own row');
SELECT set_config('request.jwt.claim.sub', 'f1c31300-0000-0000-0000-000000000001', true);
SELECT is((SELECT count(*)::int FROM public.fluck_web_instances WHERE instance_id = 'pod'), 1, 'RLS still exposes exactly the original account row');
SELECT throws_ok($q$ SELECT public.fluck_web_delete_instance_if_owned('pod', '[]') $q$, '22023', 'Invalid registry identities', 'empty expected identity set is refused');
SELECT set_config('request.jwt.claim.sub', '', true);
SELECT throws_ok($q$ SELECT public.fluck_web_upsert_instance_if_owned('pod', 'pod', 'Max', 'https://same.example', '1', '[]') $q$, '42501', 'Not signed in', 'unauthenticated conditional write fails closed');
SELECT throws_ok($q$ SELECT public.fluck_web_delete_instance_if_owned('pod', '[]') $q$, '42501', 'Not signed in', 'unauthenticated conditional cleanup fails closed');
SELECT * FROM finish();
ROLLBACK;
