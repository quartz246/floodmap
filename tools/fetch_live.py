"""Bake a snapshot of the live NOAA/FEMA feeds into the offline pack. The app refreshes the same feeds
when online; this snapshot is what it shows (with its age) when the phone has no signal.

Writes into ios/FloodMap/Resources/pack/:
  alerts.json    NWS active alerts for NJ + PA (api.weather.gov)
  places.json    demo presets with their NWS county + forecast zone codes (api.weather.gov/points)
  gauges.json    NOAA NWPS river/tidal gauges per region: flood stages, impacts, crests, observed + forecast
  tides.json     NOAA CO-OPS tide stations: water level + predictions in NAVD88, flood thresholds
  shelters.json  FEMA ESF#6 Shelter System (formerly NSS): designated facilities + which are open now
"""
import json, os, sys, time, datetime
from concurrent.futures import ThreadPoolExecutor
import requests

sys.path.insert(0, os.path.dirname(__file__))
from regions import REGIONS, PRESETS, UA

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
PACK = os.path.join(ROOT, "ios", "FloodMap", "Resources", "pack")
RAW = os.path.join(ROOT, "data", "raw")
NOW = lambda: datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")


def get(url, params=None, tries=5, **kw):
    for i in range(tries):
        try:
            r = requests.get(url, params=params, headers={**UA, "Accept": "application/geo+json, application/json"}, timeout=90, **kw)
            if r.status_code == 200:
                return r.json()
            print(f"  http {r.status_code} {url}", flush=True)
            if r.status_code == 404:
                return None
        except Exception as e:
            print(f"  {e} {url}", flush=True)
        time.sleep(2 * (i + 1))
    return None


def expand(b, d):
    return (b[0] - d, b[1] - d, b[2] + d, b[3] + d)


# ---------- NWS alerts ----------
def alerts():
    out = {"fetched": NOW(), "source": "NWS api.weather.gov/alerts/active?area=NJ,PA", "alerts": []}
    seen = set()
    for area in ("NJ", "PA"):
        d = get("https://api.weather.gov/alerts/active", {"area": area})
        json.dump(d, open(os.path.join(RAW, f"alerts_{area}.json"), "w"))
        for f in d["features"]:
            p = f["properties"]
            if p["id"] in seen:
                continue
            seen.add(p["id"])
            out["alerts"].append({
                "id": p["id"], "event": p["event"], "severity": p.get("severity"), "urgency": p.get("urgency"),
                "headline": p.get("headline") or "", "area": p.get("areaDesc") or "",
                "ugc": (p.get("geocode") or {}).get("UGC", []), "sent": p.get("sent"), "effective": p.get("effective"),
                "onset": p.get("onset"), "expires": p.get("expires"), "ends": p.get("ends"),
                "sender": p.get("senderName") or "", "description": (p.get("description") or "")[:2500],
                "instruction": (p.get("instruction") or "")[:1200],
            })
    print(f"alerts: {len(out['alerts'])} (fetched {out['fetched']})")
    for a in out["alerts"]:
        print(f"  {a['event']} | {a['sent']} -> {a['ends'] or a['expires']} | {a['area'][:90]}")
    return out


def places():
    out = []
    for p in PRESETS:
        d = get(f"https://api.weather.gov/points/{p['lat']:.4f},{p['lon']:.4f}")
        pr = (d or {}).get("properties", {})
        z = (pr.get("forecastZone") or "").rsplit("/", 1)[-1]
        c = (pr.get("county") or "").rsplit("/", 1)[-1]
        rl = pr.get("relativeLocation", {}).get("properties", {})
        out.append({**p, "zone": z, "county": c, "city": rl.get("city"), "state": rl.get("state")})
        print(f"  place {p['id']}: zone {z} county {c}")
    return {"fetched": NOW(), "source": "NWS api.weather.gov/points", "places": out}


# ---------- NWPS gauges ----------
NGVD_CACHE = {}


def ngvd_to_navd(lon, lat):
    """VDatum offset (ft) to add to an NGVD29 height to get NAVD88."""
    d = get("https://vdatum.noaa.gov/vdatumweb/api/convert", {
        "s_x": lon, "s_y": lat, "s_z": 0, "s_h_frame": "NAD27", "t_h_frame": "NAD83_2011", "s_v_frame": "NGVD29",
        "t_v_frame": "NAVD88", "region": "contiguous", "s_v_unit": "us_ft", "t_v_unit": "us_ft"}, tries=3)
    try:
        return round(float(d["t_z"]), 2)
    except Exception:
        return None


def cat(v):
    return None if v is None or v <= -999 else v


def gauge(lid):
    m = get(f"https://api.water.noaa.gov/nwps/v1/gauges/{lid}")
    sf = get(f"https://api.water.noaa.gov/nwps/v1/gauges/{lid}/stageflow")
    if not m:
        return None
    fl = m.get("flood") or {}
    cats = {k: cat((fl.get("categories") or {}).get(k, {}).get("stage")) for k in ("action", "minor", "moderate", "major")}
    datums = {(v.get("abbrev") or "").rstrip("*"): v.get("value") for v in ((m.get("datums") or {}).get("vertical") or {}).get("value") or []}
    # Gauge stage -> NAVD88 feet. Tidal gauges list NAVD88 relative to MLLW stage (stage + value);
    # river gauges list the gauge zero in NGVD29 (stage + zero, then VDatum to NAVD88).
    navd, how = None, ""
    if "MLLW" in datums and datums.get("NAVD88") not in (None, 0):
        navd, how = datums["NAVD88"], "NWPS datum table (MLLW stage + NAVD88 offset)"
    elif datums.get("NGVD29"):
        off = ngvd_to_navd(m["longitude"], m["latitude"])
        if off is not None:
            navd, how = round(datums["NGVD29"] + off, 2), f"gauge zero {datums['NGVD29']} ft NGVD29, VDatum {off:+.2f} ft to NAVD88"
    elif datums.get("NAVD88") not in (None, 0):
        navd, how = datums["NAVD88"], "gauge zero in NAVD88"

    def series(k, every):
        x = (sf or {}).get(k) or {}
        data = [d for d in x.get("data") or [] if d.get("primary") is not None and d["primary"] > -999]
        if k == "observed":
            data = data[-every * 48:][::every] + data[-1:]  # last ~48 h, thinned, keep the latest point
        return {"issued": x.get("issuedTime"), "data": [[d["validTime"], round(d["primary"], 2)] for d in data]}

    obs, fc = series("observed", 4), series("forecast", 1)
    crest = None
    if fc["data"]:
        t, v = max(fc["data"], key=lambda d: d[1])
        crest = {"time": t, "stage": v}
    return {
        "lid": lid, "name": m["name"], "lat": m["latitude"], "lon": m["longitude"], "wfo": (m.get("wfo") or {}).get("abbreviation"),
        "unit": fl.get("stageUnits") or "ft", "categories": cats, "navd88_offset": navd, "datum_method": how,
        "tidal": "MLLW" in datums,
        "impacts": [{"stage": i["stage"], "text": i["statement"]} for i in (fl.get("impacts") or [])][:12],
        "crests": [{"time": c["occurredTime"], "stage": c["stage"]} for c in ((fl.get("crests") or {}).get("historic") or [])][:5],
        "observed": obs, "forecast": fc, "forecast_crest": crest,
        "obs_category": (m.get("status") or {}).get("observed", {}).get("floodCategory"),
        "fcst_category": (m.get("status") or {}).get("forecast", {}).get("floodCategory"),
    }


def gauges():
    out = {"fetched": NOW(), "source": "NOAA National Water Prediction Service api.water.noaa.gov/nwps/v1", "regions": {}, "gauges": {}}
    for rid, reg in REGIONS.items():
        b = expand(reg["bbox"], 0.04 if rid != "oceancity" else 0.12)
        d = get("https://api.water.noaa.gov/nwps/v1/gauges", {"bbox.xmin": b[0], "bbox.ymin": b[1], "bbox.xmax": b[2], "bbox.ymax": b[3], "srid": "EPSG_4326"})
        lids = [g["lid"] for g in (d or {}).get("gauges", [])]
        out["regions"][rid] = lids
        with ThreadPoolExecutor(6) as ex:
            for g in ex.map(gauge, [l for l in lids if l not in out["gauges"]]):
                if g:
                    out["gauges"][g["lid"]] = g
        print(f"gauges {rid}: {lids}")
    for g in out["gauges"].values():
        o = g["observed"]["data"][-1] if g["observed"]["data"] else None
        print(f"  {g['lid']} {g['name'][:40]:40s} obs {o} cats {g['categories']} crest {g['forecast_crest']} navd {g['navd88_offset']} [{g['fcst_category']}]")
    return out


# ---------- CO-OPS tides ----------
TIDES = {
    "8545240": ("Philadelphia, PA", ["philadelphia"]),
    "8518750": ("The Battery, NY", ["hoboken"]),
    "8531680": ("Sandy Hook, NJ", []),
    "8534720": ("Atlantic City, NJ", ["oceancity"]),
}
CO = "https://api.tidesandcurrents.noaa.gov/api/prod/datagetter"
MD = "https://api.tidesandcurrents.noaa.gov/mdapi/prod/webapi/stations"


def tides():
    out = {"fetched": NOW(), "source": "NOAA CO-OPS Tides & Currents api.tidesandcurrents.noaa.gov", "stations": []}
    now = datetime.datetime.now(datetime.timezone.utc)
    beg = (now - datetime.timedelta(hours=36)).strftime("%Y%m%d %H:%M")
    end = (now + datetime.timedelta(hours=48)).strftime("%Y%m%d %H:%M")
    for sid, (name, regions) in TIDES.items():
        base = {"station": sid, "datum": "NAVD", "units": "english", "time_zone": "gmt", "format": "json", "application": "floodmap-demo"}
        wl = get(CO, {**base, "product": "water_level", "begin_date": beg, "end_date": now.strftime("%Y%m%d %H:%M")}) or {}
        hilo = get(CO, {**base, "product": "predictions", "interval": "hilo", "begin_date": beg, "end_date": end}) or {}
        meta = get(f"{MD}/{sid}.json") or {}
        st = (meta.get("stations") or [{}])[0]
        dat = get(f"{MD}/{sid}/datums.json") or {}
        fl = get(f"{MD}/{sid}/floodlevels.json") or {}
        dm = {d["name"]: d["value"] for d in dat.get("datums", []) if d.get("value") is not None}
        navd_stnd = dm.get("NAVD88")
        thr = {}
        if navd_stnd is not None:
            for k in ("nos_minor", "nos_moderate", "nos_major", "nws_minor", "nws_moderate", "nws_major"):
                if fl.get(k) is not None:
                    thr[k] = round(fl[k] - navd_stnd, 2)
        obs = [[d["t"], float(d["v"])] for d in wl.get("data", []) if d.get("v") not in (None, "")]
        obs = obs[::10] + obs[-1:]  # hourly-ish
        preds = [[d["t"], float(d["v"]), d.get("type")] for d in hilo.get("predictions", [])]
        out["stations"].append({"id": sid, "name": name, "regions": regions, "lat": float(st.get("lat") or 0), "lon": float(st.get("lng") or 0),
                                "datum": "NAVD88", "thresholds_navd88": thr, "mhhw_navd88": round(dm["MHHW"] - navd_stnd, 2) if navd_stnd is not None and "MHHW" in dm else None,
                                "observed": obs, "hilo": preds,
                                "error": (wl.get("error") or {}).get("message")})
        last = obs[-1] if obs else None
        print(f"  tide {sid} {name}: last {last} GMT ft NAVD88; thresholds {thr}; {len(preds)} hi/lo")
    return out


# ---------- FEMA shelters ----------
NSS = "https://gis.fema.gov/arcgis/rest/services/NSS/FEMA_NSS/MapServer"
SHELTER_FIELDS = ["shelter_id", "shelter_name", "address_1", "city", "state", "zip", "evacuation_capacity", "ada_compliant",
                  "wheelchair_accessible", "pet_accommodations_code", "generator_onsite", "in_100_yr_floodplain",
                  "in_500_yr_floodplain", "in_surge_slosh_area", "shelter_status_code", "facility_usage_code", "latitude", "longitude",
                  "org_organization_name"]  # never the point-of-contact names, phones or emails


def shelters():
    out = {"fetched": NOW(), "source": "FEMA ESF#6 Shelter System (formerly National Shelter System), gis.fema.gov NSS/FEMA_NSS layers 0 (open) + 5 (all locations)",
           "shelters": [], "open_now": 0}
    seen = set()
    for rid, reg in REGIONS.items():
        b = expand(reg["bbox"], 0.12)
        for layer, is_open in ((0, True), (5, False)):
            offset = 0
            while True:
                d = get(f"{NSS}/{layer}/query", {"where": "1=1", "geometry": ",".join(map(str, b)), "geometryType": "esriGeometryEnvelope",
                                                 "inSR": 4326, "outFields": ",".join(SHELTER_FIELDS if layer == 5 else ["*"]), "returnGeometry": "true",
                                                 "outSR": 4326, "f": "json", "resultOffset": offset, "resultRecordCount": 1000})
                fs = (d or {}).get("features", [])
                for f in fs:
                    a = {k.lower(): v for k, v in f["attributes"].items()}
                    sid = a.get("shelter_id")
                    g = f.get("geometry") or {}
                    lon, lat = g.get("x") or a.get("longitude"), g.get("y") or a.get("latitude")
                    if sid in seen or lon is None or lat is None:
                        if is_open and sid in seen:
                            for s in out["shelters"]:
                                if s["id"] == sid: s["open"] = True
                        continue
                    seen.add(sid)
                    out["shelters"].append({
                        "id": sid, "name": (a.get("shelter_name") or "").strip(), "address": (a.get("address_1") or a.get("address") or "").strip(),
                        "city": (a.get("city") or "").strip(), "state": a.get("state"), "zip": a.get("zip"),
                        "lat": round(lat, 6), "lon": round(lon, 6), "open": is_open,
                        "status": a.get("shelter_status_code") or a.get("shelter_status"),
                        "capacity": a.get("evacuation_capacity"), "ada": a.get("ada_compliant"), "wheelchair": a.get("wheelchair_accessible"),
                        "pets": a.get("pet_accommodations_code"), "generator": a.get("generator_onsite"),
                        "fp100": a.get("in_100_yr_floodplain"), "fp500": a.get("in_500_yr_floodplain"), "surge": a.get("in_surge_slosh_area"),
                        "org": (a.get("org_organization_name") or a.get("org_name") or "").strip(), "region": rid,
                    })
                if len(fs) < 1000:
                    break
                offset += len(fs)
    out["open_now"] = sum(1 for s in out["shelters"] if s["open"])
    by = {}
    for s in out["shelters"]:
        by[s["region"]] = by.get(s["region"], 0) + 1
    print(f"shelters: {len(out['shelters'])} designated ({by}), open now: {out['open_now']}")
    return out


if __name__ == "__main__":
    os.makedirs(RAW, exist_ok=True)
    want = sys.argv[1:] or ["alerts", "places", "gauges", "tides", "shelters"]
    for name in want:
        d = globals()[name]()
        json.dump(d, open(os.path.join(PACK, f"{name}.json"), "w"), separators=(",", ":"))
        print(f"wrote {name}.json {os.path.getsize(os.path.join(PACK, name + '.json'))/1e3:.0f} KB", flush=True)
