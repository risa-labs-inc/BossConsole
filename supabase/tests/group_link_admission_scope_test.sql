-- Scope/commit contract for Max PR323. No deployment. Run with supabase test db.
begin;
select plan(35);
insert into auth.users(id,email,email_confirmed_at) values
 ('e6170000-0000-4000-8000-000000000001','scope-owner@test.invalid',now()),
 ('e6170000-0000-4000-8000-000000000002','scope-new@test.invalid',now()),
 ('e6170000-0000-4000-8000-000000000003','scope-direct@test.invalid',now()),
 ('e6170000-0000-4000-8000-000000000004','scope-other@test.invalid',now());
select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-000000000001',true);
insert into public.fluck_peer_links(requester_id,recipient_id,status) values
 ('e6170000-0000-4000-8000-000000000001','e6170000-0000-4000-8000-000000000003','accepted');
insert into public.share_links(token_hash,kind,owner_id,instance_id,max_uses) values
 (repeat('a',64),'group','e6170000-0000-4000-8000-000000000001','scope-max',2),
 (repeat('b',64),'share','e6170000-0000-4000-8000-000000000001','scope-max',2);
select is(public.share_link_admit_group(repeat('a',64),'scope-new@test.invalid')->>'ok','true','new group admission succeeds');
select is((select origin from public.fluck_peer_links where recipient_id='e6170000-0000-4000-8000-000000000002'),'group_link','new grant is group scoped');
select is(public.fluck_a2a_relation('e6170000-0000-4000-8000-000000000001','e6170000-0000-4000-8000-000000000002','max','optimist'),'group_link','ticket relation carries group scope across products');
select is(public.share_link_admit_group(repeat('a',64),'scope-new@test.invalid')->>'already','true','retry is idempotent');
select is((select uses from public.share_links where token_hash=repeat('a',64)),1,'one use after replay');
select is(public.share_link_admit_group(repeat('a',64),'scope-direct@test.invalid')->>'ok','true','existing direct peer may join');
select is(public.fluck_a2a_relation('e6170000-0000-4000-8000-000000000001','e6170000-0000-4000-8000-000000000003','max','max'),'link','independently accepted direct scope remains');
select is(public.share_link_admit_group(repeat('a',64),'scope-other@test.invalid')->>'error','full','distinct visitor is refused at cap');
select is((select count(*)::int from public.fluck_peer_links where recipient_id='e6170000-0000-4000-8000-000000000004'),0,'cap refusal creates no peer');
update public.share_links set revoked_at=now() where token_hash=repeat('a',64);
select is(public.share_link_admit_group(repeat('a',64),'scope-new@test.invalid')->>'already','true','committed result is recoverable after revoke');
select is(public.share_link_admit_group(repeat('a',64),'scope-other@test.invalid')->>'error','revoked','revoke prevents fresh admission');
select is(public.share_link_admit_group(repeat('b',64),'scope-other@test.invalid')->>'error','invalid','non-group cannot grant A2A');
select is(public.share_link_admit(repeat('a',64),'scope-other@test.invalid')->>'error','upgrade_required','legacy public-group admission fails closed');
select ok(not has_function_privilege('anon','public.share_link_admit_group(text,text)','EXECUTE'),'anonymous cannot admit');
select ok(has_function_privilege('authenticated','public.share_link_admit_group(text,text)','EXECUTE'),'signed-in owner contract available');
-- A public Join must not accept a pending direct request as Operate. A later explicit
-- acceptance of a real pending direct request does carry the usual direct consent.
insert into auth.users(id,email,email_confirmed_at) values
 ('e6170000-0000-4000-8000-000000000005','scope-pending@test.invalid',now());
insert into public.fluck_peer_links(requester_id,recipient_id,status) values
 ('e6170000-0000-4000-8000-000000000001','e6170000-0000-4000-8000-000000000005','pending');
insert into public.share_links(token_hash,kind,owner_id,instance_id,max_uses) values
 (repeat('c',64),'group','e6170000-0000-4000-8000-000000000001','scope-max',10);
select is(public.share_link_admit_group(repeat('c',64),'scope-pending@test.invalid')->>'ok','true','pending direct requester may join with group scope');
select is((select origin from public.fluck_peer_links where recipient_id='e6170000-0000-4000-8000-000000000005'),'group_link','pending direct request is not promoted to Operate');
-- Fixture represents a separately presented pending direct request.
update public.fluck_peer_links set status='pending' where recipient_id='e6170000-0000-4000-8000-000000000005';
select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-000000000005',true);
select public.fluck_peer_respond((select id from public.fluck_peer_links where recipient_id='e6170000-0000-4000-8000-000000000005'),true);
select is(public.fluck_a2a_relation('e6170000-0000-4000-8000-000000000001','e6170000-0000-4000-8000-000000000005','max','max'),'link','an explicit direct request acceptance retains direct semantics');
-- Mixed-version receiver scope and mandatory explicit acknowledgement.
insert into public.fluck_web_instances(user_id,instance_id,label,agent_name,endpoint_url) values
 ('e6170000-0000-4000-8000-000000000001','scope-owner-max','Owner','Max','https://scope-owner.test.invalid'),
 ('e6170000-0000-4000-8000-000000000002','scope-new-max','New','Max','https://scope-new.test.invalid'),
 ('e6170000-0000-4000-8000-000000000003','scope-direct-max','Direct','Max','https://scope-direct.test.invalid');
insert into public.fluck_a2a_tickets(ticket_hash,issuer_id,issuer_instance,target_user,target_instance,expires_at) values
 (encode(extensions.digest(repeat('T',43),'sha256'),'hex'),'e6170000-0000-4000-8000-000000000001','scope-owner-max','e6170000-0000-4000-8000-000000000002','scope-new-max',now()+interval '1 minute'),
 (encode(extensions.digest(repeat('U',43),'sha256'),'hex'),'e6170000-0000-4000-8000-000000000001','scope-owner-max','e6170000-0000-4000-8000-000000000002','scope-new-max',now()+interval '1 minute'),
 (encode(extensions.digest(repeat('V',43),'sha256'),'hex'),'e6170000-0000-4000-8000-000000000001','scope-owner-max','e6170000-0000-4000-8000-000000000003','scope-direct-max',now()+interval '1 minute'),
 (encode(extensions.digest(repeat('W',43),'sha256'),'hex'),'e6170000-0000-4000-8000-000000000001','scope-owner-max','e6170000-0000-4000-8000-000000000002','scope-new-max',now()+interval '1 minute');
select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-000000000002',true);
select throws_ok($q$select * from public.fluck_a2a_consume_ticket(repeat('T',43),'scope-new-max')$q$,'P0001','ticket_invalid','old receivers refuse group grants');
select ok((select used_at is null from public.fluck_a2a_tickets where ticket_hash=encode(extensions.digest(repeat('T',43),'sha256'),'hex')),'legacy refusal does not consume the ticket');
select is((select source from public.fluck_a2a_consume_ticket(repeat('T',43),'scope-new-max',true)),'group_link','new receiver explicitly acknowledges scope');
select throws_ok($q$select * from public.fluck_a2a_consume_ticket(repeat('T',43),'scope-new-max',true)$q$,'P0001','ticket_invalid','new ticket remains one use');
select throws_ok($q$select * from public.fluck_a2a_consume_ticket(repeat('U',43),'scope-new-max',false)$q$,'P0001','ticket_invalid','false acknowledgement fails closed');
select throws_ok($q$select * from public.fluck_a2a_consume_ticket(repeat('U',43),'scope-new-max',null)$q$,'P0001','ticket_invalid','null acknowledgement fails closed');
select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-000000000003',true);
select is((select source from public.fluck_a2a_consume_ticket(repeat('V',43),'scope-direct-max')),'link','legacy direct redemption is preserved');
update public.fluck_peer_links set status='revoked' where recipient_id='e6170000-0000-4000-8000-000000000002';
select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-000000000002',true);
select throws_ok($q$select * from public.fluck_a2a_consume_ticket(repeat('W',43),'scope-new-max',true)$q$,'P0001','ticket_invalid','a ticket minted before revocation cannot restore access');
select is((select pronargdefaults::int from pg_proc where oid='public.fluck_a2a_consume_ticket(text,text,boolean)'::regprocedure),0,'scoped overload has no defaults or ambiguous omitted flag');
select ok(not has_function_privilege('anon','public.fluck_a2a_consume_ticket(text,text,boolean)','EXECUTE'),'anonymous cannot redeem scoped tickets');

select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-000000000001',true);
select is(public.share_link_settle_group(repeat('a',64),'scope-new@test.invalid')->>'already','true','settle recovers committed admission after revoke');
select is(public.share_link_settle_group(repeat('c',64),'scope-other@test.invalid')->>'error','revoked','settle cannot create admission on a still-open central token');
select is((select count(*)::int from public.share_link_admissions where token_hash=repeat('c',64) and subject_id='e6170000-0000-4000-8000-000000000004'),0,'settle creates no admission');
select is((select count(*)::int from public.fluck_peer_links where recipient_id='e6170000-0000-4000-8000-000000000004'),0,'settle creates no peer');
select is(public.share_link_settle_group(repeat('b',64),'scope-direct@test.invalid')->>'error','invalid','settle rejects non-group link');
select ok(not has_function_privilege('anon','public.share_link_settle_group(text,text)','EXECUTE'),'settle excludes anonymous');
select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-000000000002',true);
select is(public.share_link_settle_group(repeat('a',64),'scope-new@test.invalid')->>'error','invalid','settle requires actual link owner');

select * from finish();
rollback;
