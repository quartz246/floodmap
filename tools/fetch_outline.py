"""Offline base map: when Apple's map tiles are not cached (Airplane Mode), the app draws these
US Census TIGERweb layers under the flood zones so the user can still see rivers, the shore and streets.

Writes ios/FloodMap/Resources/pack/outline_<region>.json:
  water  : polygons (areal hydrography: rivers, bays, ocean edge)
  roads  : [{"k": "p"|"s"|"l", "c": [[lon,lat],...]}]  primary / secondary / local streets
  county : county boundary lines
"""
import json, os, sys, time, datetime
import requests
from shapely.geometry import shape, box
from shapely.validation import make_valid

sys.path.insert(0, os.path.dirname(__file__))
from regions import REGIONS, UA

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
PACK = os.path.join(ROOT, "ios", "FloodMap", "Resources", "pack")
TW = "https://tigerweb.geo.census.gov/arcgis/rest/services/TIGERweb"


def query(svc, layer, bbox, fields="OBJECTID", page=1000):
    feats, offset = [], 0
    while True:
        p = {"where": "1=1", "geometry": ",".join(map(str, bbox)), "geometryType": "esriGeometryEnvelope", "inSR": 4326,
             "outSR": 4326, "spatialRel": "esriSpatialRelIntersects", "outFields": fields, "returnGeometry": "true",
             "f": "geojson", "resultOffset": offset, "resultRecordCount": page, "geometryPrecision": 5, "maxAllowableOffset": 0.00002}
        for i in range(6):
            try:
                r = requests.get(f"{TW}/{svc}/MapServer/{layer}/query", params=p, headers=UA, timeout=120)
                d = r.json()
                if "features" in d:
                    break
            except Exception as e:
                print("  retry", e, flush=True)
            time.sleep(3)
        else:
            raise SystemExit(f"{svc}/{layer} failed")
        fs = d["features"]
        feats += fs
        if len(fs) < page:
            return feats
        offset += len(fs)


def rnd(cs):
    return [[round(x, 5), round(y, 5)] for x, y in cs]


def lines_of(g):
    if g.is_empty:
        return []
    if g.geom_type == "LineString":
        return [g]
    if g.geom_type == "Polygon":
        return [g.exterior]
    return [x for part in getattr(g, "geoms", []) for x in lines_of(part)]


def build(rid, reg, local):
    clip = box(*reg["bbox"])
    out = {"region": rid, "fetched": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
           "source": "US Census Bureau TIGERweb (Hydro 1, Transportation 2/6/8, State_County 1)", "water": [], "roads": [], "county": []}
    for f in query("Hydro", 1, reg["bbox"]):
        g = make_valid(shape(f["geometry"])).intersection(clip).simplify(0.00003)
        for p in ([g] if g.geom_type == "Polygon" else [x for x in getattr(g, "geoms", []) if x.geom_type == "Polygon"]):
            if p.area > 2e-8:
                out["water"].append([rnd(p.exterior.coords)] + [rnd(i.coords) for i in p.interiors if len(i.coords) > 3])
    for layer, k in [(2, "p"), (6, "s")] + ([(8, "l")] if local else []):
        for f in query("Transportation", layer, reg["bbox"]):
            g = shape(f["geometry"]).intersection(clip).simplify(0.00002)
            for ln in lines_of(g):
                if len(ln.coords) >= 2:
                    out["roads"].append({"k": k, "c": rnd(ln.coords)})
    for f in query("State_County", 1, reg["bbox"]):
        g = make_valid(shape(f["geometry"])).boundary.intersection(clip).simplify(0.00003)
        out["county"] += [rnd(l.coords) for l in lines_of(g) if len(l.coords) >= 2]
    path = os.path.join(PACK, f"outline_{rid}.json")
    json.dump(out, open(path, "w"), separators=(",", ":"))
    print(f"{rid}: water {len(out['water'])}, roads {len(out['roads'])}, county {len(out['county'])}, {os.path.getsize(path)/1e6:.2f} MB", flush=True)


if __name__ == "__main__":
    for rid, reg in REGIONS.items():
        if len(sys.argv) > 1 and rid not in sys.argv[1:]:
            continue
        build(rid, reg, local=True)
