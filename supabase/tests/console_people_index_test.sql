-- pgTAP tests for 20261219100000_console_people_index: the whole directory in one read, this month's AI totals,
-- and the inventory sync that writes only differences. Made-up people only.
begin;
select plan(32);

insert into auth.users(id,email,email_confirmed_at)
 select ('e3100000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid,'person'||n||'@people-index.test',now() from generate_series(1,450)n;
insert into public.user_roles(user_id,role_id) select 'e3100000-0000-4000-8000-000000000001',id from public.roles where name='admin';
insert into public.user_roles(user_id,role_id) select 'e3100000-0000-4000-8000-000000000003',id from public.roles where name='platform_viewer';
insert into public.agents_service_accounts(user_id,purpose) values('e3100000-0000-4000-8000-000000000449','provisioner');
update auth.users set deleted_at=now() where id='e3100000-0000-4000-8000-000000000450';
create function pg_temp.as_user(p uuid) returns void language sql as $$
 select set_config('request.jwt.claim.sub',coalesce(p::text,''),true),set_config('request.jwt.claims',json_build_object('role','authenticated','sub',p)::text,true);
$$;
-- n pods; pod i belongs to person i+10 when i<=owned.
create function pg_temp.snap(n integer, owned integer default 0, health text default 'healthy') returns jsonb language sql as $$
 select jsonb_build_object('runtime_available',true,'builtins',jsonb_build_object('optimist',true,'max',true),'instances',
 coalesce((select jsonb_agg(jsonb_build_object('instance_id','pod-'||i,'state','active','capacity',1,'image','registry/boss@sha256:test','tier','standard',
 'runtime',jsonb_build_object('state','running','health',health,'started_at',1000,'restart_count',0),'users',
 case when i<=owned then jsonb_build_array(jsonb_build_object('email','Person'||(i+10)||'@people-index.test','boss_user_id',('e3100000-0000-4000-8000-'||lpad((i+10)::text,12,'0'))::uuid,'state','assigned')) else '[]'::jsonb end) order by i) from generate_series(1,n)i),'[]'::jsonb));
$$;
create temp table t(at timestamptz); insert into t values(clock_timestamp()-interval '10 minutes');
grant select on t to authenticated,anon; grant execute on all functions in schema pg_temp to authenticated,anon;

-- 1. platform_people_index
select has_index('public','platform_pod_owners','platform_pod_owners_instance',array['deployment','instance_id'],'owners indexed by pod');
select ok(not has_function_privilege('anon','public.platform_people_index()','execute'),'anon cannot read the directory');
select ok((select bool_and(prosecdef and 'search_path=""'=any(proconfig)) from pg_proc where oid in
 ('public.platform_people_index()'::regprocedure,'public.platform_ai_month_totals()'::regprocedure,'public.sync_platform_inventory(text,uuid,timestamptz,jsonb)'::regprocedure)),'definer search_path pinned');
set local role anon;
select throws_ok('select public.platform_people_index()','42501',null,'anon actual call denied');
reset role;
set local role authenticated;
select pg_temp.as_user('e3100000-0000-4000-8000-000000000002');
select throws_ok('select public.platform_people_index()','42501',null,'ordinary person denied');
select throws_ok('select public.platform_ai_month_totals()','42501',null,'ordinary person denied AI totals');
select pg_temp.as_user('e3100000-0000-4000-8000-000000000003');
create temp table idx as select public.platform_people_index() v;
select is((select count(*)::int from idx,jsonb_array_elements(v->'people')p where p->>'email' like '%@people-index.test'),448,'viewer reads everyone, beyond one page, without service or deleted accounts');
select is((select count(distinct p->>'user_id')::int from idx,jsonb_array_elements(v->'people')p where p->>'email' like '%@people-index.test'),448,'no duplicates');
select is((select p->>'platform_role' from idx,jsonb_array_elements(v->'people')p where p->>'email'='person1@people-index.test'),'admin','role column as in platform_people_page');
select is((select p->'installs' from idx,jsonb_array_elements(v->'people')p where p->>'email'='person5@people-index.test'),'[]'::jsonb,'no invented installs');
select is((select array_agg(k order by k) from idx,jsonb_array_elements(v->'people')p,jsonb_object_keys(p)k where p->>'email'='person5@people-index.test'),
 (select array_agg(k order by k) from jsonb_array_elements(public.platform_people_page(null,200,'person5@people-index.test')->'people')p,jsonb_object_keys(p)k),
 'same columns as platform_people_page');
select is(public.platform_ai_month_totals()->'users'->'e3100000-0000-4000-8000-000000000005',null,'no AI use, no entry');
reset role;

-- 2. sync: the same answers and checks as before
set local role authenticated;
select pg_temp.as_user('e3100000-0000-4000-8000-000000000001');
select throws_ok($q$select public.sync_platform_inventory('idx',gen_random_uuid(),now(),pg_temp.snap(1))$q$,'42501',null,'only the provisioner syncs');
select pg_temp.as_user('e3100000-0000-4000-8000-000000000449');
select is(public.sync_platform_inventory('idx','e3200000-0000-4000-8000-000000000001',(select at from t),pg_temp.snap(300,200)),'{"accepted":true,"instances":300}'::jsonb,'first snapshot accepted');
reset role;
create temp table before as select ctid::text c,instance_id from public.platform_pod_inventory where deployment='idx';
create temp table owners_before as select ctid::text c,user_id from public.platform_pod_owners where deployment='idx';
set local role authenticated;
select pg_temp.as_user('e3100000-0000-4000-8000-000000000449');
select is(public.sync_platform_inventory('idx',gen_random_uuid(),(select at+interval '1 second' from t),pg_temp.snap(300,200))->>'accepted','true','same snapshot again accepted');
reset role;
select is((select count(*)::int from public.platform_pod_inventory p join before b on b.instance_id=p.instance_id and b.c=p.ctid::text where p.deployment='idx'),300,'unchanged pods are not rewritten');
select is((select count(*)::int from public.platform_pod_owners o join owners_before b on b.user_id=o.user_id and b.c=o.ctid::text where o.deployment='idx'),200,'unchanged owners are not rewritten');
set local role authenticated;
select pg_temp.as_user('e3100000-0000-4000-8000-000000000449');
-- pod-1 unhealthy, pods 251..300 gone, 201..250 lose nothing, owner of pod-200 leaves, person 211 moves onto pod-250.
select is(public.sync_platform_inventory('idx',gen_random_uuid(),(select at+interval '2 seconds' from t),
 jsonb_set(jsonb_set(jsonb_set(pg_temp.snap(250,199),'{instances,0,runtime,health}','"unhealthy"'),'{instances,0,users}','[]'),
  '{instances,249,users}','[{"email":"person11@people-index.test","boss_user_id":"e3100000-0000-4000-8000-000000000011","state":"assigned"}]'))->>'instances','250','changed snapshot accepted');
reset role;
select is((select count(*)::int from public.platform_pod_inventory where deployment='idx'),250,'gone pods deleted');
select is((select health from public.platform_pod_inventory where deployment='idx' and instance_id='pod-1'),'unhealthy','changed pod updated');
select is((select instance_id from public.platform_pod_owners where deployment='idx' and user_id='e3100000-0000-4000-8000-000000000011'),'pod-250','owner moved between pods');
select is((select count(*)::int from public.platform_pod_owners where deployment='idx'),199,'owner who left removed');
select is((select count(*)::int from public.platform_pod_inventory p join before b on b.instance_id=p.instance_id and b.c=p.ctid::text where p.deployment='idx'),249,'only changed pods rewritten');
set local role authenticated;
select pg_temp.as_user('e3100000-0000-4000-8000-000000000449');
select throws_ok($q$select public.sync_platform_inventory('idx',gen_random_uuid(),(select at+interval '3 seconds' from t),
 jsonb_set(pg_temp.snap(250,199),'{instances,120,users,0,email}','"wrong@people-index.test"'))$q$,'22023','inventory_owner_mismatch','a bad owner anywhere rejects the whole snapshot');
select throws_ok($q$select public.sync_platform_inventory('idx',gen_random_uuid(),(select at+interval '3 seconds' from t),
 jsonb_set(pg_temp.snap(250),'{instances,7,secret}','"x"'))$q$,'22023','invalid_inventory_instance','unexpected fields rejected');
select throws_ok($q$select public.sync_platform_inventory('idx',gen_random_uuid(),(select at+interval '3 seconds' from t),
 jsonb_set(pg_temp.snap(3),'{instances,2,instance_id}','"pod-1"'))$q$,'23505','duplicate_inventory_instance','one instance twice rejected');
select throws_ok($q$select public.sync_platform_inventory('idx',gen_random_uuid(),(select at+interval '3 seconds' from t),
 jsonb_set(pg_temp.snap(3,1),'{instances,1,users}',pg_temp.snap(3,1)#>'{instances,0,users}'))$q$,'23505','duplicate_inventory_owner','one person on two pods rejected');
reset role;
select is((select count(*)::int from public.platform_pod_inventory where deployment='idx'),250,'rejected snapshots change nothing');
select is((select count(*)::int from public.platform_pod_owners where deployment='idx'),199,'rejected snapshots keep owners');
set local role authenticated;
select pg_temp.as_user('e3100000-0000-4000-8000-000000000449');
select is(public.sync_platform_inventory('big',gen_random_uuid(),(select at from t),pg_temp.snap(12000))->>'instances','12000','more than 10,000 instances accepted');
select is(public.sync_platform_inventory('idx',gen_random_uuid(),(select at+interval '4 seconds' from t),pg_temp.snap(0))->>'accepted','true','empty snapshot accepted');
reset role;
select is((select count(*)::int from public.platform_pod_inventory where deployment='idx')+(select count(*)::int from public.platform_pod_owners where deployment='idx'),0,'empty snapshot clears only its deployment');
select * from finish();
rollback;
