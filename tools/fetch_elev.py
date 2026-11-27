"""Precompute an offline ground-elevation grid per demo region from USGS 3DEP (the same source EPQS samples).

One exportImage request per region (bilinear-resampled 3DEP DEM, feet are converted from metres).
Writes ios/FloodMap/Resources/pack/elev_<region>.bin (int16 little-endian, tenths of a foot, NAVD88,
row 0 = north edge, -32768 = no data) and elev_<region>.json (grid header).
Then checks the grid against live EPQS point queries at the demo presets and prints the error.
"""
import json, os, sys, time, datetime, io
import numpy as np, requests, tifffile

sys.path.insert(0, os.path.dirname(__file__))
from regions import REGIONS, PRESETS, UA

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
PACK = os.path.join(ROOT, "ios", "FloodMap", "Resources", "pack")
URL = "https://elevation.nationalmap.gov/arcgis/rest/services/3DEPElevation/ImageServer/exportImage"
RES_M = {"philadelphia": 30, "hoboken": 15, "oceancity": 20, "manville": 20}


def grid(rid, reg):
    w_, s_, e_, n_ = reg["bbox"]
    lat0 = (s_ + n_) / 2
    res = RES_M[rid]
    W = int(round((e_ - w_) * 111320 * np.cos(np.radians(lat0)) / res))
    H = int(round((n_ - s_) * 110540 / res))
    p = {"bbox": f"{w_},{s_},{e_},{n_}", "bboxSR": 4326, "imageSR": 4326, "size": f"{W},{H}", "format": "tiff",
         "pixelType": "F32", "interpolation": "RSP_BilinearInterpolation", "f": "image"}
    # ArcGIS widens the extent to keep pixels square in degrees, so ask for JSON first and use the extent
    # the server actually rendered (using the requested bbox shifted the grid by up to 2 km).
    p["f"] = "json"
    for attempt in range(10):
        try:
            j = requests.get(URL, params=p, headers=UA, timeout=180).json()
            r = requests.get(j["href"], headers=UA, timeout=180)
            if r.status_code == 200 and r.content[:2] in (b"II", b"MM"):
                break
            print(f"  {rid} retry {attempt}: http {r.status_code}", flush=True)
        except Exception as e:
            print(f"  {rid} retry {attempt}: {e}", flush=True)
        time.sleep(4)
    else:
        raise SystemExit(f"{rid}: 3DEP failed")
    ex = j["extent"]
    bbox = (ex["xmin"], ex["ymin"], ex["xmax"], ex["ymax"])
    a = tifffile.imread(io.BytesIO(r.content)).astype(np.float64)
    if a.ndim == 3:
        a = a[..., 0]
    assert a.shape == (H, W), (a.shape, H, W)
    bad = ~np.isfinite(a) | (a < -500) | (a > 5000)
    ft = np.round(a * 3.28084 * 10)
    ft[bad] = -32768
    q = ft.astype("<i2")
    fetched = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    q.tofile(os.path.join(PACK, f"elev_{rid}.bin"))
    hdr = {"region": rid, "w": W, "h": H, "bbox": bbox, "res_m": res, "scale": 0.1, "unit": "ft", "datum": "NAVD88",
           "fetched": fetched, "nodata": -32768,
           "source": f"USGS 3D Elevation Program (3DEP) DEM, {URL}, resampled to ~{res} m"}
    json.dump(hdr, open(os.path.join(PACK, f"elev_{rid}.json"), "w"), indent=1)
    good = a[~bad] * 3.28084
    print(f"{rid}: {W}x{H} @ {res} m, {q.nbytes/1e3:.0f} KB, ground {good.min():.1f}..{good.max():.1f} ft, nodata {bad.sum()}", flush=True)
    return a * 3.28084, hdr


def sample(a, hdr, lon, lat):
    w_, s_, e_, n_ = hdr["bbox"]
    fx = (lon - w_) / (e_ - w_) * hdr["w"] - 0.5
    fy = (n_ - lat) / (n_ - s_) * hdr["h"] - 0.5
    x0, y0 = int(np.floor(fx)), int(np.floor(fy))
    tx, ty = fx - x0, fy - y0
    x0, y0 = max(0, min(hdr["w"] - 2, x0)), max(0, min(hdr["h"] - 2, y0))
    v = a[y0:y0 + 2, x0:x0 + 2]
    return (v[0, 0] * (1 - tx) * (1 - ty) + v[0, 1] * tx * (1 - ty) + v[1, 0] * (1 - tx) * ty + v[1, 1] * tx * ty)


if __name__ == "__main__":
    os.makedirs(PACK, exist_ok=True)
    grids = {rid: grid(rid, reg) for rid, reg in REGIONS.items()}
    print("check vs live EPQS (1 m 3DEP point query):")
    for p in PRESETS:
        a, hdr = grids[p["region"]]
        g = sample(a, hdr, p["lon"], p["lat"])
        r = requests.get("https://epqs.nationalmap.gov/v1/json", params={"x": p["lon"], "y": p["lat"], "units": "Feet", "wkid": 4326}, headers=UA, timeout=60)
        e = float(r.json()["value"])
        print(f"  {p['id']:14s} grid {g:7.1f} ft  EPQS {e:7.1f} ft  diff {g - e:+.1f} ft")
