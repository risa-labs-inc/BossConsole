-- Store theme previews (20261217170000): the service role learns which bundle each live, unrestricted theme listing serves.
begin;
select plan(8);

insert into auth.users (id, email, email_confirmed_at) values
    ('c6000000-0000-4000-8000-0000000000a1', 'pub@previews.test', now());

-- One listing with one approved version holding a bundle; [agents] restricts it, [st] is the listing's status.
create function pg_temp.listing(s text, k text, st text default 'live', agents text[] default '{}', has_bundle boolean default true)
returns void language plpgsql as $$
declare l uuid; v uuid;
begin
    insert into public.marketplace_listings (kind, slug, publisher_id, status)
        values (k::public.marketplace_kind, s, 'c6000000-0000-4000-8000-0000000000a1', st::public.marketplace_status) returning id into l;
    insert into public.marketplace_versions (listing_id, version, name, summary, publisher_name, content, decision, bundle_path, allowed_agents)
        values (l, 3, 'Item ' || s, 'One line.', 'Pub', '{}', 'approved', case when has_bundle then 'bundles/' || s || '.zip' end, agents)
        returning id into v;
    update public.marketplace_listings set live_version_id = v where id = l;
end $$;

select pg_temp.listing('pv-ember', 'theme');
select pg_temp.listing('pv-private', 'theme', agents => array['ai.rever.boss.plugin.dynamic.max']);
select pg_temp.listing('pv-down', 'theme', st => 'suspended');
select pg_temp.listing('pv-skill', 'skill');
select pg_temp.listing('pv-bare', 'theme', has_bundle => false);

select is(public.marketplace_theme_bundles(array['pv-ember']),
    '[{"slug":"pv-ember","version":3,"path":"bundles/pv-ember.zip"}]'::jsonb, 'a live theme names its version and bundle');
select is(public.marketplace_theme_bundles(array['pv-private','pv-down','pv-skill','pv-bare','pv-unknown']),
    '[]'::jsonb, 'restricted, suspended, non-theme, bundle-less and unknown listings are left out');
select is(public.marketplace_theme_bundles('{}'), '[]'::jsonb, 'no names, no rows');
select is(public.marketplace_theme_bundles(null), '[]'::jsonb, 'null is no names');
select is(public.marketplace_theme_bundles(array_fill('pv-unknown'::text, array[50]) || 'pv-ember'::text), '[]'::jsonb, 'only the first 50 names are read');
select ok(not has_function_privilege('anon', 'public.marketplace_theme_bundles(text[])', 'execute'), 'not for anon');
select ok(not has_function_privilege('authenticated', 'public.marketplace_theme_bundles(text[])', 'execute'), 'not for signed-in people');
select ok(has_function_privilege('service_role', 'public.marketplace_theme_bundles(text[])', 'execute'), 'for the edge function');

select * from finish();
rollback;
