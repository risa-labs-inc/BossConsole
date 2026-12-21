BEGIN;
SELECT plan(12);
INSERT INTO auth.users(id,email) VALUES
 ('e1000000-0000-4000-8000-000000000001','staff@controls.test'),
 ('e1000000-0000-4000-8000-000000000002','other@controls.test');
INSERT INTO runtime_controls.member VALUES
 ('e1000000-0000-4000-8000-000000000001','example',ARRAY['demo']);
CREATE FUNCTION pg_temp.can_do(op text, agent text DEFAULT 'demo') RETURNS boolean LANGUAGE sql AS $$
 SELECT runtime_controls.allows('e1000000-0000-4000-8000-000000000001','skill','sample',op,agent)
$$;
SELECT ok(NOT has_schema_privilege('authenticated','runtime_controls','USAGE'),'private policy schema');
SELECT ok(NOT pg_temp.can_do('install'),'enrolled without a document');
SELECT ok(runtime_controls.allows('e1000000-0000-4000-8000-000000000002','skill','sample','install'),'unmanaged unchanged');
INSERT INTO runtime_controls.policy VALUES ('example','{
 "revision":0,"history":[],"roles":["staff"],"people":[{"id":"e1000000-0000-4000-8000-000000000001","role":"staff","installed":[]}],
 "items":[{"kind":"Skill","id":"sample","actions":["install","submit","publish"]}],
 "rules":{"role/staff/sample/install":"required","role/staff/sample/submit":"allow","role/staff/sample/publish":"deny",
 "person/e1000000-0000-4000-8000-000000000001/sample/publish":"allow"}}');
SELECT ok(pg_temp.can_do('install'),'required permits install');
SELECT ok(NOT pg_temp.can_do('install','other'),'foreign agent denied');
SELECT ok(NOT pg_temp.can_do('publish'),'role denial overrides personal grant');
SELECT ok(pg_temp.can_do('submit'),'submission independent of publication');
UPDATE runtime_controls.policy SET state=jsonb_set(state,'{rules,person/e1000000-0000-4000-8000-000000000001/sample/install}','"deny"') WHERE tenant='example';
SELECT ok(NOT pg_temp.can_do('install'),'personal denial overrides required');
INSERT INTO public.marketplace_listings(id,kind,slug,publisher_id)
 VALUES('e1000000-0000-4000-8000-000000000003','skill','sample','e1000000-0000-4000-8000-000000000001');
CREATE FUNCTION pg_temp.add_version(result text) RETURNS void LANGUAGE sql AS $$
 INSERT INTO public.marketplace_versions(listing_id,version,name,summary,publisher_name,content,created_by,decision)
 VALUES('e1000000-0000-4000-8000-000000000003',1,'Sample','Test','Demo','{}','e1000000-0000-4000-8000-000000000001',result)
$$;
SELECT throws_ok('select pg_temp.add_version(''unreviewed'')','42501','policy_denied','open publication blocked at write');
SELECT lives_ok('select pg_temp.add_version(null)','submission still works');
UPDATE runtime_controls.policy SET state=jsonb_set(state,'{rules,role/staff/sample/submit}','"bogus"') WHERE tenant='example';
SELECT ok(NOT pg_temp.can_do('submit'),'invalid rule denied');
UPDATE runtime_controls.policy SET state='{}' WHERE tenant='example';
SELECT ok(NOT pg_temp.can_do('install'),'broken directory denied');
SELECT * FROM finish();
ROLLBACK;
