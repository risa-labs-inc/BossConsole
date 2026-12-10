-- pgTAP tests for 20261210120000_fluck_web_public_endpoint: the portal's public /j/ redirect lookup.
-- Run with: supabase test db
BEGIN;
SELECT plan(10);
INSERT INTO auth.users (id, email) VALUES
 ('f1c00000-0000-0000-0000-000000000021', 'fluck-pub-one@example.test'),
 ('f1c00000-0000-0000-0000-000000000022', 'fluck-pub-two@example.test');

INSERT INTO public.fluck_web_instances (user_id, instance_id, label, agent_name, endpoint_url) VALUES
 ('f1c00000-0000-0000-0000-000000000021', 'pub-online', 'Mac', 'Max', 'https://online.trycloudflare.com'),
 ('f1c00000-0000-0000-0000-000000000021', 'pub-stale', 'Mac', 'Max', 'https://stale.trycloudflare.com'),
 ('f1c00000-0000-0000-0000-000000000021', 'pub-shared', 'Mac', 'Max', 'https://older.trycloudflare.com'),
 ('f1c00000-0000-0000-0000-000000000022', 'pub-shared', 'Mac', 'Max', 'https://newer.trycloudflare.com');

-- The heartbeat trigger stamps last_seen_at; bypass it to set exact ages.
ALTER TABLE public.fluck_web_instances DISABLE TRIGGER fluck_web_instances_touch_on_write;
UPDATE public.fluck_web_instances SET last_seen_at = now() - interval '5 minutes' WHERE instance_id = 'pub-stale';
UPDATE public.fluck_web_instances SET last_seen_at = now() - interval '40 seconds'
 WHERE instance_id = 'pub-shared' AND user_id = 'f1c00000-0000-0000-0000-000000000021';
UPDATE public.fluck_web_instances SET last_seen_at = now() - interval '5 seconds'
 WHERE instance_id = 'pub-shared' AND user_id = 'f1c00000-0000-0000-0000-000000000022';
ALTER TABLE public.fluck_web_instances ENABLE TRIGGER fluck_web_instances_touch_on_write;

SELECT ok(has_function_privilege('anon', 'public.fluck_web_public_endpoint(text)', 'EXECUTE'), 'anon can execute');
SELECT ok(has_function_privilege('authenticated', 'public.fluck_web_public_endpoint(text)', 'EXECUTE'), 'authenticated can execute');
SELECT ok(
    (SELECT prosecdef AND 'search_path=""' = ANY(proconfig) FROM pg_proc WHERE oid = 'public.fluck_web_public_endpoint(text)'::regprocedure),
    'security definer with an empty search_path');

SET LOCAL ROLE anon;
SELECT is(public.fluck_web_public_endpoint('pub-online'), 'https://online.trycloudflare.com', 'online instance returns its origin');
SELECT is(public.fluck_web_public_endpoint('pub-stale'), NULL, 'stale instance returns NULL');
SELECT is(public.fluck_web_public_endpoint('pub-unknown'), NULL, 'unknown instance returns NULL');
SELECT is(public.fluck_web_public_endpoint('bad id/../x'), NULL, 'invalid id returns NULL');
SELECT is(public.fluck_web_public_endpoint(repeat('x', 129)), NULL, 'over-long id returns NULL');
SELECT is(public.fluck_web_public_endpoint(NULL), NULL, 'NULL id returns NULL');
SELECT is(public.fluck_web_public_endpoint('pub-shared'), 'https://newer.trycloudflare.com', 'same id on two accounts returns the most recently seen online one');

SELECT * FROM finish();
ROLLBACK;
