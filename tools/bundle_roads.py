"""Copy the county road graphs + search indexes into the app bundle (ios/.../pack), so routing works offline
before any pack download (and while Cloud Storage is not live). Search files with more than 100k addresses
ship without addresses (streets + POIs only); the full index stays in the downloadable county pack."""
import json, os, glob, shutil
ROOT = os.path.join(os.path.dirname(__file__), "..")
PACK = os.path.join(ROOT, "ios", "FloodMap", "Resources", "pack")
for man in sorted(glob.glob(f"{ROOT}/data/packs/*/v*/manifest.json")):
    m = json.load(open(man)); d = os.path.dirname(man); rid = m["rid"]
    shutil.copy(os.path.join(d, f"roads_{rid}.bin"), PACK)
    s = json.load(open(os.path.join(d, f"search_{rid}.json")))
    if len(s["addresses"]) > 100_000:
        s["addresses_omitted"] = len(s["addresses"]); s["addresses"] = []
    json.dump(s, open(os.path.join(PACK, f"search_{rid}.json"), "w"), separators=(",", ":"))
    print(rid, os.path.getsize(os.path.join(PACK, f"roads_{rid}.bin")) // 1024, "KB graph,", os.path.getsize(os.path.join(PACK, f"search_{rid}.json")) // 1024, "KB search")
