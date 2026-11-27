"""Stage-indexed inundation maps per county pack (docs/PACK_FORMAT.md §13).

Sources (public ArcGIS MapServer exports, no key):
  coastal  NOAA Office for Coastal Management sea level rise / coastal inundation, 1-ft steps above MHHW
           (coast.noaa.gov/arcgis/rest/services/dc_slr/slr_<n>ft, sublayer 1 = connected depth, 0 = low-lying),
           tied to an NWPS tidal gauge whose MHHW stage comes from the NWPS datum table.
  riverine NWS flood inundation libraries per gauge (mapservices.weather.noaa.gov/static/.../NWS_FIM/FIM_<lid>),
           one depth-grid raster per water level (stage or elevation, detected per gauge).

For every road edge of the pack's graph (roads_<rid>.bin) we store the lowest library level at which the edge
is under water (>= 25% of its 10 m samples inside the mask): one byte per edge, 255 = never flooded in the
library, 254 = outside the library's coverage. Plus a small PNG overlay per level for the map.
Output in data/packs/<fips>/v<n>/: inund_<rid>.json, inund_<rid>_<source>.bin, inund_<rid>_<source>_<level>.png
"""
import json, os, sys, io, math, struct, time, glob, re, datetime, argparse
import numpy as np, requests
from PIL import Image
from concurrent.futures import ThreadPoolExecutor
sys.path.insert(0, os.path.dirname(__file__))
from regions import UA

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
SLR = "https://coast.noaa.gov/arcgis/rest/services/dc_slr/slr_{n}ft/MapServer/export"
FIM = "https://mapservices.weather.noaa.gov/static/rest/services/NWS_FIM/FIM_{lid}/MapServer"
R = 6378137.0
BROKEN_SLR = {3}   # dc_slr/slr_3ft returns a solid green image everywhere (2026-11-27)

# county -> sources. Coastal: NWPS tidal gauge (MLLW stage) + levels; riverine: FIM gauges.
PLAN = {
    "34017": {"coastal": {"gauge": "BATN6", "station": "8518750 The Battery", "coops": "8518750", "levels": list(range(1, 11))}},
    "34009": {"coastal": {"gauge": "ONCN4", "station": "Great Egg Harbor Bay at Ocean City", "coops": "8534720", "levels": list(range(1, 11))}},
    "42101": {"coastal": {"gauge": "PHBP1", "station": "8545240 Philadelphia (Delaware River)", "coops": "8545240", "levels": list(range(1, 11))}},
    "34035": {"riverine": ["MNVN4", "BDKN4", "BKWN4", "MILN4"]},
    "36061": {"coastal": {"gauge": "BATN6", "station": "8518750 The Battery", "coops": "8518750", "levels": list(range(1, 11))}},
}


def merc(lon, lat):
    return np.asarray(lon) * math.pi / 180 * R, np.log(np.tan(math.pi / 4 + np.asarray(lat) * math.pi / 360)) * R


def get(url, params, tries=5):
    for i in range(tries):
        try:
            r = requests.get(url, params=params, headers=UA, timeout=180)
            if r.status_code == 200 and r.content[:4] == b"\x89PNG":
                return r.content
            print("   http", r.status_code, r.content[:80], flush=True)
        except Exception as e:
            print("   retry", e, flush=True)
        time.sleep(3 * (i + 1))
    return None


def export_mask(url, layer, bbox, res_m, extra=None, split_green=False):
    """Boolean mask (rows north->south) over bbox (lon/lat) at ~res_m, tiled <= 2048 px, square 3857 pixels.
    split_green: return (connected, low_lying) for the NOAA SLR rasters, where low-lying areas are drawn pure
    green (85,255,0) and connected inundation depth in blues."""
    x0, y0 = merc(bbox[0], bbox[1]); x1, y1 = merc(bbox[2], bbox[3])
    k = math.cos(math.radians((bbox[1] + bbox[3]) / 2))
    px = res_m / k   # mercator metres per pixel for ~res_m on the ground
    W, H = int(math.ceil((x1 - x0) / px)), int(math.ceil((y1 - y0) / px))
    mask = np.zeros((H, W), dtype=bool)
    lowm = np.zeros((H, W), dtype=bool)
    T = 2048
    jobs = [(tx, ty) for ty in range(0, H, T) for tx in range(0, W, T)]
    def one(j):
        tx, ty = j
        w, h = min(T, W - tx), min(T, H - ty)
        bx0, bx1 = x0 + tx * px, x0 + (tx + w) * px
        by1, by0 = y1 - ty * px, y1 - (ty + h) * px
        p = {"bbox": f"{bx0},{by0},{bx1},{by1}", "bboxSR": 3857, "imageSR": 3857, "size": f"{w},{h}", "format": "png32",
             "transparent": "true", "f": "image"}
        if layer is not None: p["layers"] = f"show:{layer}"
        if extra: p.update(extra)
        for attempt in range(4):
            png = get(url, p)
            if png is None: return j, None
            im = Image.open(io.BytesIO(png)).convert("RGBA")
            if im.size != (w, h): im = im.resize((w, h))
            a = np.array(im)
            opaque = a[:, :, 3] > 0
            # a fully opaque single-colour image is an error/blank tile from the server: retry
            if opaque.all() and (a[:, :, :3] == a[0, 0, :3]).all():
                print("   uniform tile, retry", flush=True); time.sleep(2); continue
            break
        else:
            return j, None
        green = (a[:, :, 1] > 200) & (a[:, :, 0] < 150) & (a[:, :, 2] < 60) & opaque
        return j, (opaque & ~green, green) if split_green else (opaque, None)
    failed = 0
    with ThreadPoolExecutor(4) as ex:
        for (tx, ty), m in ex.map(one, jobs):
            if m is None: failed += 1
            if m is not None:
                mk, lw = m
                mask[ty:ty + mk.shape[0], tx:tx + mk.shape[1]] = mk
                if lw is not None: lowm[ty:ty + lw.shape[0], tx:tx + lw.shape[1]] = lw
    if failed == len(jobs):
        return None, (x0, y0, x1, y1, px)
    if split_green:
        return (mask, lowm), (x0, y0, x1, y1, px)
    return mask, (x0, y0, x1, y1, px)


def coverage_box(mask, geo, radius_m):
    """Dilate a mask by ~radius_m with a box filter on 30 m blocks (no extra deps). Same geo as the mask."""
    x0, y0, x1, y1, px = geo
    b = max(1, int(30 / px)) if px < 30 else 1
    h, w = mask.shape
    H, W = h // b, w // b
    small = mask[:H * b, :W * b].reshape(H, b, W, b).any(axis=(1, 3))
    r = max(1, int(radius_m / (px * b)))
    c = np.cumsum(np.cumsum(np.pad(small.astype(np.int32), ((1, 0), (1, 0))), 0), 1)
    yy0 = np.clip(np.arange(H) - r, 0, H); yy1 = np.clip(np.arange(H) + r + 1, 0, H)
    xx0 = np.clip(np.arange(W) - r, 0, W); xx1 = np.clip(np.arange(W) + r + 1, 0, W)
    tot = c[yy1][:, xx1] - c[yy0][:, xx1] - c[yy1][:, xx0] + c[yy0][:, xx0]
    dil = tot > 0
    return np.repeat(np.repeat(dil, b, 0), b, 1), (x0, y0, x0 + W * b * px, y1, px)


def load_graph(path):
    d = open(path, "rb").read()
    _, _, nN, nE, nG = struct.unpack_from("<HHIII", d, 4)
    nodes = np.frombuffer(d, dtype="<i4", count=nN * 2, offset=20).reshape(-1, 2) / 1e6
    DT = np.dtype([("a", "<u4"), ("b", "<u4"), ("L", "<f4"), ("fl", "u1"), ("c", "u1"), ("z", "u1"), ("p", "u1"), ("g", "<i2"), ("p2", "<u2"),
                   ("n", "<u4"), ("gs", "<u4"), ("gc", "<u2"), ("p3", "<u2")])
    E = np.frombuffer(d, dtype=DT, count=nE, offset=20 + nN * 8)
    G = np.frombuffer(d, dtype="<i4", count=nG * 2, offset=20 + nN * 8 + nE * 32).reshape(-1, 2) / 1e6
    ground = E["g"].astype(np.float64) / 10.0   # min ground ft NAVD88 along the edge (-3276.8 = unknown)
    samples = []   # per edge: array of (lon, lat) every ~10 m
    for e in range(nE):
        pts = [nodes[E["a"][e]]] + [G[E["gs"][e] + i] for i in range(E["gc"][e])] + [nodes[E["b"][e]]]
        out = []
        for (la0, lo0), (la1, lo1) in zip(pts[:-1], pts[1:]):
            L = math.hypot((lo1 - lo0) * 111320 * math.cos(math.radians(la0)), (la1 - la0) * 110540)
            n = max(1, int(L / 10))
            for t in np.linspace(0, 1, n, endpoint=False):
                out.append((lo0 + (lo1 - lo0) * t, la0 + (la1 - la0) * t))
        out.append((pts[-1][1], pts[-1][0]))
        samples.append(np.array(out))
    return E, samples, ground


def sample_mask(mask, geo, pts):
    x0, y0, x1, y1, px = geo
    xs, ys = merc(pts[:, 0], pts[:, 1])
    c = ((xs - x0) / px).astype(int); r = ((y1 - ys) / px).astype(int)
    ok = (c >= 0) & (c < mask.shape[1]) & (r >= 0) & (r < mask.shape[0])
    v = np.zeros(len(pts), dtype=bool)
    v[ok] = mask[r[ok], c[ok]]
    return v, ok


def edge_levels(masks, geo, samples, covered=None):
    """Lowest level index at which >= 25% of an edge's samples are masked; 255 never; 254 outside the raster."""
    lens = np.array([len(p) for p in samples])
    allp = np.concatenate([p for p in samples if len(p)]) if lens.sum() else np.zeros((0, 2))
    lvl = np.full(len(allp), 255, dtype=np.int32)
    inside_any = np.zeros(len(allp), dtype=bool)
    for i in range(len(masks) - 1, -1, -1):          # highest level first so lower levels overwrite
        v, ok = sample_mask(masks[i], geo, allp)
        inside_any |= ok
        lvl[v] = i
    out = np.full(len(samples), 255, dtype=np.uint8)
    starts = np.concatenate([[0], np.cumsum(lens)[:-1]])
    for e, (st, n) in enumerate(zip(starts, lens)):
        if n == 0: continue
        if not inside_any[st:st + n].any(): out[e] = 254; continue
        need = max(1, math.ceil(0.25 * n))
        k = np.sort(lvl[st:st + n])[need - 1]
        if k < 255: out[e] = k
    return out


def overlay_png(mask, path, color=(30, 144, 255), maxside=1400):
    h, w = mask.shape
    s = max(1, int(math.ceil(max(w, h) / maxside)))
    small = mask[::s, ::s]
    img = np.zeros((small.shape[0], small.shape[1], 4), dtype=np.uint8)
    img[small] = (*color, 200)   # docs/STYLE.md forecast blue #1E90FF
    Image.fromarray(img, "RGBA").save(path, optimize=True)


def nwps(lid):
    return requests.get(f"https://api.water.noaa.gov/nwps/v1/gauges/{lid}", headers=UA, timeout=60).json()


def lonlat_bbox(geo):
    x0, y0, x1, y1, _ = geo
    def inv(x, y): return x / R * 180 / math.pi, (2 * math.atan(math.exp(y / R)) - math.pi / 2) * 180 / math.pi
    a, b = inv(x0, y0); c, d = inv(x1, y1)
    return [round(a, 6), round(b, 6), round(c, 6), round(d, 6)]


def build(fips):
    man_path = sorted(glob.glob(f"{ROOT}/data/packs/{fips}/v*/manifest.json"))[-1]
    d = os.path.dirname(man_path); m = json.load(open(man_path)); rid = m["rid"]
    E, samples, ground = load_graph(f"{d}/roads_{rid}.bin")
    now = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
    out = {"rid": rid, "fips": fips, "built_at": now, "edges": len(E), "sources": []}
    plan = PLAN[fips]
    t0 = time.time()
    if "coastal" in plan:
        c = dict(plan["coastal"])
        tides = json.load(open(f"{ROOT}/ios/FloodMap/Resources/pack/tides.json"))["stations"]
        c["mhhw_navd88"] = next(t["mhhw_navd88"] for t in tides if t["id"] == c["coops"])   # CO-OPS datum sheet
        g = nwps(c["gauge"])
        dat = {(v.get("abbrev") or "").rstrip("*"): v.get("value") for v in g["datums"]["vertical"]["value"]}
        mhhw_stage = -dat["MHHW"]   # NWPS lists datums as (stage at MLLW) minus datum height
        res = 6 if fips == "34017" else 10
        masks, low, levels, missing = [], [], [], []
        for n in c["levels"]:
            if n in BROKEN_SLR:
                missing.append(n); print(f"  {fips} slr {n} ft: skipped (NOAA layer renders a solid low-lying fill, checked 2026-11-27)", flush=True); continue
            got, geo = export_mask(SLR.format(n=n), None, m["bbox"], res, split_green=True)
            if got is None:
                missing.append(n); print(f"  {fips} slr {n} ft: source layer unavailable (solid/blank tiles), skipped", flush=True); continue
            mk, lw = got
            levels.append(n); masks.append(mk); low.append(lw | mk)
            overlay_png(mk, f"{d}/inund_{rid}_slr_{n}.png")
            print(f"  {fips} slr {n} ft: connected {mk.mean() * 100:.1f}% low-lying {lw.mean() * 100:.1f}% of bbox", flush=True)
        lv = edge_levels(masks, geo, samples)
        ll = edge_levels(low, geo, samples)
        # Coverage: a coastal library only speaks for ground the tide can reach. Edges whose lowest ground is
        # above the top mapped water level (+1 ft) are outside it (254): e.g. the Schuylkill at Manayunk keeps
        # the FEMA rule instead of being called "dry" by the Delaware tidal map.
        top_navd = c["mhhw_navd88"] + max(levels) + 1.0
        outside = (ground > top_navd) & (ground > -3000)
        lv[outside] = 254; ll[outside] = 254
        print(f"  {fips} coastal coverage: edges with ground <= {top_navd:.1f} ft NAVD88: {int((~outside).sum())}/{len(lv)}", flush=True)
        lv.tofile(f"{d}/inund_{rid}_slr.bin"); ll.tofile(f"{d}/inund_{rid}_slr_low.bin")
        out["sources"].append({
            "id": "slr", "kind": "coastal", "name": "NOAA OCM coastal inundation (sea level rise viewer), connected areas",
            "url": "https://coast.noaa.gov/arcgis/rest/services/dc_slr", "gauge": c["gauge"], "station": c["station"],
            "level_unit": "ft above MHHW", "mhhw_stage": round(mhhw_stage, 2), "mhhw_navd88": c["mhhw_navd88"],
            "coverage": f"edges with ground <= top level + 1 ft ({round(top_navd, 1)} ft NAVD88)", "levels": levels, "missing_levels": missing,
            "edges_file": f"inund_{rid}_slr.bin", "lowlying_file": f"inund_{rid}_slr_low.bin",
            "images": {str(n): f"inund_{rid}_slr_{n}.png" for n in levels}, "image_bbox": lonlat_bbox(geo), "fetched": now,
            "flooded_edges_by_level": [int((lv <= i).sum()) for i in range(len(levels))]})
    for lid in plan.get("riverine", []):
        meta = requests.get(FIM.format(lid=lid.lower()) + "?f=json", headers=UA, timeout=60).json()
        desc = re.sub("<[^>]+>", " ", meta.get("serviceDescription", ""))
        zero = float(re.search(r"Elevation\s*:\s*([-\d.]+)", desc).group(1)) if re.search(r"Elevation\s*:\s*([-\d.]+)", desc) else None
        lev = [(l["id"], float(l["name"])) for l in meta["layers"] if re.fullmatch(r"\d+(\.\d+)?", l["name"])]
        g = nwps(lid)
        minor = (g["flood"]["categories"].get("minor") or {}).get("stage")
        as_stage = minor is not None and lev[0][1] - 5 <= minor <= lev[-1][1] + 5
        ext = requests.get(FIM.format(lid=lid.lower()) + "?f=json", headers=UA, timeout=60).json().get("fullExtent")
        # bbox of the library (top level max extent), clipped to the county pack bbox
        from pyproj import Transformer  # noqa: optional; fall back below
        try:
            tr = Transformer.from_crs(ext["spatialReference"].get("latestWkid", ext["spatialReference"].get("wkid")), 4326, always_xy=True)
            a = tr.transform(ext["xmin"], ext["ymin"]); b = tr.transform(ext["xmax"], ext["ymax"])
            bb = [max(m["bbox"][0], a[0]), max(m["bbox"][1], a[1]), min(m["bbox"][2], b[0]), min(m["bbox"][3], b[1])]
        except Exception:
            bb = m["bbox"]
        if bb[0] >= bb[2] or bb[1] >= bb[3]:
            print(f"  {lid}: library outside the pack", flush=True); continue
        masks = []
        for lyr, val in lev:
            mk, geo = export_mask(FIM.format(lid=lid.lower()) + "/export", lyr, bb, 8)
            masks.append(mk if mk is not None else np.zeros((1, 1), dtype=bool))
        # Coverage: within ~300 m of the library's largest extent (beyond that the library says nothing)
        lv = edge_levels(masks, geo, samples)
        cov, cgeo = coverage_box(masks[-1], geo, 300)
        inside = edge_levels([cov], cgeo, samples)
        lv[(inside == 255) | (inside == 254)] = 254
        for i, (lyr, val) in enumerate(lev):
            overlay_png(masks[i], f"{d}/inund_{rid}_{lid.lower()}_{i}.png")
        lv.tofile(f"{d}/inund_{rid}_{lid.lower()}.bin")
        out["sources"].append({
            "id": lid.lower(), "kind": "riverine", "name": f"NWS flood inundation library {lid} ({g['name']})",
            "url": FIM.format(lid=lid.lower()), "gauge": lid, "level_unit": "ft stage" if as_stage else "ft elevation (stage + gauge zero)",
            "gauge_zero": None if as_stage else zero, "levels": [v for _, v in lev], "edges_file": f"inund_{rid}_{lid.lower()}.bin",
            "images": {str(i): f"inund_{rid}_{lid.lower()}_{i}.png" for i in range(len(lev))}, "image_bbox": lonlat_bbox(geo),
            "coverage_bbox": [round(x, 6) for x in bb], "fetched": now,
            "flooded_edges_by_level": [int((lv <= i).sum()) for i in range(len(lev))]})
        print(f"  {fips} {lid}: {len(lev)} levels ({'stage' if as_stage else 'elevation, zero ' + str(zero)}), flooded edges at top level {int((lv < 254).sum())}", flush=True)
    json.dump(out, open(f"{d}/inund_{rid}.json", "w"), indent=1)
    print(f"{fips}: {len(out['sources'])} sources in {time.time() - t0:.0f} s", flush=True)


if __name__ == "__main__":
    ap = argparse.ArgumentParser(); ap.add_argument("fips", nargs="*", default=list(PLAN)); a = ap.parse_args()
    for f in a.fips: build(f)
