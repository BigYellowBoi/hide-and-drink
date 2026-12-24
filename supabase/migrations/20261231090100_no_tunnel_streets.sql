-- Road tunnels aren't streets anyone stands next to: for bars above the Clem Jones Tunnel the
-- "nearest street" was the tunnel. Out of the Brisbane city pack (the pipeline rule skips
-- tunnels from now on, data/map-layers.json).
delete from public.map_features
 where city = 'brisbane' and layer = 'osm:highway (named)'
   and feature_id in ('osm:street/airport-link', 'osm:street/clem-jones-tunnel',
                      'osm:street/cultural-centre-tunnel', 'osm:street/legacy-way');

-- What phones download is stored ready-made (_load_city_pack): build it again,
-- load time first, since it is part of the pack.
update public.city_packs set loaded_at = now() where city = 'brisbane';
update public.city_packs set geojson = public._build_city_pack_json(city) where city = 'brisbane';
