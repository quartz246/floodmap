"""pack/manifest.json: regions, demo presets, every file's source + fetch time + size (the app shows these ages)."""
import json, os, sys, glob
sys.path.insert(0, os.path.dirname(__file__))
from regions import REGIONS, PRESETS
PACK = os.path.join(os.path.dirname(__file__), "..", "ios", "FloodMap", "Resources", "pack")
places = {p["id"]: p for p in json.load(open(f"{PACK}/places.json"))["places"]}
files = {}
for f in sorted(glob.glob(f"{PACK}/*.json")):
    n = os.path.basename(f)
    if n == "manifest.json": continue
    d = json.load(open(f))
    files[n] = {"fetched": d.get("fetched"), "source": d.get("source"), "bytes": os.path.getsize(f)}
for f in sorted(glob.glob(f"{PACK}/*.bin")):
    files[os.path.basename(f)] = {"bytes": os.path.getsize(f)}
m = {"version": 1, "regions": [{"id": k, **v} for k, v in REGIONS.items()],
     "presets": [{**p, "zone": places.get(p["id"], {}).get("zone"), "county": places.get(p["id"], {}).get("county")} for p in PRESETS],
     "files": files, "total_mb": round(sum(v["bytes"] for v in files.values()) / 1e6, 2)}
json.dump(m, open(f"{PACK}/manifest.json", "w"), indent=1)
print("manifest:", len(files), "files,", m["total_mb"], "MB")
