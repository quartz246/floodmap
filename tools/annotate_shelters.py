"""Flood-check every shelter in the packs: FEMA zone (point in polygon), USGS EPQS 1 m ground, BFE and
100-year depth. Adds to each shelter record (see docs/PACK_FORMAT.md):
  fld_zone  FEMA FLD_ZONE at the site ("AE", "X", ...) or null when no zone data covers it (not checked)
  zone_sub  ZONE_SUBTY ("FLOODWAY", "0.2 PCT ANNUAL CHANCE FLOOD HAZARD", ...)
  zone_risk floodway | high | high_coastal | moderate | minimal | ...  (same classes as zones_*.json "k")
  ground_1m ground ft NAVD88 from EPQS (1 m lidar) at build time
  bfe       base flood elevation ft NAVD88 (static, or interpolated between BFE lines) when in A/V zones
  depth100  bfe - ground_1m (ft), when both exist
Files: ios/.../pack/shelters.json (bundled regions) and data/packs/<fips>/v<n>/shelters_c<fips>.json.
"""
import json, os, sys, glob, datetime
from concurrent.futures import ThreadPoolExecutor
import requests
from shapely.geometry import Point, Polygon, LineString
from shapely.strtree import STRtree
sys.path.insert(0, os.path.dirname(__file__))
from regions import UA
ROOT = os.path.join(os.path.dirname(__file__), "..")
PACK = os.path.join(ROOT, "ios", "FloodMap", "Resources", "pack")
ORDER = {"water": 0, "minimal": 1, "undetermined": 2, "moderate": 3, "high": 4, "floodway": 5, "high_coastal": 6}
_cache = {}


def epqs(lon, lat):
    k = (round(lon, 6), round(lat, 6))
    if k in _cache: return _cache[k]
    for _ in range(4):
        try:
            v = float(requests.get("https://epqs.nationalmap.gov/v1/json", params={"x": lon, "y": lat, "units": "Feet", "wkid": 4326}, headers=UA, timeout=60).json()["value"])
            if v > -1000: _cache[k] = round(v, 2); return _cache[k]
        except Exception: pass
    _cache[k] = None
    return None


class ZoneIndex:
    def __init__(self, zone_files, bfe_files):
        self.polys, self.meta = [], []
        for zf in zone_files:
            for z in json.load(open(zf))["zones"]:
                try:
                    self.polys.append(Polygon(z["r"][0], z["r"][1:]).buffer(0)); self.meta.append(z)
                except Exception: pass
        self.tree = STRtree(self.polys)
        self.lines = [l for bf in bfe_files for l in json.load(open(bf))["lines"]]
        self.ltree = STRtree([LineString(l["c"]) for l in self.lines]) if self.lines else None

    def at(self, lon, lat):
        p = Point(lon, lat)
        hits = [self.meta[i] for i in self.tree.query(p) if self.polys[i].contains(p)]
        return max(hits, key=lambda z: ORDER.get(z["k"], 0)) if hits else None

    def bfe(self, lon, lat, z):
        if z is None or not z["z"].upper().startswith(("A", "V")): return None
        if z.get("b") is not None: return z["b"]
        if not self.ltree: return None
        p = Point(lon, lat)
        idx = self.ltree.query(p.buffer(0.02))
        ds = sorted((LineString(self.lines[i]["c"]).distance(p) * 100000, self.lines[i]["e"]) for i in idx)
        if not ds or ds[0][0] > 1500: return None
        d1, e1 = ds[0]
        for d2, e2 in ds[1:]:
            if d2 > 800 or abs(e2 - e1) > 3: break
            if e2 != e1: return round(e1 + (e2 - e1) * d1 / (d1 + d2), 2)
        return e1


def annotate(path, index, cover):
    d = json.load(open(path))
    sh = d["shelters"]
    todo = [s for s in sh if cover(s["lon"], s["lat"])]
    with ThreadPoolExecutor(8) as ex:
        grounds = list(ex.map(lambda s: epqs(s["lon"], s["lat"]), todo))
    n_in = 0
    for s in sh:
        for k in ("fld_zone", "zone_sub", "zone_risk", "ground_1m", "bfe", "depth100"): s[k] = None
    for s, g in zip(todo, grounds):
        z = index.at(s["lon"], s["lat"])
        s["ground_1m"] = g
        if z:
            s["fld_zone"], s["zone_sub"], s["zone_risk"] = z["z"], z["s"] or "", z["k"]
            b = index.bfe(s["lon"], s["lat"], z)
            s["bfe"] = b
            if b is not None and g is not None: s["depth100"] = round(b - g, 2)
            if z["k"] in ("high", "floodway", "high_coastal"): n_in += 1
    d["flood_checked"] = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    json.dump(d, open(path, "w"), separators=(",", ":"))
    print(f"{os.path.basename(path)}: {len(todo)}/{len(sh)} shelters inside zone coverage checked, {n_in} in a high-risk zone (A/AE/AO/VE/floodway)")


if __name__ == "__main__":
    regions = json.load(open(f"{PACK}/manifest.json"))["regions"]
    county = [(json.load(open(m)), os.path.dirname(m)) for m in sorted(glob.glob(f"{ROOT}/data/packs/*/v*/manifest.json"))]
    # bundled list: demo-region zones plus every county pack's zones (whole counties)
    idx = ZoneIndex([f"{PACK}/zones_{r['id']}.json" for r in regions] + [f"{d}/zones_{m['rid']}.json" for m, d in county],
                    [f"{PACK}/bfe_{r['id']}.json" for r in regions] + [f"{d}/bfe_{m['rid']}.json" for m, d in county])
    boxes = [r["bbox"] for r in regions] + [m["bbox"] for m, _ in county]
    def covered(lon, lat): return any(b[0] <= lon <= b[2] and b[1] <= lat <= b[3] for b in boxes)
    annotate(f"{PACK}/shelters.json", idx, covered)
    for man in sorted(glob.glob(f"{ROOT}/data/packs/*/v*/manifest.json")):
        m = json.load(open(man)); dd = os.path.dirname(man); rid = m["rid"]; b = m["bbox"]
        ci = ZoneIndex([f"{dd}/zones_{rid}.json"], [f"{dd}/bfe_{rid}.json"])
        annotate(f"{dd}/shelters_{rid}.json", ci, lambda lon, lat, b=b: b[0] <= lon <= b[2] and b[1] <= lat <= b[3])
