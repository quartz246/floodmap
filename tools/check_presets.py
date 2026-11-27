"""For each demo preset: FEMA zone, BFE, ground (pack grid) and BFE-ground depth. Also lists candidate
points inside AE zones (polygon representative points) with their depth, to pick honest demo spots."""
import json, os, sys
import numpy as np
from shapely.geometry import Polygon, Point
sys.path.insert(0, os.path.dirname(__file__))
from regions import REGIONS, PRESETS
from fetch_elev import sample
PACK = os.path.join(os.path.dirname(__file__), "..", "ios", "FloodMap", "Resources", "pack")
def load(rid):
    z = json.load(open(f"{PACK}/zones_{rid}.json"))
    h = json.load(open(f"{PACK}/elev_{rid}.json"))
    a = np.fromfile(f"{PACK}/elev_{rid}.bin", dtype="<i2").reshape(h["h"], h["w"]).astype(float) * 0.1
    polys = [(Polygon(f["r"][0], f["r"][1:]), f) for f in z["zones"]]
    return polys, a, h
cache = {rid: load(rid) for rid in REGIONS}
def at(rid, lon, lat):
    polys, a, h = cache[rid]
    p = Point(lon, lat)
    hits = [f for g, f in polys if g.contains(p)]
    g = sample(a, h, lon, lat)
    return hits, g
for p in PRESETS:
    hits, g = at(p["region"], p["lon"], p["lat"])
    f = hits[0] if hits else None
    b = f and f["b"]
    print(f"{p['id']:13s} zone={f and f['z']} sub={f and f['s'][:30]!r} bfe={b} ground={g:.1f} depth={(b - g) if b else None}")
if len(sys.argv) > 1:
    rid = sys.argv[1]
    polys, a, h = cache[rid]
    for g, f in polys:
        if f["b"] and f["z"] in ("AE", "VE"):
            pt = g.representative_point()
            gr = sample(a, h, pt.x, pt.y)
            print(f"  {f['z']} bfe={f['b']} {f['v']} ground={gr:.1f} depth={f['b']-gr:.1f} at {pt.y:.5f},{pt.x:.5f} area={g.area*1e6:.1f}")

def bfe_interp(rid, lon, lat):
    """Riverine AE zones carry no STATIC_BFE; FEMA's BFE lines (layer 16) are interpolated by distance
    between the two nearest lines with different elevations (same rule the app uses)."""
    from shapely.geometry import LineString
    lines = json.load(open(f"{PACK}/bfe_{rid}.json"))["lines"]
    p = Point(lon, lat)
    ds = sorted(((LineString(l["c"]).distance(p), l["e"]) for l in lines))
    if not ds: return None
    d1, e1 = ds[0]
    for d2, e2 in ds[1:]:
        if d2 > 800 or abs(e2 - e1) > 3:
            break
        if e2 != e1:
            return e1 + (e2 - e1) * d1 / (d1 + d2), (d1, e1, d2, e2)
    return e1, (d1, e1, None, None)
