"""Fetch FEMA NFHL flood hazard zones (layer 28) and BFE lines (layer 16) for each demo region,
simplify with shapely, and write compact JSON into the iOS pack.

Output: ios/FloodMap/Resources/pack/zones_<region>.json, bfe_<region>.json
Raw pages are kept in data/raw/ (gitignored) so the pack can be rebuilt offline.
"""
import json, os, sys, time, datetime
import requests
from shapely.geometry import shape, mapping, box
from shapely.validation import make_valid

sys.path.insert(0, os.path.dirname(__file__))
from regions import REGIONS, UA

BASE = "https://hazards.fema.gov/arcgis/rest/services/public/NFHL/MapServer"
ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
RAW = os.path.join(ROOT, "data", "raw")
PACK = os.path.join(ROOT, "ios", "FloodMap", "Resources", "pack")
TOL = 0.00002  # ~2 m simplification tolerance (degrees)


def query(layer, bbox, fields, page=200):
    feats, offset = [], 0
    while True:
        p = {
            "where": "1=1", "geometry": ",".join(map(str, bbox)), "geometryType": "esriGeometryEnvelope",
            "inSR": 4326, "outSR": 4326, "spatialRel": "esriSpatialRelIntersects", "outFields": fields,
            "returnGeometry": "true", "f": "geojson", "resultOffset": offset, "resultRecordCount": page,
            "geometryPrecision": 6, "maxAllowableOffset": 0.00001,
        }
        for attempt in range(5):
            try:
                r = requests.get(f"{BASE}/{layer}/query", params=p, headers=UA, timeout=120)
                r.raise_for_status()
                d = r.json()
                break
            except Exception as e:  # FEMA's server is flaky; retry
                print(f"  retry {attempt} offset={offset}: {e}", flush=True)
                time.sleep(3 * (attempt + 1))
        else:
            raise SystemExit(f"layer {layer} failed at offset {offset}")
        fs = d.get("features", [])
        feats += fs
        print(f"  layer {layer} offset {offset}: +{len(fs)}", flush=True)
        if len(fs) < page and not d.get("exceededTransferLimit") and not d.get("properties", {}).get("exceededTransferLimit"):
            break
        if not fs:
            break
        offset += len(fs)
    return feats


def rnd(coords):
    return [[round(x, 5), round(y, 5)] for x, y in coords]


def polys(geom):
    if geom.geom_type == "Polygon":
        return [geom]
    if geom.geom_type in ("MultiPolygon", "GeometryCollection"):
        out = []
        for g in geom.geoms:
            out += polys(g)
        return out
    return []


def risk(zone, sub):
    z = (zone or "").upper()
    s = (sub or "").upper()
    if z.startswith("V"):
        return "high_coastal"
    if z in ("A", "AE", "AH", "AO", "AR", "A99") or z.startswith("A"):
        return "floodway" if "FLOODWAY" in s else "high"
    if z == "X" and "0.2" in s:
        return "moderate"
    if z == "D":
        return "undetermined"
    if z == "OPEN WATER":
        return "water"
    return "minimal"


def build(rid, reg):
    bbox = reg["bbox"]
    clip = box(*bbox)
    fetched = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    print(f"{rid}: zones", flush=True)
    zf = query(28, bbox, "FLD_ZONE,ZONE_SUBTY,STATIC_BFE,SFHA_TF,V_DATUM,DEPTH,DFIRM_ID")
    json.dump({"fetched": fetched, "features": zf}, open(os.path.join(RAW, f"zones_{rid}.geojson"), "w"))
    print(f"{rid}: bfe lines", flush=True)
    bf = query(16, bbox, "ELEV,LEN_UNIT,V_DATUM")
    json.dump({"fetched": fetched, "features": bf}, open(os.path.join(RAW, f"bfe_{rid}.geojson"), "w"))

    zones, nverts, dfirms = [], 0, set()
    for f in zf:
        p = f["properties"]
        if not f.get("geometry"):
            continue
        g = make_valid(shape(f["geometry"])).intersection(clip)
        g = g.simplify(TOL, preserve_topology=True)
        bfe = p.get("STATIC_BFE")
        bfe = None if bfe is None or bfe <= -9000 else round(bfe, 1)
        dep = p.get("DEPTH")
        dep = None if dep is None or dep <= -9000 else round(dep, 1)
        dfirms.add(p.get("DFIRM_ID"))
        for poly in polys(g):
            if poly.is_empty or poly.area < 1e-10:
                continue
            rings = [rnd(poly.exterior.coords)] + [rnd(i.coords) for i in poly.interiors if len(i.coords) >= 4]
            nverts += sum(len(r) for r in rings)
            zones.append({"z": p.get("FLD_ZONE"), "s": p.get("ZONE_SUBTY") or "", "k": risk(p.get("FLD_ZONE"), p.get("ZONE_SUBTY")),
                          "b": bfe, "d": dep, "v": p.get("V_DATUM") or "", "r": rings})
    lines = []
    for f in bf:
        p = f["properties"]
        if not f.get("geometry") or p.get("ELEV") is None:
            continue
        g = shape(f["geometry"]).intersection(clip).simplify(TOL)
        parts = [g] if g.geom_type == "LineString" else list(getattr(g, "geoms", []))
        for ln in parts:
            if ln.geom_type == "LineString" and len(ln.coords) >= 2:
                lines.append({"e": round(p["ELEV"], 1), "u": p.get("LEN_UNIT") or "Feet", "v": p.get("V_DATUM") or "", "c": rnd(ln.coords)})
    src = f"FEMA National Flood Hazard Layer, {BASE} layers 28 + 16 (DFIRM {', '.join(sorted(x for x in dfirms if x))})"
    out = {"region": rid, "name": reg["name"], "bbox": bbox, "fetched": fetched, "source": src, "zones": zones}
    zp = os.path.join(PACK, f"zones_{rid}.json")
    json.dump(out, open(zp, "w"), separators=(",", ":"))
    lp = os.path.join(PACK, f"bfe_{rid}.json")
    json.dump({"region": rid, "fetched": fetched, "source": src, "lines": lines}, open(lp, "w"), separators=(",", ":"))
    print(f"{rid}: {len(zf)} features -> {len(zones)} polygons, {nverts} vertices, {os.path.getsize(zp)/1e6:.2f} MB; "
          f"{len(lines)} BFE lines {os.path.getsize(lp)/1e3:.0f} KB", flush=True)


if __name__ == "__main__":
    os.makedirs(RAW, exist_ok=True)
    os.makedirs(PACK, exist_ok=True)
    want = sys.argv[1:] or list(REGIONS)
    for rid in want:
        build(rid, REGIONS[rid])
