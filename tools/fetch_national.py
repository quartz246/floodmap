"""National layers for the whole-USA map.

  us_states.json   low-res US state outlines (Census TIGERweb States, generalized) so the US shows offline
  national.json    snapshot of active NWS flood watches/warnings/advisories as polygons (NOAA eventdriven
                   WWA MapServer, zone-based alerts included) + NWPS gauges at action stage or above
                   (NOAA eventdriven riv_gauges MapServer). The app refreshes the same queries when online.
"""
import json, os, sys, datetime, time
import requests
from shapely.geometry import shape
sys.path.insert(0, os.path.dirname(__file__))
from regions import UA

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
PACK = os.path.join(ROOT, "ios", "FloodMap", "Resources", "pack")
NOW = lambda: datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
WWA = "https://mapservices.weather.noaa.gov/eventdriven/rest/services/WWA/watch_warn_adv/MapServer/1/query"
GAU = "https://mapservices.weather.noaa.gov/eventdriven/rest/services/water/riv_gauges/MapServer/0/query"
WWA_Q = {"where": "phenom in ('FL','FA','FF','CF','LS') and sig in ('W','A','Y')", "outFields": "prod_type,phenom,sig,wfo,ends,expiration,issuance",
         "returnGeometry": "true", "outSR": 4326, "maxAllowableOffset": 0.01, "geometryPrecision": 3, "f": "json"}
GAU_Q = {"where": "status in ('action','minor','moderate','major')", "outFields": "gaugelid,status,location,waterbody,state,obstime,observed,units,flood,moderate,major",
         "returnGeometry": "true", "outSR": 4326, "f": "json"}


def get(url, p):
    for i in range(5):
        try:
            t = time.time()
            r = requests.get(url, params=p, headers=UA, timeout=120)
            d = r.json()
            if "features" in d:
                print(f"  {url.split('/services/')[1][:40]}: {len(d['features'])} features, {len(r.content)/1e3:.0f} KB, {time.time()-t:.2f} s")
                return d
        except Exception as e:
            print("  retry", e)
        time.sleep(3)
    raise SystemExit("failed " + url)


def states():
    d = get("https://tigerweb.geo.census.gov/arcgis/rest/services/TIGERweb/State_County/MapServer/0/query",
            {"where": "1=1", "outFields": "STUSAB", "returnGeometry": "true", "outSR": 4326, "maxAllowableOffset": 0.03,
             "geometryPrecision": 3, "f": "json"})
    out = []
    for f in d["features"]:
        for ring in f["geometry"].get("rings", []):
            if len(ring) >= 4:
                out.append([[round(x, 3), round(y, 3)] for x, y in ring])
    j = {"fetched": NOW(), "source": "US Census Bureau TIGERweb States (generalized ~3 km)", "rings": out}
    json.dump(j, open(os.path.join(PACK, "us_states.json"), "w"), separators=(",", ":"))
    print(f"us_states.json: {len(out)} rings, {os.path.getsize(os.path.join(PACK, 'us_states.json'))/1e3:.0f} KB")


def national():
    w = get(WWA, WWA_Q)
    g = get(GAU, GAU_Q)
    alerts = []
    for f in w["features"]:
        a = f["attributes"]
        rings = [[[round(x, 3), round(y, 3)] for x, y in r] for r in (f.get("geometry") or {}).get("rings", []) if len(r) >= 4]
        if rings:
            alerts.append({"event": a["prod_type"], "sig": a["sig"], "wfo": a["wfo"], "ends": a.get("ends") or a.get("expiration"), "issued": a.get("issuance"), "rings": rings})
    gauges = []
    for f in g["features"]:
        a = f["attributes"]
        def num(k):
            try: return float(a.get(k))
            except Exception: return None
        gauges.append({"lid": a["gaugelid"], "status": a["status"], "name": f"{a.get('waterbody') or ''} at {a.get('location') or ''}".strip(),
                       "state": a.get("state"), "obstime": a.get("obstime"), "observed": num("observed"), "units": a.get("units"),
                       "flood": num("flood"), "moderate": num("moderate"), "major": num("major"),
                       "lat": round(f["geometry"]["y"], 5), "lon": round(f["geometry"]["x"], 5)})
    j = {"fetched": NOW(), "source": "NOAA NWS eventdriven map services (WWA watches/warnings/advisories; NWPS river gauges)", "alerts": alerts, "gauges": gauges}
    json.dump(j, open(os.path.join(PACK, "national.json"), "w"), separators=(",", ":"))
    import collections
    print(f"national.json: {len(alerts)} alert polygons {dict(collections.Counter(x['event'] for x in alerts))}; "
          f"{len(gauges)} gauges {dict(collections.Counter(x['status'] for x in gauges))}; {os.path.getsize(os.path.join(PACK, 'national.json'))/1e3:.0f} KB; fetched {j['fetched']}")


if __name__ == "__main__":
    for n in sys.argv[1:] or ["states", "national"]:
        globals()[n]()
