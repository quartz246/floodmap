"""Measure the offline grid's error against live USGS EPQS (1 m 3DEP) at random points per region.
Writes pack/elev_check.json so the app can state the measured grid error."""
import json, os, sys, random, datetime
from concurrent.futures import ThreadPoolExecutor
import numpy as np, requests
sys.path.insert(0, os.path.dirname(__file__))
from regions import REGIONS, UA
from fetch_elev import sample, PACK
random.seed(7)
out = {"fetched": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"), "regions": {}}
def epqs(pt):
    for _ in range(4):
        try:
            r = requests.get("https://epqs.nationalmap.gov/v1/json", params={"x": pt[0], "y": pt[1], "units": "Feet", "wkid": 4326}, headers=UA, timeout=60)
            v = float(r.json()["value"])
            if v > -1000: return v
        except Exception: pass
    return None
for rid, reg in REGIONS.items():
    h = json.load(open(f"{PACK}/elev_{rid}.json"))
    a = np.fromfile(f"{PACK}/elev_{rid}.bin", dtype="<i2").reshape(h["h"], h["w"]).astype(float) * 0.1
    w, s, e, n = reg["bbox"]
    pts = [(random.uniform(w, e), random.uniform(s, n)) for _ in range(40)]
    with ThreadPoolExecutor(8) as ex: vals = list(ex.map(epqs, pts))
    d = [sample(a, h, x, y) - v for (x, y), v in zip(pts, vals) if v is not None]
    d = np.abs(np.array(d))
    out["regions"][rid] = {"n": int(len(d)), "median_abs_ft": round(float(np.median(d)), 1), "p90_abs_ft": round(float(np.percentile(d, 90)), 1)}
    print(rid, out["regions"][rid], flush=True)
json.dump(out, open(f"{PACK}/elev_check.json", "w"), indent=1)
