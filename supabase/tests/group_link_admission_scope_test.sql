-- Scope/commit contract for Max PR323. No deployment. Run with supabase test db.
begin;
select plan(72);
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

-- ---- refusals and replay on expired, rotated and foreign links ----
insert into public.share_links(token_hash,kind,owner_id,instance_id,max_uses,expires_at) values
 (repeat('d',64),'group','e6170000-0000-4000-8000-000000000001','scope-max',5,now()+interval '1 hour'),
 (repeat('e',64),'group','e6170000-0000-4000-8000-000000000001','scope-max',5,null);
insert into auth.users(id,email,email_confirmed_at) values
 ('e6170000-0000-4000-8000-000000000006','scope-late@test.invalid',now()),
 ('e6170000-0000-4000-8000-000000000007','scope-blocked@test.invalid',now());
select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-000000000001',true);
set local role authenticated;
select is(public.share_link_admit_group(repeat('d',64),'scope-late@test.invalid')->>'already','false','admitted while the link is open, as a signed-in client');
reset role;
update public.share_links set expires_at=now()-interval '1 minute' where token_hash=repeat('d',64);
select is(public.share_link_admit_group(repeat('d',64),' SCOPE-LATE@test.invalid ')->>'already','true','a committed admission replays after expiry');
select is(public.share_link_admit_group(repeat('d',64),'scope-other@test.invalid')->>'error','expired','an expired link admits nobody new');
select is(public.share_link_settle_group(repeat('d',64),'scope-late@test.invalid')->>'already','true','settle recovers it after expiry');
update public.share_links set revoked_at=now() where token_hash=repeat('d',64);
select is(public.share_link_admit_group(repeat('d',64),'scope-other@test.invalid')->>'error','revoked','a rotated link''s old token admits nobody new');
select is(public.share_link_admit_group(repeat('e',64),'scope-late@test.invalid')->>'already','false','the new token is its own admission');
select is((select count(*)::int from public.fluck_peer_links where recipient_id='e6170000-0000-4000-8000-000000000006'),1,'and still one peer row for the pair');
select is(public.share_link_admit_group(repeat('9',64),'scope-other@test.invalid')->>'error','invalid','an unknown token is invalid');
select is(public.share_link_admit_group('nope','scope-other@test.invalid')->>'error','invalid','a malformed token is invalid');
select is(public.share_link_admit_group(null,null)->>'error','invalid','nulls are invalid');
select is(public.share_link_admit_group(repeat('e',64),'nobody@test.invalid')->>'error','no_account','an unknown email has no account');
select is(public.share_link_admit_group(repeat('e',64),'scope-owner@test.invalid')->>'error','self','the owner cannot join their own link');
insert into public.fluck_peer_links(requester_id,recipient_id,status,responded_at,revoked_by) values
 ('e6170000-0000-4000-8000-000000000007','e6170000-0000-4000-8000-000000000001','revoked',now(),'e6170000-0000-4000-8000-000000000007');
select is(public.share_link_admit_group(repeat('e',64),'scope-blocked@test.invalid')->>'error','peer_revoked','a block is never overridden');
select is((select count(*)::int from public.share_link_admissions where subject_id='e6170000-0000-4000-8000-000000000007'),0,'and records no admission');
select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-000000000004',true);
select is(public.share_link_admit_group(repeat('e',64),'scope-other@test.invalid')->>'error','invalid','only the link owner admits');
select set_config('request.jwt.claim.sub','',true);
select is(public.share_link_admit_group(repeat('e',64),'scope-other@test.invalid')->>'error','invalid','nobody signed in: invalid');
select is(public.share_link_settle_group(repeat('e',64),'scope-late@test.invalid')->>'error','invalid','nobody signed in: no settlement');
set local role anon;
select throws_ok($q$select public.share_link_admit_group(repeat('e',64),'scope-other@test.invalid')$q$,'42501',null,'anon is refused before the function runs');
reset role;

-- ---- colleagues: a shared group must not cut off, or restore, the organisation grant ----
insert into auth.users(id,email,email_confirmed_at) values
 ('e6170000-0000-4000-8000-00000000000a','col-ann@test.invalid',now()),
 ('e6170000-0000-4000-8000-00000000000b','col-ben@test.invalid',now()),
 ('e6170000-0000-4000-8000-00000000000c','col-cat@test.invalid',now());
select set_config('request.jwt.claims','{"role":"service_role"}',true);
select ok((public.create_organisation_internal(p_slug=>'scope_org',p_name=>'Scope Org',p_description=>null,
  p_owner_id=>'e6170000-0000-4000-8000-00000000000a',p_domain=>null,p_visibility=>'private',p_join_policy=>'invite_only')->>'success')::boolean,'fixture: an organisation');
select set_config('request.jwt.claims','',true);
create temp table ids on commit drop as select id as org from public.organisations where slug='scope_org';
grant select on ids to authenticated;
insert into public.organisation_members(org_id,user_id,status,joined_at,join_source)
 select (select org from ids),u,'active',now(),'admin' from unnest(array['e6170000-0000-4000-8000-00000000000b','e6170000-0000-4000-8000-00000000000c']::uuid[]) u on conflict do nothing;
update public.organisations set a2a_auto_connect=true where id=(select org from ids);
insert into public.fluck_web_instances(user_id,instance_id,label,agent_name,endpoint_url,agent_kind) values
 ('e6170000-0000-4000-8000-00000000000a','ann-max','Ann','Max','https://ann.test.invalid','max'),
 ('e6170000-0000-4000-8000-00000000000b','ben-max','Ben','Max','https://ben.test.invalid','max'),
 ('e6170000-0000-4000-8000-00000000000b','ben-opt','Ben','Optimist','https://ben-opt.test.invalid','optimist'),
 ('e6170000-0000-4000-8000-00000000000c','cat-max','Cat','Max','https://cat.test.invalid','max');
insert into public.share_links(token_hash,kind,owner_id,instance_id) values (repeat('f',64),'group','e6170000-0000-4000-8000-00000000000a','ann-max');
create temp table t(name text primary key, token text) on commit drop;
grant all on t to authenticated;
-- Cat declined Ann's direct request, which also suspends their organisation grant.
insert into public.fluck_peer_links(requester_id,recipient_id,status,responded_at) values
 ('e6170000-0000-4000-8000-00000000000a','e6170000-0000-4000-8000-00000000000c','declined',now());

set local role authenticated;
select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-00000000000a',true);
insert into t select 'before', public.fluck_a2a_mint_ticket('ann-max','e6170000-0000-4000-8000-00000000000b','ben-max');
select is(public.share_link_admit_group(repeat('f',64),'col-ben@test.invalid')->>'ok','true','a colleague joins by link');
select is(public.share_link_admit_group(repeat('f',64),'col-cat@test.invalid')->>'ok','true','a colleague who had declined a direct request joins by link');
select is((select array_agg(instance_id||':'||source order by instance_id) from public.fluck_peer_list('ann-max') where not same_user),
 array['ben-max:group_link','ben-opt:group_link','cat-max:group_link'],'the directory reports the group link');
insert into t select 'old', public.fluck_a2a_mint_ticket('ann-max','e6170000-0000-4000-8000-00000000000b','ben-max');
insert into t select 'new', public.fluck_a2a_mint_ticket('ann-max','e6170000-0000-4000-8000-00000000000b','ben-max');
insert into t select 'kind', public.fluck_a2a_mint_ticket('ann-max','e6170000-0000-4000-8000-00000000000b','ben-opt');
insert into t select 'optout', public.fluck_a2a_mint_ticket('ann-max','e6170000-0000-4000-8000-00000000000b','ben-max');
insert into t select 'declined', public.fluck_a2a_mint_ticket('ann-max','e6170000-0000-4000-8000-00000000000c','cat-max');
insert into t select 'accepted', public.fluck_a2a_mint_ticket('ann-max','e6170000-0000-4000-8000-00000000000c','cat-max');
select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-00000000000b',true);
select is((select source from public.fluck_a2a_consume_ticket((select token from t where name='before'),'ben-max')),'org','a ticket in flight during the Join still redeems as a colleague');
select is((select source from public.fluck_a2a_consume_ticket((select token from t where name='old'),'ben-max')),'org','an older Max still hears a colleague, read-only, after they share a group');
select is((select source from public.fluck_a2a_consume_ticket((select token from t where name='new'),'ben-max',true)),'group_link','a new Max hears the group link');
select throws_ok($q$select * from public.fluck_a2a_consume_ticket((select token from t where name='kind'),'ben-opt')$q$,'P0001','ticket_invalid','the colleague grant stays within one product');
select lives_ok($q$select public.fluck_a2a_set_org_opt_out((select org from ids),true)$q$,'ben opts out of the organisation grant');
select throws_ok($q$select * from public.fluck_a2a_consume_ticket((select token from t where name='optout'),'ben-max')$q$,'P0001','ticket_invalid','and the group link does not bring it back');
select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-00000000000c',true);
select throws_ok($q$select * from public.fluck_a2a_consume_ticket((select token from t where name='declined'),'cat-max')$q$,'P0001','ticket_invalid','a group Join never restores a colleague grant a declined request suspended');
reset role;
select is((select row(origin,org_suspended)::text from public.fluck_peer_links where recipient_id='e6170000-0000-4000-8000-00000000000c'),'(group_link,t)','the suspension is recorded');
-- A later direct request cat accepts is a full direct link again.
update public.fluck_peer_links set status='pending' where recipient_id='e6170000-0000-4000-8000-00000000000c';
set local role authenticated;
select lives_ok($q$select public.fluck_peer_respond((select id from public.fluck_peer_links where recipient_id='e6170000-0000-4000-8000-00000000000c'),true)$q$,'cat accepts a direct request');
select is((select source from public.fluck_a2a_consume_ticket((select token from t where name='accepted'),'cat-max')),'link','which grants a direct link');
reset role;
select is((select row(origin,org_suspended)::text from public.fluck_peer_links where recipient_id='e6170000-0000-4000-8000-00000000000c'),'(direct,f)','and clears the group scope');

-- ---- the legacy non-group contract still grants a direct link, whatever the row was before ----
update public.fluck_peer_links set status='pending',origin='group_link',org_suspended=true where recipient_id='e6170000-0000-4000-8000-000000000005';
select set_config('request.jwt.claim.sub','e6170000-0000-4000-8000-000000000001',true);
select is(public.share_link_admit(repeat('b',64),'scope-pending@test.invalid')->>'ok','true','a non-group link still admits');
select is((select row(status,origin,org_suspended)::text from public.fluck_peer_links where recipient_id='e6170000-0000-4000-8000-000000000005'),'(accepted,direct,f)','with a direct link');
select ok((select bool_and(prosecdef and 'search_path=""'=any(proconfig)) from pg_proc where oid in (
 'public.share_link_admit_group(text,text)'::regprocedure,'public.share_link_settle_group(text,text)'::regprocedure,
 'public.share_link_admit(text,text)'::regprocedure,'public.fluck_peer_respond(uuid,boolean)'::regprocedure,
 'public.fluck_peer_list(text)'::regprocedure,'public.fluck_a2a_consume_ticket(text,text)'::regprocedure,
 'public.fluck_a2a_consume_ticket(text,text,boolean)'::regprocedure)),'every changed RPC is security definer with an empty search_path');
select ok(not has_function_privilege('authenticated','public.fluck_a2a_relation(uuid,uuid,text,text)','EXECUTE'),'the relation helper stays internal');

select * from finish();
rollback;
