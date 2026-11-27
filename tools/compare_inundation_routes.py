"""Old rule vs inundation rule, per demo place -> 2 nearest shelters (drive), with live gauge readings.

old: under an active flood warning every FEMA SFHA edge is blocked (x1000); bridges exempt.
new: edges the inundation library puts under water at the current/forecast level are blocked (x1000);
     other SFHA edges inside the library's coverage get the flood-zone penalty (x6); outside coverage -> old rule.
Same level rule as the app: level = max(latest stage, forecast crest) converted to the library unit, rounded up
to the next mapped level. Prints a table; numbers come from the bundled road graphs and live NWPS gauges.
"""
import json, math, heapq, struct, glob, os, sys, datetime
import numpy as np, requests
sys.path.insert(0, os.path.dirname(__file__))
from regions import PRESETS, UA
ROOT = os.path.join(os.path.dirname(__file__), "..")
PACK = f"{ROOT}/ios/FloodMap/Resources/pack/"
RID = {"manville": "34035", "hoboken": "34017", "oceancity": "34009", "philadelphia": "42101"}
WARNED = {"34017", "34009", "42101"}   # old rule: any flood warning in the county (2026-11-27 snapshot: coastal)


def hazards():
    """Active NWS flood products per county FIPS, split coastal vs riverine (live)."""
    out = {}
    for area in ("NJ", "PA"):
        for f in requests.get(f"https://api.weather.gov/alerts/active?area={area}", headers={**UA, "Accept": "application/geo+json"}, timeout=60).json()["features"]:
            p = f["properties"]; ev = p["event"]
            if "Flood" not in ev or not any(w in ev for w in ("Warning", "Advisory")): continue
            kind = "coastal" if ("Coastal" in ev or "Lakeshore" in ev) else "river"
            for same in p.get("geocode", {}).get("SAME", []):
                out.setdefault(same[1:], set()).add(kind)
    return out
DT = np.dtype([("a", "<u4"), ("b", "<u4"), ("L", "<f4"), ("fl", "u1"), ("c", "u1"), ("z", "u1"), ("p", "u1"), ("g", "<i2"), ("p2", "<u2"),
               ("n", "<u4"), ("gs", "<u4"), ("gc", "<u2"), ("p3", "<u2")])
SPD = {0: 29, 1: 22, 2: 15.6, 3: 13.4, 4: 11.2, 5: 11.2, 10: 15.6, 9: 6.7}
now = datetime.datetime.now(datetime.timezone.utc)


def gauge_stage(lid):
    sf = requests.get(f"https://api.water.noaa.gov/nwps/v1/gauges/{lid}/stageflow", headers=UA, timeout=60).json()
    obs = [p["primary"] for p in (sf.get("observed") or {}).get("data", []) if p.get("primary") is not None and p["primary"] > -999]
    fc = [p["primary"] for p in (sf.get("forecast") or {}).get("data", []) if p.get("primary") is not None and p["primary"] > -999
          and datetime.datetime.fromisoformat(p["validTime"].replace("Z", "+00:00")) >= now - datetime.timedelta(minutes=30)]
    latest = obs[-1] if obs else None
    crest = max(fc) if fc else None
    return latest, crest


def level_index(src, latest, crest):
    st = max([v for v in (latest, crest) if v is not None], default=None)
    if st is None: return -1, None
    if src["kind"] == "coastal": w = st - src["mhhw_stage"]
    elif src.get("gauge_zero") is not None: w = st + src["gauge_zero"]
    else: w = st
    lv = src["levels"]
    if w <= lv[0] - 0.5: return -1, w
    for i, v in enumerate(lv):
        if v >= w - 0.05: return i, w
    return len(lv) - 1, w


def lower_index(src, w):
    """Largest mapped level <= water (or -1)."""
    if w is None: return -1
    idx = -1
    for i, v in enumerate(src["levels"]):
        if v <= w + 0.05: idx = i
    return idx


def run():
    sh = json.load(open(PACK + "shelters.json"))["shelters"]
    cache = {}
    rows = []
    for pr in PRESETS:
        fips = RID[pr["region"]]
        d = open(PACK + f"roads_c{fips}.bin", "rb").read()
        _, _, nN, nE, _ = struct.unpack_from("<HHIII", d, 4)
        nodes = np.frombuffer(d, dtype="<i4", count=nN * 2, offset=20).reshape(-1, 2)
        E = np.frombuffer(d, dtype=DT, count=nE, offset=20 + nN * 8)
        lat, lon = nodes[:, 0] / 1e6, nodes[:, 1] / 1e6
        adj = [[] for _ in range(nN)]
        for i, (a, b) in enumerate(zip(E["a"], E["b"])): adj[a].append(i); adj[b].append(i)
        lib = json.load(open(sorted(glob.glob(f"{ROOT}/data/packs/{fips}/v*/inund_c{fips}.json"))[-1]))
        ldir = os.path.dirname(sorted(glob.glob(f"{ROOT}/data/packs/{fips}/v*/inund_c{fips}.json"))[-1])
        under = np.zeros(nE, dtype=bool); covered = np.zeros(nE, dtype=bool); notes = []
        for src in lib["sources"]:
            g = src["gauge"]
            if g not in cache: cache[g] = gauge_stage(g)
            idx, w = level_index(src, *cache[g])
            lv = np.fromfile(f"{ldir}/{src['edges_file']}", dtype=np.uint8)
            covered |= lv != 254
            ground = E["g"].astype(float) / 10
            if idx >= 0:
                lo = lower_index(src, w)
                if src["kind"] == "coastal" and src.get("mhhw_navd88") is not None:
                    # between mapped levels: flooded at the lower level, or at the upper level with ground below the water
                    wn = src["mhhw_navd88"] + w
                    under |= (lv < 254) & ((lv <= lo) | ((lv <= idx) & (ground <= wn) & (ground > -3000)))
                else:
                    under |= (lv < 254) & (lv <= idx)
            notes.append(f"{g} now={cache[g][0]} crest={cache[g][1]} -> {'%.2f' % w if w is not None else '-'} {src['level_unit']} -> level {src['levels'][idx] if idx >= 0 else 'none'}")
        bridge = (E["fl"] & 16) > 0
        sfha = ((E["z"] & 1) > 0) & ~bridge
        warned = fips in WARNED
        hz = HAZ.get(fips, set())
        old_block = sfha if warned else np.zeros(nE, bool)
        # new rule: underwater (map) blocked; uncovered flood-zone streets blocked only under a RIVER alert
        river = "river" in hz
        new_block = (under & ~bridge) | (sfha & ~covered & river)
        new_pen = sfha & ~new_block
        k = math.cos(math.radians(pr["lat"]))
        def near(a, o):
            dd = (lat - a) ** 2 + ((lon - o) * k) ** 2
            for i in np.argsort(dd)[:300]:
                if any(E["fl"][e] & 1 for e in adj[i]): return int(i)
        def astar(s, t, mult):
            D = {s: 0}; prev = {}; h = [(0, s)]; done = set()
            while h:
                _, u = heapq.heappop(h)
                if u in done: continue
                done.add(u)
                if u == t: break
                for e in adj[u]:
                    fl = E["fl"][e]
                    if not fl & 1: continue
                    fwd = E["a"][e] == u
                    if (fwd and fl & 8) or (not fwd and fl & 4): continue
                    v = int(E["b"][e] if fwd else E["a"][e])
                    nd = D[u] + float(E["L"][e]) / SPD.get(int(E["c"][e]), 6) * mult[e]
                    if nd < D.get(v, 1e18): D[v] = nd; prev[v] = (e, u); heapq.heappush(h, (nd + math.hypot((lon[v] - lon[t]) * 111320 * k, (lat[v] - lat[t]) * 110540) / 29, v))
            p = []; c = t
            while c != s: e, u = prev[c]; p.append(e); c = u
            return p[::-1]
        m_old = np.where(old_block, 1000.0, np.where(sfha, 6.0, 1.0))
        m_new = np.where(new_block, 1000.0, np.where(new_pen | sfha, 6.0, 1.0))
        s = near(pr["lat"], pr["lon"])
        for x in sorted(sh, key=lambda q: (q["lat"] - pr["lat"]) ** 2 + ((q["lon"] - pr["lon"]) * k) ** 2)[:2]:
            t = near(x["lat"], x["lon"])
            res = []
            m_dry = np.where(under & ~bridge, 1e9, m_new)   # underwater forbidden: does any dry route exist?
            for m, blk in ((m_old, old_block), (m_new, new_block), (m_dry, new_block)):
                p = astar(s, t, m)
                mi = sum(float(E["L"][e]) for e in p) / 1609.344
                mn = sum(float(E["L"][e]) / SPD.get(int(E["c"][e]), 6) for e in p) / 60
                res.append((mi, mn, int(blk[p].sum()), int(under[p].sum())))
            rows.append((pr["id"], x["name"][:26], res[0], res[1], "; ".join(notes) + f" | {fips} alerts={sorted(hz) or 'none'}", res[2]))
    print(f"live gauges fetched {now.isoformat(timespec='seconds')}")
    print(f"{'place':10s} {'shelter':26s} | old: mi  min uw | new: mi  min blocked uw | dry-only: mi  min uw")
    for pid, sname, o, n, note, dry in rows:
        print(f"{pid:10s} {sname:26s} | {o[0]:5.2f} {o[1]:4.1f} {o[3]:2d} | {n[0]:5.2f} {n[1]:4.1f} {n[2]:3d} {n[3]:2d} | {dry[0]:5.2f} {dry[1]:4.1f} {dry[3]:2d}")
    print("levels:")
    for note in sorted({r[4] for r in rows}): print("  ", note)


if __name__ == "__main__":
    HAZ = hazards()
    print("live NWS flood alerts by county:", {k: sorted(v) for k, v in HAZ.items() if k in ("34017", "34009", "42101", "34035")})
    run()
