"""Stage county packs for Firebase Hosting (free Spark plan): hosting/packs/<fips>/v<n>/* plus a static
hosting/packs/manifest.json (version, files, sizes, sha256). The app's pack manager reads that manifest.
Address indexes over 100k entries are left out (Philadelphia: 503k addresses, 25.7 MB) to save transfer.
Deploy: firebase deploy --only hosting --project floodmap-ig67b1"""
import json, os, glob, shutil, hashlib, datetime
ROOT = os.path.join(os.path.dirname(__file__), "..")
OUT = os.path.join(ROOT, "hosting", "packs")
shutil.rmtree(OUT, ignore_errors=True); os.makedirs(OUT)
def sha(p): return hashlib.sha256(open(p, "rb").read()).hexdigest()
packs = {}
for man in sorted(glob.glob(f"{ROOT}/data/packs/*/v*/manifest.json")):
    m = json.load(open(man)); src = os.path.dirname(man); rid = m["rid"]
    base = f"packs/{m['fips']}/v{m['version']}/"
    dst = os.path.join(ROOT, "hosting", base); os.makedirs(dst)
    files = {}
    for f in m["files"]:
        p = os.path.join(dst, f)
        if f.startswith("search_"):
            s = json.load(open(os.path.join(src, f)))
            if len(s["addresses"]) > 100_000: s["addresses_omitted"] = len(s["addresses"]); s["addresses"] = []
            json.dump(s, open(p, "w"), separators=(",", ":"))
        else:
            shutil.copy(os.path.join(src, f), p)
        files[f] = {"bytes": os.path.getsize(p), "sha256": sha(p)}
    entry = {k: m[k] for k in ("fips", "rid", "name", "bbox", "version", "built_at", "attribution") if k in m}
    entry.update(files=files, total_bytes=sum(v["bytes"] for v in files.values()), base=base)
    json.dump(entry, open(os.path.join(dst, "manifest.json"), "w"), indent=1)
    packs[m["fips"]] = entry
    print(f"{m['fips']} {m['name']}: {len(files)} files {entry['total_bytes']/1e6:.2f} MB -> /{base}")
json.dump({"updated": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"), "packs": packs},
          open(os.path.join(OUT, "manifest.json"), "w"), indent=1)
print("total", round(sum(p["total_bytes"] for p in packs.values()) / 1e6, 2), "MB")
