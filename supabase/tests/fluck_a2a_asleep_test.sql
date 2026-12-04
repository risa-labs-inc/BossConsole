-- pgTAP tests for asleep Optimist pods in Max-to-Max A2A (20261204120000).
-- Run with: supabase test db
BEGIN;
SELECT plan(33);
INSERT INTO auth.users (id, email) VALUES
 ('a51e0000-0000-0000-0000-00000000000a', 'sleep-alice@example.test'),
 ('a51e0000-0000-0000-0000-00000000000b', 'sleep-bob@example.test'),
 ('a51e0000-0000-0000-0000-00000000000d', 'sleep-bot@example.test'),
 ('a51e0000-0000-0000-0000-00000000000e', 'sleep-eve@example.test');
INSERT INTO public.agents_service_accounts (user_id, purpose) VALUES ('a51e0000-0000-0000-0000-00000000000d', 'provisioner');

-- ---- grants and shape ----
SELECT ok(NOT has_table_privilege('authenticated', 'public.fluck_web_asleep', 'SELECT')
      AND NOT has_table_privilege('authenticated', 'public.fluck_web_asleep', 'INSERT')
      AND NOT has_table_privilege('anon', 'public.fluck_web_asleep', 'SELECT'), 'nobody reads or writes fluck_web_asleep directly');
SELECT ok((SELECT relrowsecurity FROM pg_class WHERE oid = 'public.fluck_web_asleep'::regclass), 'fluck_web_asleep enables RLS');
SELECT ok(NOT has_function_privilege('anon', 'public.fluck_web_mark_asleep(text[],text[],boolean,text)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'public.fluck_web_instance_asleep(text,timestamptz)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'public.fluck_web_pod_of(text)', 'EXECUTE'), 'anon cannot mark; nobody calls the helpers directly');
SELECT ok((SELECT bool_and(prosecdef AND 'search_path=""' = ANY(proconfig)) FROM pg_proc WHERE oid IN (
        'public.fluck_web_mark_asleep(text[],text[],boolean,text)'::regprocedure, 'public.fluck_peer_list(text)'::regprocedure,
        'public.fluck_a2a_mint_ticket(text,uuid,text)'::regprocedure, 'public.fluck_web_instance_asleep(text,timestamptz)'::regprocedure)),
    'security definer with an empty search_path');
SELECT is(public.fluck_web_pod_of('3f1c2b9a-1111-4222-8333-444455556666-max'), '3f1c2b9a-1111-4222-8333-444455556666', 'a pod Max instance maps to its pod');
SELECT is(public.fluck_web_pod_of('3f1c2b9a-1111-4222-8333-444455556666'), '3f1c2b9a-1111-4222-8333-444455556666', 'the pod Optimist instance is the pod');
SELECT is(public.fluck_web_pod_of('a-mac'), NULL, 'a desktop id is no pod');

-- ---- alice: a Mac (desktop) and a pod with Optimist + Max; bob links with her ----
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000a', true);
SELECT public.fluck_web_upsert_instance('a-mac', 'Alice Mac', 'Max', 'https://a-mac.example.test', NULL);
SELECT public.fluck_web_upsert_instance('3f1c2b9a-1111-4222-8333-444455556666-max', 'Server', 'Max', 'https://evolvemax.example.test', NULL);
SELECT public.fluck_web_upsert_instance('3f1c2b9a-1111-4222-8333-444455556666', 'Server', 'Optimist', 'https://askoptimist.example.test', NULL);
SELECT public.fluck_peer_request('sleep-bob@example.test');
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000b', true);
SELECT public.fluck_web_upsert_instance('b-mac', 'Bob Mac', 'Max', 'https://b-mac.example.test', NULL);
SELECT public.fluck_peer_respond((SELECT id FROM public.fluck_peer_pending()), true);

-- All of alice's instances fall silent (the pod was scaled to 0, the Mac is off).
RESET ROLE;
-- (The sweep is off for the backdate itself: it must not remove rows before the pod is reported asleep.)
ALTER TABLE public.fluck_web_instances DISABLE TRIGGER fluck_web_instances_touch_on_write;
ALTER TABLE public.fluck_web_instances DISABLE TRIGGER trigger_cleanup_stale_fluck_web_instances_on_write;
UPDATE public.fluck_web_instances SET last_seen_at = now() - interval '20 minutes' WHERE user_id = 'a51e0000-0000-0000-0000-00000000000a';
ALTER TABLE public.fluck_web_instances ENABLE TRIGGER trigger_cleanup_stale_fluck_web_instances_on_write;
ALTER TABLE public.fluck_web_instances ENABLE TRIGGER fluck_web_instances_touch_on_write;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000b', true);
SELECT is((SELECT count(*)::int FROM public.fluck_peer_list() WHERE NOT same_user AND (online OR asleep)), 0, 'before any report: alice is offline, nothing asleep');
SELECT throws_ok($q$ SELECT public.fluck_a2a_mint_ticket('b-mac', 'a51e0000-0000-0000-0000-00000000000a', '3f1c2b9a-1111-4222-8333-444455556666-max') $q$,
    'P0001', 'peer_unavailable', 'no ticket to a silent pod that is not asleep');

-- ---- only the provisioner marks ----
SELECT throws_ok($q$ SELECT public.fluck_web_mark_asleep(ARRAY['3f1c2b9a-1111-4222-8333-444455556666']) $q$, '42501', 'Permission denied', 'a person cannot mark pods asleep');
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000d', true);
SELECT throws_ok($q$ SELECT public.fluck_web_mark_asleep(ARRAY['not-a-pod']) $q$, 'P0001', 'invalid_pods', 'a malformed pod id is refused');
SELECT throws_ok($q$ SELECT public.fluck_web_mark_asleep(ARRAY[NULL]::text[]) $q$, 'P0001', 'invalid_pods', 'a null pod id is refused');
SELECT is(public.fluck_web_mark_asleep(ARRAY['3f1c2b9a-1111-4222-8333-444455556666', '3f1c2b9a-1111-4222-8333-444455556666']), 1, 'the provisioner marks the pod asleep (duplicates once)');
SELECT is(public.fluck_web_mark_asleep(ARRAY['3f1c2b9a-1111-4222-8333-444455556666']), 0, 'marking again changes nothing');

-- ---- bob sees alice's pod agents as asleep, never online; the Mac stays offline ----
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000b', true);
SELECT is((SELECT array_agg(instance_id || ':' || online || ':' || asleep ORDER BY instance_id) FROM public.fluck_peer_list() WHERE NOT same_user),
    ARRAY['3f1c2b9a-1111-4222-8333-444455556666:false:true', '3f1c2b9a-1111-4222-8333-444455556666-max:false:true', 'a-mac:false:false'],
    'pod agents are asleep (not online); the desktop is plain offline');
SELECT ok((SELECT public.fluck_a2a_mint_ticket('b-mac', 'a51e0000-0000-0000-0000-00000000000a', '3f1c2b9a-1111-4222-8333-444455556666-max') ~ '^[A-Za-z0-9_-]{43}$'),
    'a ticket to an asleep pod agent is minted');
SELECT throws_ok($q$ SELECT public.fluck_a2a_mint_ticket('b-mac', 'a51e0000-0000-0000-0000-00000000000a', 'a-mac') $q$,
    'P0001', 'peer_unavailable', 'still no ticket to the offline desktop');
-- Asleep never bypasses the relation: a stranger still gets nothing, and does not see alice at all.
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000e', true);
SELECT public.fluck_web_upsert_instance('e-mac', 'Eve Mac', 'Max', 'https://e-mac.example.test', NULL);
SELECT throws_ok($q$ SELECT public.fluck_a2a_mint_ticket('e-mac', 'a51e0000-0000-0000-0000-00000000000a', '3f1c2b9a-1111-4222-8333-444455556666-max') $q$,
    'P0001', 'peer_unavailable', 'no ticket for a stranger to an asleep pod agent');
SELECT is((SELECT count(*)::int FROM public.fluck_peer_list() WHERE NOT same_user), 0, 'a stranger lists nobody');
-- The pod woke and Max heartbeats before the provisioner says so: online, not asleep.
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000a', true);
SELECT public.fluck_web_upsert_instance('3f1c2b9a-1111-4222-8333-444455556666-max', 'Server', 'Max', 'https://evolvemax.example.test', NULL);
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000b', true);
SELECT is((SELECT online::text || ':' || asleep::text FROM public.fluck_peer_list() WHERE instance_id = '3f1c2b9a-1111-4222-8333-444455556666-max'), 'true:false', 'a live agent on a still-reported pod is online, not asleep');
SELECT is((SELECT array_agg(instance_id ORDER BY instance_id) FROM (SELECT instance_id FROM public.fluck_peer_list() WHERE NOT same_user LIMIT 2) x),
    ARRAY['3f1c2b9a-1111-4222-8333-444455556666', '3f1c2b9a-1111-4222-8333-444455556666-max'], 'online and asleep rank before plain offline');
-- A report older than an hour no longer counts.
RESET ROLE;
UPDATE public.fluck_web_asleep SET reported_at = now() - interval '61 minutes' WHERE pod_id = '3f1c2b9a-1111-4222-8333-444455556666';
SET LOCAL ROLE authenticated;
SELECT is((SELECT asleep FROM public.fluck_peer_list() WHERE instance_id = '3f1c2b9a-1111-4222-8333-444455556666'), false, 'a stale report (provisioner silent for an hour) is not asleep');
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000d', true);
SELECT public.fluck_web_mark_asleep(ARRAY['3f1c2b9a-1111-4222-8333-444455556666']);
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000b', true);
SELECT is((SELECT asleep FROM public.fluck_peer_list() WHERE instance_id = '3f1c2b9a-1111-4222-8333-444455556666'), true, 'the next report refreshes it');

-- ---- the sweep keeps asleep pods' rows and removes the rest ----
RESET ROLE;
DO $$ BEGIN
    -- The sweep runs on ~10% of writes: write until it has run (the Mac's row goes).
    FOR k IN 1..400 LOOP
        EXIT WHEN NOT EXISTS (SELECT 1 FROM public.fluck_web_instances WHERE instance_id = 'a-mac');
        UPDATE public.fluck_web_instances SET label = 'Bob Mac' WHERE instance_id = 'b-mac';
    END LOOP;
END $$;
SELECT is((SELECT count(*)::int FROM public.fluck_web_instances WHERE instance_id = 'a-mac'), 0, 'the sweep removed the silent desktop');
SELECT is((SELECT count(*)::int FROM public.fluck_web_instances WHERE user_id = 'a51e0000-0000-0000-0000-00000000000a'), 2, 'and kept both agents of the asleep pod');

-- ---- silent for more than 30 days: no longer reachable ----
ALTER TABLE public.fluck_web_instances DISABLE TRIGGER fluck_web_instances_touch_on_write;
UPDATE public.fluck_web_instances SET last_seen_at = now() - interval '31 days' WHERE instance_id = '3f1c2b9a-1111-4222-8333-444455556666';
ALTER TABLE public.fluck_web_instances ENABLE TRIGGER fluck_web_instances_touch_on_write;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000b', true);
-- (The sweep may already have removed the row: either way it is not reachable.)
SELECT is(coalesce((SELECT asleep FROM public.fluck_peer_list() WHERE instance_id = '3f1c2b9a-1111-4222-8333-444455556666'), false), false, 'asleep but silent for 31 days is not reachable');

-- ---- waking and resync ----
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000d', true);
SELECT is(public.fluck_web_mark_asleep('{}', ARRAY['3f1c2b9a-1111-4222-8333-444455556666']), 1, 'the provisioner reports the pod waking');
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000b', true);
SELECT is((SELECT asleep FROM public.fluck_peer_list() WHERE instance_id = '3f1c2b9a-1111-4222-8333-444455556666-max'), false, 'a waking pod is no longer listed asleep');
SELECT set_config('request.jwt.claim.sub', 'a51e0000-0000-0000-0000-00000000000d', true);
SELECT public.fluck_web_mark_asleep(ARRAY['3f1c2b9a-1111-4222-8333-444455556666', '7a7a7a7a-1111-4222-8333-444455556666']);
SELECT is(public.fluck_web_mark_asleep(ARRAY['7a7a7a7a-1111-4222-8333-444455556666'], '{}', true), 1, 'a resync removes pods no longer asleep');
SELECT is(public.fluck_web_mark_asleep(ARRAY['9c9c9c9c-1111-4222-8333-444455556666'], ARRAY['9c9c9c9c-1111-4222-8333-444455556666']), 0, 'named both asleep and awake: awake wins');
-- Another deployment on the same boss-main: its resync never touches this one's rows.
SELECT public.fluck_web_mark_asleep(ARRAY['8b8b8b8b-1111-4222-8333-444455556666'], '{}', false, 'staging');
SELECT is(public.fluck_web_mark_asleep('{}', '{}', true, 'staging'), 1, 'a staging resync removes only staging rows');
SELECT throws_ok($q$ SELECT public.fluck_web_mark_asleep('{}', '{}', true, 'Bad Name') $q$, 'P0001', 'invalid_deployment', 'a malformed deployment is refused');
RESET ROLE;
SELECT is((SELECT array_agg(pod_id) FROM public.fluck_web_asleep WHERE pod_id IN ('3f1c2b9a-1111-4222-8333-444455556666', '7a7a7a7a-1111-4222-8333-444455556666', '8b8b8b8b-1111-4222-8333-444455556666')),
    ARRAY['7a7a7a7a-1111-4222-8333-444455556666'], 'only the resynced set remains');

SELECT * FROM finish();
ROLLBACK;
