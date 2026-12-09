"""OSM layers (venues, POI categories, named streets) from Overpass or a local .osm.pbf extract.

Both sources are normalised to elements: {"id": "node/1", "tags": {...}, "geom": shapely geometry,
"kind": "node" | "way" | "area"}. Layer rules come from data/map-layers.json.
"""

from __future__ import annotations

import re
from collections import defaultdict
from pathlib import Path

import shapely
from shapely.geometry import LineString, MultiPolygon, Point, Polygon
from shapely.ops import polygonize, unary_union

from pipeline.geo import Projector, clip, tidy

KEEP_TAGS = ("addr:housenumber", "addr:street", "addr:suburb", "opening_hours", "website", "cuisine")


# ---------------------------------------------------------------------------
# Tag rules
# ---------------------------------------------------------------------------

def _value_matches(value: str | None, allowed) -> bool:
    if value is None:
        return False
    if allowed == "*":
        return True
    if isinstance(allowed, dict):  # {"match": "regex"}: case-insensitive search in the whole value
        return re.search(allowed["match"], value, re.IGNORECASE) is not None
    items = {v.strip() for v in value.split(";")}
    return any(a in items for a in allowed)


def rule_matches(tags: dict, rule: dict) -> bool:
    if not all(_value_matches(tags.get(k), v) for k, v in rule.get("all", {}).items()):
        return False
    anyof = rule.get("any")
    return not anyof or any(_value_matches(tags.get(k), v) for k, v in anyof.items())


def matching_rule(tags: dict, layer: dict) -> int | None:
    """Index of the first rule the tags match, or None (no match, or excluded)."""
    if layer.get("require_name") and not tags.get("name"):
        return None
    if any(rule_matches(tags, r) for r in layer.get("none", [])):
        return None
    return next((i for i, r in enumerate(layer["rules"]) if rule_matches(tags, r)), None)


def layer_matches(tags: dict, layer: dict) -> bool:
    return matching_rule(tags, layer) is not None


def _merge_same_name(features: list[dict], radius_m: float, projector: Projector) -> list[dict]:
    """Drop a feature when one with the same brand (else name; case-insensitive) and an earlier rule, or the
    same rule and a smaller id, lies within radius_m: e.g. a 7-Eleven tagged both as its shop and as its fuel
    station."""
    kept: list[tuple[dict, object]] = []
    for f in sorted(features, key=lambda f: (f["_rule"], f["id"])):
        p = Point(*projector.to_m.transform(f["geometry"].x, f["geometry"].y))
        if any(k["_key"] == f["_key"] and p.distance(kp) <= radius_m for k, kp in kept):
            continue
        kept.append((f, p))
    return [f for f, _ in kept]


def rule_keys(layers: list[dict]) -> set[str]:
    """Keys of each rule's `all`: enough to pre-filter elements cheaply. Pattern keys are left out when
    the rule has another key (a name pattern alone would let every named element through)."""
    keys = set()
    for layer in layers:
        for r in layer["rules"]:
            cond = r.get("all", {})
            plain = {k for k, v in cond.items() if not isinstance(v, dict)}
            keys.update(plain or cond.keys())
    return keys


def overpass_query(layers: list[dict], area, include: frozenset[str] = frozenset()) -> str:
    """One Overpass query fetching every element any layer could match inside the area, plus the
    venue `include` ids (fetched by id, so their tags need not match any rule)."""
    minx, miny, maxx, maxy = area.bounds
    bbox = f"{miny:.6f},{minx:.6f},{maxy:.6f},{maxx:.6f}"
    parts = []
    for layer in layers:
        for r in layer["rules"]:
            sel = ""
            for k, v in r.get("all", {}).items():
                if v == "*":
                    sel += f'["{k}"]'
                elif isinstance(v, dict):
                    sel += f'["{k}"~"{v["match"]}",i]'
                else:
                    vals = "|".join(re.escape(x) for x in v)
                    sel += f'["{k}"~"(^|;)({vals})(;|$)"]'
            parts.append(f"  nwr{sel}({bbox});")
    by_type: dict[str, list[str]] = defaultdict(list)
    for fid in include:
        kind, _, num = fid.removeprefix("osm:").partition("/")
        by_type[kind].append(num)
    for kind, nums in by_type.items():
        parts.append(f"  {kind}(id:{','.join(sorted(nums, key=int))});")
    body = "\n".join(sorted(set(parts)))
    return f"[out:json][timeout:240];\n(\n{body}\n);\nout geom qt;"


# ---------------------------------------------------------------------------
# Sources
# ---------------------------------------------------------------------------

AREA_HINTS = {"building", "leisure", "amenity", "tourism", "landuse", "shop", "craft", "area", "natural", "water",
              "waterway"}


def _way_is_area(tags: dict, coords) -> bool:
    if len(coords) < 4 or coords[0] != coords[-1]:
        return False
    if tags.get("area") == "no":
        return False
    if "highway" in tags and tags.get("area") != "yes":
        return False
    return any(k in tags for k in AREA_HINTS)


def from_overpass(body: dict) -> list[dict]:
    out = []
    for el in body.get("elements", []):
        tags = el.get("tags") or {}
        if not tags:
            continue
        oid = f"{el['type']}/{el['id']}"
        if el["type"] == "node":
            out.append({"id": oid, "tags": tags, "geom": Point(el["lon"], el["lat"]), "kind": "node"})
        elif el["type"] == "way" and el.get("geometry"):
            coords = [(p["lon"], p["lat"]) for p in el["geometry"]]
            if len(coords) < 2:
                continue
            if _way_is_area(tags, coords):
                out.append({"id": oid, "tags": tags, "geom": Polygon(coords), "kind": "area"})
            else:
                out.append({"id": oid, "tags": tags, "geom": LineString(coords), "kind": "way"})
        elif el["type"] == "relation" and tags.get("type") in ("multipolygon", "boundary"):
            lines = [
                LineString([(p["lon"], p["lat"]) for p in m["geometry"]])
                for m in el.get("members", [])
                if m.get("type") == "way" and len(m.get("geometry") or []) >= 2
            ]
            polys = list(polygonize(unary_union(lines))) if lines else []
            if polys:
                geom = unary_union(polys)
                out.append({"id": oid, "tags": tags, "geom": geom, "kind": "area"})
    return out


def from_pbf(path: Path, layers: list[dict], area, include: frozenset[str] = frozenset()) -> list[dict]:
    """Read a .osm.pbf extract with pyosmium, keeping only elements a layer could match (or `include` ids)."""
    import osmium
    from shapely import wkb

    keys = rule_keys(layers)
    if include:
        keys = keys | {"name"}  # forced venues may carry none of the rule keys
    rule_keys_only = rule_keys(layers)
    minx, miny, maxx, maxy = area.bounds
    bbox = shapely.box(minx, miny, maxx, maxy)
    factory = osmium.geom.WKBFactory()
    out = []

    def wanted(obj, tags) -> bool:
        if any(k in tags for k in rule_keys_only):
            return True
        if not include:
            return False
        if obj.is_area():
            oid = f"osm:way/{obj.orig_id()}" if obj.from_way() else f"osm:relation/{obj.orig_id()}"
        else:
            oid = f"osm:{'node' if obj.is_node() else 'way'}/{obj.id}"
        return oid in include

    fp = (
        osmium.FileProcessor(str(path))
        .with_locations()
        .with_areas()
        .with_filter(osmium.filter.KeyFilter(*sorted(keys)))
    )
    for obj in fp:
        tags = dict(obj.tags)
        if not wanted(obj, tags):
            continue
        try:
            if obj.is_node():
                if not (minx <= obj.location.lon <= maxx and miny <= obj.location.lat <= maxy):
                    continue
                out.append({"id": f"node/{obj.id}", "tags": tags,
                            "geom": Point(obj.location.lon, obj.location.lat), "kind": "node"})
            elif obj.is_way():
                geom = wkb.loads(factory.create_linestring(obj), hex=True)
                if not geom.intersects(bbox):
                    continue
                coords = list(geom.coords)
                if _way_is_area(tags, coords):
                    continue  # emitted as an area below
                out.append({"id": f"way/{obj.id}", "tags": tags, "geom": geom, "kind": "way"})
            elif obj.is_area():
                geom = wkb.loads(factory.create_multipolygon(obj), hex=True)
                if not geom.intersects(bbox):
                    continue
                oid = f"way/{obj.orig_id()}" if obj.from_way() else f"relation/{obj.orig_id()}"
                if isinstance(geom, MultiPolygon) and len(geom.geoms) == 1:
                    geom = geom.geoms[0]
                out.append({"id": oid, "tags": tags, "geom": geom, "kind": "area"})
        except (RuntimeError, osmium.InvalidLocationError, ValueError):
            continue  # broken geometry at the extract's edge
    return out


# ---------------------------------------------------------------------------
# Layers
# ---------------------------------------------------------------------------

def _slug(name: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")


def _kind(tags: dict, layer: dict) -> str | None:
    for k in layer.get("kind_keys", []):
        if tags.get(k):
            return tags[k].split(";")[0]
    return None


def build_point_layer(layer: dict, elements: list[dict], area, prepared, projector: Projector,
                      include: frozenset[str] = frozenset()) -> list[dict]:
    """Elements matching the layer's rules, plus `include` ids (e.g. "osm:node/1") whatever their tags."""
    features = {}
    for el in elements:
        if el["kind"] == "way":
            continue
        forced = f"osm:{el['id']}" in include
        rule = -1 if forced else matching_rule(el["tags"], layer)
        if rule is None:
            continue
        if not el["tags"].get("name"):
            continue
        g = el["geom"]
        point = g if g.geom_type == "Point" else g.point_on_surface()
        point = clip(point, area, prepared)
        if point is None:
            continue
        props = {k: el["tags"][k] for k in KEEP_TAGS if k in el["tags"]}
        kind = _kind(el["tags"], layer)
        if kind:
            props["kind"] = kind
        fid = f"osm:{el['id']}"
        features[fid] = {
            "id": fid,
            "layer": layer["id"],
            "name": el["tags"]["name"],
            "geometry": tidy(point, projector, 0),
            "props": props,
            "_rule": rule,
            "_key": (el["tags"].get("brand") or el["tags"]["name"]).casefold(),
        }
    out = list(features.values())
    if layer.get("merge_same_name_within_m"):
        out = _merge_same_name(out, layer["merge_same_name_within_m"], projector)
    for f in out:
        del f["_rule"], f["_key"]
    return out


def build_line_layer(layer: dict, elements: list[dict], area, prepared, projector: Projector, simplify_m: float):
    by_name = defaultdict(list)
    for el in elements:
        if el["kind"] != "way" or not layer_matches(el["tags"], layer):
            continue
        by_name[el["tags"]["name"]].append(el)
    features = []
    used: set[str] = set()
    for name, els in sorted(by_name.items()):
        merged = clip(shapely.line_merge(unary_union([e["geom"] for e in els])), area, prepared)
        if merged is None:
            continue
        geom = tidy(merged, projector, simplify_m)
        if geom is None:
            continue
        slug, n = _slug(name) or "unnamed", 1
        while (fid := f"osm:street/{slug}" + (f"-{n}" if n > 1 else "")) in used:
            n += 1
        used.add(fid)
        features.append({
            "id": fid,
            "layer": layer["id"],
            "name": name,
            "geometry": geom,
            "props": {"ways": len(els)},
        })
    return features


def build_polygon_layer(layer: dict, elements: list[dict], area, prepared, projector: Projector,
                        simplify_m: float) -> list[dict]:
    """Areas (e.g. water) clipped to the pack extent; unnamed allowed unless require_name."""
    features = []
    for el in elements:
        if el["kind"] != "area" or not layer_matches(el["tags"], layer):
            continue
        g = clip(el["geom"].buffer(0) if not el["geom"].is_valid else el["geom"], area, prepared)
        if g is None:
            continue
        g = tidy(g, projector, layer.get("simplify_m", simplify_m))
        if g is None or g.area == 0:
            continue
        features.append({
            "id": f"osm:{el['id']}",
            "layer": layer["id"],
            "name": el["tags"].get("name", ""),
            "geometry": g,
            "props": {k: el["tags"][k] for k in ("natural", "water", "waterway") if k in el["tags"]},
        })
    return features


def edit_ids(entries, layer: str = "venues") -> frozenset[str]:
    """Ids from an edit list: plain strings or {"id": ..., "note": ..., "layer": ...}. Entries without a
    layer are venue edits."""
    out = set()
    for e in entries or []:
        e_layer = e.get("layer", "venues") if isinstance(e, dict) else "venues"
        if e_layer == layer:
            out.add(e["id"] if isinstance(e, dict) else str(e))
    return frozenset(out)


def edit_layers(edits: dict) -> set[str]:
    """Every layer an edit names."""
    return {e.get("layer", "venues") if isinstance(e, dict) else "venues"
            for k in ("add", "include", "exclude", "rename") for e in edits.get(k) or []}


def apply_venue_edits(features: list[dict], edits: dict, area, prepared, layer: str = "venues") -> list[dict]:
    """Edits for one point layer: drop `exclude` ids, fix names (`rename`: {id, name}), append `add`
    entries (manual points)."""
    excluded = edit_ids(edits.get("exclude"), layer)
    clash = excluded & (edit_ids(edits.get("include"), layer) | edit_ids(edits.get("rename"), layer))
    if clash:
        raise ValueError(f"{layer} ids both kept and excluded: {sorted(clash)}")
    names = {e["id"]: e["name"] for e in edits.get("rename") or [] if e.get("layer", "venues") == layer}
    out = [{**f, "name": names[f["id"]]} if f["id"] in names else f for f in features if f["id"] not in excluded]
    for add in edits.get("add", []):
        if add.get("layer", "venues") != layer:
            continue
        if not str(add["id"]).startswith("manual:"):
            raise ValueError(f"manual ids must start with 'manual:': {add['id']}")
        point = clip(Point(add["lon"], add["lat"]), area, prepared)
        if point is None:
            continue
        props = {"manual": True}
        if layer == "venues":
            props["kind"] = add.get("kind", "restaurant")
        if add.get("address"):
            props["address"] = add["address"]
        out.append({
            "id": add["id"],
            "layer": layer,
            "name": add["name"],
            "geometry": shapely.set_precision(point, 1e-6),
            "props": props,
        })
    return out


def unmatched_edits(features: list[dict], edits: dict, layer: str = "venues") -> dict[str, list[str]]:
    """Include/exclude ids that matched nothing in this build: gone from OSM, or outside the pack."""
    seen = {f["id"] for f in features}
    return {k: sorted(edit_ids(edits.get(k), layer) - seen) for k in ("include", "exclude", "rename")
            if edit_ids(edits.get(k), layer) - seen}


def build_layers(layers: list[dict], elements: list[dict], area, prepared, projector, simplify_m, venue_edits,
                 log=print):
    point_ids = {la["id"] for la in layers if la["geometry"] == "point"}
    unknown = edit_layers(venue_edits) - point_ids
    if unknown:
        raise ValueError(f"edits name layers that are not point layers: {sorted(unknown)}")
    out = []
    for layer in layers:
        if layer["geometry"] == "line":
            feats = build_line_layer(layer, elements, area, prepared, projector, simplify_m)
        elif layer["geometry"] == "polygon":
            feats = build_polygon_layer(layer, elements, area, prepared, projector, simplify_m)
        else:
            include = edit_ids(venue_edits.get("include"), layer["id"])
            feats = build_point_layer(layer, elements, area, prepared, projector, include)
            for k, ids in unmatched_edits(feats, venue_edits, layer["id"]).items():
                log(f"warning: {layer['id']} {k} ids not in this build (gone from OSM, or outside the pack): "
                    f"{', '.join(ids)}")
            feats = apply_venue_edits(feats, venue_edits, area, prepared, layer["id"])
        out.extend(feats)
    return out
