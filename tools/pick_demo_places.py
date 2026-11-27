"""Pick each demo place as a representative low-lying flood-zone ADDRESS, using USGS EPQS 1 m lidar ground.

For each neighbourhood box: OSM addresses (county pack search index) that fall in a FEMA A/AE/VE zone of the
bundled region are sampled (up to 40, fixed seed), EPQS 1 m ground is queried for each, depth = BFE - ground
(BFE static, or interpolated between FEMA BFE lines as the app does). The address whose depth is the MEDIAN of
the sample is chosen (representative, not the deepest). Writes tools/demo_places.json; regions.py reads it."""
import json, os, sys, random, datetime
from concurrent.futures import ThreadPoolExecutor
import requests
from shapely.geometry import Point, Polygon, LineString
sys.path.insert(0, os.path.dirname(__file__))
from regions import UA
ROOT = os.path.join(os.path.dirname(__file__), "..")
PACK = os.path.join(ROOT, "ios", "FloodMap", "Resources", "pack")
HOODS = [  # id, label, region, county fips, box (w, s, e, n)
    ("manville", "Manville NJ", "manville", "34035", (-74.600, 40.533, -74.578, 40.548)),
    ("hoboken", "Hoboken NJ (west, near Observer Hwy)", "hoboken", "34017", (-74.0405, 40.7355, -74.0300, 40.7470)),
    ("oceancity", "Ocean City NJ (bay side)", "oceancity", "34009", (-74.590, 39.268, -74.570, 39.285)),
    ("eastwick", "Philadelphia Eastwick", "philadelphia", "42101", (-75.250, 39.890, -75.225, 39.910)),
    ("manayunk", "Philadelphia Manayunk (Main St)", "philadelphia", "42101", (-75.230, 40.020, -75.212, 40.030)),
]
def epqs(lon, lat):
    for _ in range(4):
        try:
            v = float(requests.get("https://epqs.nationalmap.gov/v1/json", params={"x": lon, "y": lat, "units": "Feet", "wkid": 4326}, headers=UA, timeout=60).json()["value"])
            if v > -1000: return v
        except Exception: pass
    return None
def bfe_interp(lines, p):
    ds = sorted((LineString(l["c"]).distance(p) * 100000, l["e"]) for l in lines)
    if not ds or ds[0][0] > 1500: return None, None
    d1, e1 = ds[0]
    for d2, e2 in ds[1:]:
        if d2 > 800 or abs(e2 - e1) > 3: break
        if e2 != e1: return e1 + (e2 - e1) * d1 / (d1 + d2), f"interpolated between FEMA BFE lines {e1:.0f} and {e2:.0f} ft"
    return e1, f"nearest FEMA BFE line {e1:.0f} ft"
random.seed(11)
out, now = [], datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
for hid, label, reg, fips, (w, s, e, n) in HOODS:
    zones = json.load(open(f"{PACK}/zones_{reg}.json"))["zones"]
    polys = [(Polygon(z["r"][0], z["r"][1:]), z) for z in zones if z["z"].startswith(("A", "V")) and z["k"] != "floodway"]
    lines = json.load(open(f"{PACK}/bfe_{reg}.json"))["lines"]
    addrs = json.load(open(f"{ROOT}/data/packs/{fips}/v1/search_c{fips}.json"))["addresses"]
    cand = []
    for hn, st, la, lo in addrs:
        if w <= lo <= e and s <= la <= n:
            p = Point(lo, la)
            z = next((z for g, z in polys if g.contains(p)), None)
            if z: cand.append((hn, st, la, lo, z))
    random.shuffle(cand); cand = cand[:40]
    with ThreadPoolExecutor(8) as ex: grounds = list(ex.map(lambda c: epqs(c[3], c[2]), cand))
    rows = []
    for (hn, st, la, lo, z), g in zip(cand, grounds):
        if g is None: continue
        if z.get("b") is not None: b, how = z["b"], f"FEMA BFE {z['b']:.0f} ft for zone {z['z']}"
        else: b, how = bfe_interp(lines, Point(lo, la))
        if b is None: continue
        rows.append((b - g, hn, st, la, lo, z["z"], b, g, how))
    rows.sort()
    depths = [r[0] for r in rows]
    pick = rows[len(rows) // 2]
    d, hn, st, la, lo, zone, b, g, how = pick
    print(f"{hid:10s} {len(cand)} flood-zone addresses sampled, {len(rows)} with BFE; depth min {depths[0]:.1f} median {d:.1f} max {depths[-1]:.1f} ft"
          f" -> {hn} {st}: zone {zone}, 1 m ground {g:.1f} ft, BFE {b:.1f} ft, depth {d:.1f} ft ({how})")
    out.append({"id": hid, "name": f"{label}: {hn} {st}", "region": reg, "lon": lo, "lat": la, "address": f"{hn} {st}",
                "ground_1m": round(g, 2), "ground_at": now, "fema_zone": zone, "bfe": round(b, 2), "sample_n": len(rows),
                "sample_depth_ft": [round(depths[0], 1), round(d, 1), round(depths[-1], 1)]})
json.dump(out, open(os.path.join(os.path.dirname(__file__), "demo_places.json"), "w"), indent=1)
