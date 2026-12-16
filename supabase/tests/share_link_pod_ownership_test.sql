-- A client-owned heartbeat is not proof of a hosted pod's owner. No production data; rolled back.
begin;
select plan(13);
insert into auth.users(id,email,email_confirmed_at) values
 ('e5300000-0000-4000-8000-000000000001','owner@ownership.test',now()),
 ('e5300000-0000-4000-8000-000000000002','attacker@ownership.test',now());
insert into public.platform_inventory_sources(deployment,last_snapshot_id,last_attempt_at,runtime_available,optimist_configured,max_configured)
 values ('share-ownership-test',gen_random_uuid(),now(),true,true,true);
insert into public.platform_pod_inventory(deployment,instance_id,state,capacity,tier,runtime_state,health,started_at)
 values ('share-ownership-test','trusted-owner','active',1,'standard','stopped','none',0);
insert into public.platform_pod_owners(deployment,instance_id,user_id,state)
 values ('share-ownership-test','trusted-owner','e5300000-0000-4000-8000-000000000001','assigned');
insert into public.fluck_web_instances(user_id,instance_id,label,agent_name,endpoint_url)
 values ('e5300000-0000-4000-8000-000000000001','trusted-owner-max','Owner','Max','https://owner.ownership.test');
-- Reproduce a real authenticated client's allowed self-row insertion with a victim instance id.
set local role authenticated;
set local request.jwt.claim.sub='e5300000-0000-4000-8000-000000000002';
insert into public.fluck_web_instances(user_id,instance_id,label,agent_name,endpoint_url)
 values ('e5300000-0000-4000-8000-000000000002','trusted-owner-max','Forged','Max','https://attacker.ownership.test');
select is(public.share_link_register(repeat('a',64),'group','trusted-owner-max','Forged'),
 '{"ok":false,"error":"instance_unknown"}'::jsonb,'a self-owned forged heartbeat cannot claim another pod');
select is(public.share_link_register(repeat('b',64),'group','unowned-max','Forged'),
 '{"ok":false,"error":"instance_unknown"}'::jsonb,'an unowned pod is refused');
set local request.jwt.claim.sub='e5300000-0000-4000-8000-000000000001';
select is(public.share_link_register(repeat('c',64),'group','trusted-owner-max','Real'),
 '{"ok":true}'::jsonb,'the assigned owner can register while the pod sleeps');
select is(public.share_link_preview(repeat('c',64))->>'state','open','assigned owner preview is open');
reset role;
-- A claim created by old code must also fail at preview after the new migration.
insert into public.share_links(token_hash,kind,owner_id,instance_id,title)
 values (repeat('d',64),'group','e5300000-0000-4000-8000-000000000002','trusted-owner-max','Old forged row');
set local role anon;
select is(public.share_link_preview(repeat('d',64)),'{"state":"invalid"}'::jsonb,'old forged rows do not route');
reset role;
update public.platform_pod_owners set state='disabled' where deployment='share-ownership-test';
set local role authenticated;
set local request.jwt.claim.sub='e5300000-0000-4000-8000-000000000001';
select is(public.share_link_register(repeat('c',64),'group','trusted-owner-max','Refresh'),
 '{"ok":false,"error":"instance_unknown"}'::jsonb,'a disabled owner cannot refresh');
select is(public.share_link_preview(repeat('c',64)),'{"state":"invalid"}'::jsonb,'a disabled owner is no longer routed');
reset role;
update public.platform_pod_owners set state='assigned' where deployment='share-ownership-test';
update public.platform_pod_inventory set state='deleting' where deployment='share-ownership-test';
select is(public.share_link_preview(repeat('c',64)),'{"state":"invalid"}'::jsonb,'a deleting pod is not routed');
update public.platform_pod_inventory set state='active' where deployment='share-ownership-test';
update public.platform_inventory_sources set runtime_available=false where deployment='share-ownership-test';
select is(public.share_link_preview(repeat('c',64))->>'state','open','an inventory outage retains the last trusted assignment');
set local role authenticated;
select ok(not has_table_privilege('authenticated','public.platform_pod_owners','INSERT'), 'clients cannot forge provisioner ownership');
select throws_ok($q$insert into public.platform_pod_owners(deployment,instance_id,user_id,state)
 values ('share-ownership-test','trusted-owner','e5300000-0000-4000-8000-000000000002','assigned')$q$,
 '42501',null,'a client insert cannot forge provisioner ownership');
reset role;
update public.platform_pod_owners set user_id='e5300000-0000-4000-8000-000000000002'
 where deployment='share-ownership-test';
set local role authenticated;
set local request.jwt.claim.sub='e5300000-0000-4000-8000-000000000001';
select is(public.share_link_register(repeat('c',64),'group','trusted-owner-max','Stale owner'),
 '{"ok":false,"error":"instance_unknown"}'::jsonb,'a reassigned pod rejects the previous owner');
select is(public.share_link_preview(repeat('c',64)),'{"state":"invalid"}'::jsonb,
 'a historical link stops routing after reassignment');
select * from finish();
rollback;
