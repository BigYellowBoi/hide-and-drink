-- Road tunnels are not streets (20261231090100_no_tunnel_streets.sql).
begin;
create extension if not exists pgtap with schema extensions;
set search_path = public, extensions;

select plan(3);

select is_empty(
  $$select feature_id from public.map_features
     where city = 'brisbane' and layer = 'osm:highway (named)'
       and feature_id in ('osm:street/airport-link', 'osm:street/clem-jones-tunnel',
                          'osm:street/cultural-centre-tunnel', 'osm:street/legacy-way')$$,
  'no tunnel is a street the matching question can pick');
select is_empty(
  $$select f ->> 'id' from public.city_packs p, jsonb_array_elements(p.geojson -> 'features') f
     where p.city = 'brisbane' and f ->> 'id' = 'osm:street/clem-jones-tunnel'$$,
  'nor is it in the pack phones download');
select is(
  (select jsonb_array_length(geojson -> 'features') from public.city_packs where city = 'brisbane'),
  (select count(*)::integer from public.map_features where city = 'brisbane'),
  'the stored pack still has every other feature');

select * from finish();
rollback;
