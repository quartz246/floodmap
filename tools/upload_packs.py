"""Upload built county packs to Cloud Storage (gs://<bucket>/packs/<fips>/v<n>/...).

Credentials: Application Default Credentials of the person running it, from
    gcloud auth application-default login
No service-account key is created or used. The manifest.json is uploaded last; the packIndex Cloud
Function then mirrors it into Firestore packs/{fips}, which is what the app reads.

Usage: .venv/bin/pip install google-cloud-storage; .venv/bin/python tools/upload_packs.py [fips ...] [--bucket floodmap-ig67b1.firebasestorage.app]
"""
import os, sys, glob, json, gzip, argparse
ROOT = os.path.join(os.path.dirname(__file__), "..")

ap = argparse.ArgumentParser()
ap.add_argument("fips", nargs="*")
ap.add_argument("--bucket", default="floodmap-ig67b1.firebasestorage.app")
ap.add_argument("--dry-run", action="store_true")
a = ap.parse_args()

if not a.dry_run:
    from google.cloud import storage  # needs ADC: gcloud auth application-default login
    bucket = storage.Client(project="floodmap-ig67b1").bucket(a.bucket)
for man in sorted(glob.glob(f"{ROOT}/data/packs/*/v*/manifest.json")):
    m = json.load(open(man))
    if a.fips and m["fips"] not in a.fips:
        continue
    d = os.path.dirname(man)
    prefix = f"packs/{m['fips']}/v{m['version']}/"
    for f in list(m["files"]) + ["manifest.json"]:   # manifest last: it triggers packIndex
        p = os.path.join(d, f)
        ctype = "application/json" if f.endswith(".json") else "application/octet-stream"
        print(f"{'(dry) ' if a.dry_run else ''}upload {prefix}{f} {os.path.getsize(p)/1e3:.0f} KB")
        if not a.dry_run:
            blob = bucket.blob(prefix + f)
            blob.content_encoding = "gzip"        # served compressed; the SDK download inflates it
            blob.cache_control = "public, max-age=86400"
            blob.upload_from_string(gzip.compress(open(p, "rb").read()), content_type=ctype)
