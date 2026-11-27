"""Bundle a county pack into the app as a built-in demo region (works offline from first launch).

Usage: bundle_county_region.py 36061 manhattan "Manhattan, NY"
Copies from data/packs/<fips>/v<latest>/ into ios/FloodMap/Resources/pack (and basemap):
  zones/bfe/elev/outline  renamed to <region> (the app loads zones_<region>.json for a built-in region)
  county_c<fips>.json      county polygon (Counties.at uses it where county boxes overlap)
  inund_c<fips>*           inundation library (edges + PNG overlays)
  basemap_c<fips>.pmtiles  offline street map
Merges the pack's gauges into gauges.json (regions[<region>]) and its shelters inside the county box (+0.01 deg)
into shelters.json (region = <region>); run annotate_shelters.py afterwards for the flood fields.
Road graph + search: tools/bundle_roads.py. Region entry: regions.py. Manifest: make_manifest.py."""
import json, os, sys, glob, shutil

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
PACK = os.path.join(ROOT, "ios", "FloodMap", "Resources", "pack")
BASE = os.path.join(ROOT, "ios", "FloodMap", "Resources", "basemap")

fips, region, name = sys.argv[1], sys.argv[2], sys.argv[3]
src = sorted(glob.glob(f"{ROOT}/data/packs/{fips}/v*/manifest.json"))[-1]
d = os.path.dirname(src); m = json.load(open(src)); rid = m["rid"]
for kind in ("zones", "bfe", "outline"):
    j = json.load(open(f"{d}/{kind}_{rid}.json"))
    if "region" in j: j["region"] = region
    if "name" in j: j["name"] = name
    json.dump(j, open(f"{PACK}/{kind}_{region}.json", "w"), separators=(",", ":"))
shutil.copy(f"{d}/elev_{rid}.bin", f"{PACK}/elev_{region}.bin")
e = json.load(open(f"{d}/elev_{rid}.json")); e["region"] = region
json.dump(e, open(f"{PACK}/elev_{region}.json", "w"), separators=(",", ":"))
shutil.copy(f"{d}/county_{rid}.json", PACK)
n_inund = 0
for f in glob.glob(f"{d}/inund_{rid}*"):
    shutil.copy(f, PACK); n_inund += 1
bm = f"{ROOT}/data/basemap/basemap_{rid}.pmtiles"
if os.path.exists(bm): shutil.copy(bm, BASE)

# gauges: add the pack's gauges under regions[region]
g = json.load(open(f"{PACK}/gauges.json")); pg = json.load(open(f"{d}/gauges_{rid}.json"))
lids = sorted(pg["gauges"])
g["regions"][region] = lids
for lid, v in pg["gauges"].items(): g["gauges"].setdefault(lid, v)
json.dump(g, open(f"{PACK}/gauges.json", "w"), separators=(",", ":"))

# shelters inside the county box (+0.01 deg), tagged with the region
w, s_, e_, n = m["bbox"]
sh = json.load(open(f"{PACK}/shelters.json")); ps = json.load(open(f"{d}/shelters_{rid}.json"))
have = {x["id"] for x in sh["shelters"]}
add = [dict(x, region=region) for x in ps["shelters"]
       if x["id"] not in have and w - 0.01 <= x["lon"] <= e_ + 0.01 and s_ - 0.01 <= x["lat"] <= n + 0.01]
sh["shelters"] += add
json.dump(sh, open(f"{PACK}/shelters.json", "w"), separators=(",", ":"))
print(f"{fips} -> {region}: zones/bfe/elev/outline/county, {n_inund} inundation files, basemap={os.path.exists(bm)}, "
      f"gauges {lids}, +{len(add)} shelters (bundle now {len(sh['shelters'])})")
