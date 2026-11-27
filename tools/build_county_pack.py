"""Build a per-county offline pack (stage E). Output: data/packs/<fips>/v<version>/

  zones_c<fips>.json, bfe_c<fips>.json   FEMA NFHL flood zones + BFE lines (simplified)
  elev_c<fips>.bin/.json                 USGS 3DEP ground grid (~30 m)
  outline_c<fips>.json                   Census water, primary/secondary roads, county line
  shelters_c<fips>.json                  FEMA ESF#6 designated + open shelters
  gauges_c<fips>.json                    NOAA NWPS gauges (flood stages, impacts, datum)
  roads_c<fips>.bin + roads_c<fips>.json OSM road graph + address/POI index (stage F, tools/build_roads.py)
  manifest.json                          region entry + every file's size and sha256

Usage: build_county_pack.py 34017 [34035 42101 34009] [--version N]
"""
import json, os, sys, hashlib, datetime, argparse, time
import requests
from shapely.geometry import shape, mapping

sys.path.insert(0, os.path.dirname(__file__))
from regions import UA
import fetch_fema, fetch_elev, fetch_outline, fetch_live

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
OUT = os.path.join(ROOT, "data", "packs")
COUNTIES = {"42101": "Philadelphia County, PA", "34017": "Hudson County, NJ", "34009": "Cape May County, NJ", "34035": "Somerset County, NJ", "36061": "New York County, NY"}


def county(fips):
    for i in range(5):
        try:
            d = requests.get("https://tigerweb.geo.census.gov/arcgis/rest/services/TIGERweb/State_County/MapServer/1/query",
                             params={"where": f"GEOID='{fips}'", "outFields": "GEOID,NAME,STATE", "returnGeometry": "true", "outSR": 4326,
                                     "f": "geojson", "maxAllowableOffset": 0.0005}, headers=UA, timeout=60).json()
            g = shape(d["features"][0]["geometry"])
            return g
        except Exception as e:
            print("  county retry", e); time.sleep(3)
    raise SystemExit("county lookup failed")


def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def build(fips, version):
    rid = f"c{fips}"
    name = COUNTIES.get(fips, fips)
    out = os.path.join(OUT, fips, f"v{version}")
    os.makedirs(out, exist_ok=True)
    poly = county(fips)
    b = tuple(round(x, 4) for x in poly.bounds)
    reg = {"name": name, "bbox": b, "state": name[-2:]}
    print(f"== {fips} {name} bbox {b}", flush=True)
    t0 = time.time()
    # FEMA zones + BFE lines
    fetch_fema.PACK = out
    fetch_fema.build(rid, reg)
    # 3DEP grid (30 m)
    fetch_elev.PACK = out
    fetch_elev.RES_M[rid] = 30
    fetch_elev.grid(rid, reg)
    # Census outline: water + primary/secondary roads (local streets come from the OSM graph)
    fetch_outline.PACK = out
    fetch_outline.build(rid, reg, local=False)
    # gauges + shelters for this county
    fetch_live.REGIONS = {rid: reg}
    g = fetch_live.gauges()
    json.dump(g, open(os.path.join(out, f"gauges_{rid}.json"), "w"), separators=(",", ":"))
    s = fetch_live.shelters()
    json.dump(s, open(os.path.join(out, f"shelters_{rid}.json"), "w"), separators=(",", ":"))
    # county polygon (for "which county am I in" offline)
    json.dump({"fips": fips, "name": name, "geometry": mapping(poly.simplify(0.001))}, open(os.path.join(out, f"county_{rid}.json"), "w"), separators=(",", ":"))
    write_manifest(fips, version, name, b, out)
    print(f"== {fips} built in {time.time()-t0:.0f} s", flush=True)


def write_manifest(fips, version, name, bbox, out):
    files = {}
    for f in sorted(os.listdir(out)):
        if f == "manifest.json":
            continue
        p = os.path.join(out, f)
        files[f] = {"bytes": os.path.getsize(p), "sha256": sha(p)}
    m = {"fips": fips, "rid": f"c{fips}", "name": name, "bbox": list(bbox), "version": version,
         "built_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
         "files": files, "total_bytes": sum(v["bytes"] for v in files.values()),
         "attribution": "FEMA NFHL; USGS 3DEP; US Census TIGERweb; NOAA NWPS; FEMA ESF#6 shelters; road graph © OpenStreetMap contributors, ODbL"}
    json.dump(m, open(os.path.join(out, "manifest.json"), "w"), indent=1)
    print(f"  manifest: {len(files)} files, {m['total_bytes']/1e6:.2f} MB")
    return m


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("fips", nargs="*", default=list(COUNTIES))
    ap.add_argument("--version", type=int, default=1)
    ap.add_argument("--manifest-only", action="store_true")
    a = ap.parse_args()
    for f in a.fips:
        if a.manifest_only:
            out = os.path.join(OUT, f, f"v{a.version}")
            m = json.load(open(os.path.join(out, "manifest.json")))
            write_manifest(f, a.version, m["name"], m["bbox"], out)
        else:
            build(f, a.version)
