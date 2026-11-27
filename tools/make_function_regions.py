"""functions/src/regions.json from the built county packs: bbox, NWPS gauges, CO-OPS tide stations."""
import json, os, glob
ROOT = os.path.join(os.path.dirname(__file__), "..")
TIDES = {"42101": ["8545240"], "34017": ["8518750"], "34009": ["8534720", "8536110"], "34035": []}
out = []
for man in sorted(glob.glob(f"{ROOT}/data/packs/*/v*/manifest.json")):
    m = json.load(open(man))
    d = os.path.dirname(man)
    g = json.load(open(os.path.join(d, f"gauges_{m['rid']}.json")))
    out.append({"fips": m["fips"], "name": m["name"], "state": m["name"][-2:], "bbox": m["bbox"],
                "gauges": sorted(g["gauges"].keys()), "tides": TIDES.get(m["fips"], [])})
json.dump(out, open(f"{ROOT}/functions/src/regions.json", "w"), indent=1)
print([(r["fips"], len(r["gauges"]), r["tides"]) for r in out])
