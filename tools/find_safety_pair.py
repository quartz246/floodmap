"""Find demo routes where the safety story is visible: the plain shortest drive crosses streets forecast underwater
(inundation map) or FEMA flood-zone streets, and the safe route goes around them on dry streets.
Same rules as the app (docs/PACK_FORMAT.md §13, hazard-typed blocking), live NWPS gauges + NWS alerts.
Writes tools/safety_pairs.json (top candidates + the gauge/alert snapshot used)."""
import json, math, heapq, struct, glob, os, sys, random, datetime
import numpy as np
sys.path.insert(0, os.path.dirname(__file__))
from compare_inundation_routes import gauge_stage, level_index, lower_index, hazards, DT, SPD, PACK, ROOT
COUNTIES = {"34017": "Hudson", "34035": "Somerset", "34009": "Cape May", "42101": "Philadelphia"}
random.seed(5)
import argparse
AP = argparse.ArgumentParser()
AP.add_argument("--min-mi", type=float, default=0.0, help="long mode: shortest drive at least this long (straight-line ends from 0.6x)")
AP.add_argument("--max-mi", type=float, default=0.0, help="long mode: shortest drive at most this long")
AP.add_argument("--counties", default="", help="comma list of FIPS (default all four)")
AP.add_argument("--starts", type=int, default=60)
AP.add_argument("--out", default="safety_pairs.json")
AP.add_argument("--near", default="", help="lat,lon,miles: only starts within this radius")
ARGS = AP.parse_args() if __name__ == "__main__" else AP.parse_args([])
LONG = ARGS.max_mi > 0


def load(fips):
    d = open(PACK + f"roads_c{fips}.bin", "rb").read()
    _, _, nN, nE, nG = struct.unpack_from("<HHIII", d, 4)
    nodes = np.frombuffer(d, dtype="<i4", count=nN * 2, offset=20).reshape(-1, 2)
    E = np.frombuffer(d, dtype=DT, count=nE, offset=20 + nN * 8)
    names = json.load(open(PACK + f"search_c{fips}.json"))["names"]
    return nodes[:, 0] / 1e6, nodes[:, 1] / 1e6, E, names


def run():
    haz = hazards()
    snap = {"fetched": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"), "alerts": {k: sorted(v) for k, v in haz.items()}, "gauges": {}}
    shelters = json.load(open(PACK + "shelters.json"))["shelters"]
    out = []
    for fips, cname in COUNTIES.items():
        if ARGS.counties and fips not in ARGS.counties.split(","): continue
        lat, lon, E, names = load(fips)
        nE = len(E); nN = len(lat)
        adj = [[] for _ in range(nN)]
        for i, (a, b) in enumerate(zip(E["a"], E["b"])): adj[a].append(i); adj[b].append(i)
        lib = json.load(open(sorted(glob.glob(f"{ROOT}/data/packs/{fips}/v*/inund_c{fips}.json"))[-1]))
        ldir = os.path.dirname(sorted(glob.glob(f"{ROOT}/data/packs/{fips}/v*/inund_c{fips}.json"))[-1])
        under = np.zeros(nE, bool); covered = np.zeros(nE, bool)
        ground = E["g"].astype(float) / 10
        for src in lib["sources"]:
            g = src["gauge"]
            if g not in snap["gauges"]: snap["gauges"][g] = gauge_stage(g)
            idx, w = level_index(src, *snap["gauges"][g])
            lv = np.fromfile(f"{ldir}/{src['edges_file']}", dtype=np.uint8)
            covered |= lv != 254
            if idx >= 0:
                lo = lower_index(src, w)
                if src["kind"] == "coastal" and src.get("mhhw_navd88") is not None:
                    wn = src["mhhw_navd88"] + w
                    under |= (lv < 254) & ((lv <= lo) | ((lv <= idx) & (ground <= wn) & (ground > -3000)))
                else:
                    under |= (lv < 254) & (lv <= idx)
        bridge = (E["fl"] & 16) > 0
        sfha = ((E["z"] & 1) > 0) & ~bridge
        floodway = ((E["z"] & 2) > 0) & ~bridge
        river = "river" in haz.get(fips, set())
        block = (under & ~bridge) | (sfha & ~covered & river)
        mult = np.where(block, 1000.0, np.where(floodway, 20.0, np.where(sfha, 6.0, 1.0)))
        drive = (E["fl"] & 1) > 0
        k = math.cos(math.radians(float(lat.mean())))

        def astar(s, t, m):
            D = {s: 0.0}; prev = {}; h = [(0.0, s)]; done = set()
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
                    nd = D[u] + float(E["L"][e]) / SPD.get(int(E["c"][e]), 6) * (m[e] if m is not None else 1)
                    if nd < D.get(v, 1e18): D[v] = nd; prev[v] = (e, u); heapq.heappush(h, (nd + math.hypot((lon[v] - lon[t]) * 111320 * k, (lat[v] - lat[t]) * 110540) / 29, v))
            if t not in D: return None
            p = []; c = t
            while c != s: e, u = prev[c]; p.append(e); c = u
            return p[::-1]

        # starts: drive nodes next to flooded / zone streets (where the story is); ends: shelters 0.4-2 mi away
        hot = np.where(drive & (under | sfha))[0]
        if len(hot) == 0: print(f"{cname}: no flooded/zone drive edges"); continue
        cand_nodes = list({int(E["a"][e]) for e in random.sample(list(hot), min(400, len(hot)))})
        def street_names(nd):
            ns = []
            for e in adj[nd]:
                if not E["fl"][e] & 1: continue
                i = int(E["n"][e]); nm = names[i] if i < len(names) else ""
                if nm and nm not in ns: ns.append(nm)
            return ns
        if LONG:
            ends_pool = {int(E["a"][e]) for e in hot} | {int(E["b"][e]) for e in hot}
            cand_nodes = [n for n in ends_pool if len(street_names(n)) >= 2]
        if ARGS.near:
            nla, nlo, nmi = map(float, ARGS.near.split(","))
            cand_nodes = [n for n in cand_nodes if math.hypot((lon[n] - nlo) * 111320 * k, (lat[n] - nla) * 110540) < nmi * 1609]
        random.shuffle(cand_nodes)
        sh = [s for s in shelters if min(lat) <= s["lat"] <= max(lat) and min(lon) <= s["lon"] <= max(lon) and not s.get("zone_risk") in ("high", "floodway", "high_coastal")]
        tried = 0
        for sn in cand_nodes[:ARGS.starts]:
            # pick 3 shelters 0.4-2.0 mi away (long mode: straight line 0.6x min .. 0.9x max miles, spread out)
            dd = [(math.hypot((s["lon"] - lon[sn]) * 111320 * k, (s["lat"] - lat[sn]) * 110540), s) for s in sh]
            if LONG:
                far = [s for d, s in sorted(dd, key=lambda x: x[0]) if ARGS.min_mi * 0.6 * 1609 < d < ARGS.max_mi * 0.9 * 1609]
                ends = far[::max(1, len(far) // 3)][:3]
            else:
                ends = [s for d, s in sorted(dd, key=lambda x: x[0]) if 640 < d < 3200][:3]
            for s in ends:
                dd2 = (lat - s["lat"]) ** 2 + ((lon - s["lon"]) * k) ** 2
                tn = next((int(i) for i in np.argsort(dd2)[:200] if any(E["fl"][e] & 1 for e in adj[i])), None)
                if tn is None: continue
                plain = astar(sn, tn, None); safe = astar(sn, tn, mult)
                tried += 1
                if not plain or not safe or set(plain) == set(safe): continue
                def stats(p):
                    mi = sum(float(E["L"][e]) for e in p) / 1609.344
                    mn = sum(float(E["L"][e]) / SPD.get(int(E["c"][e]), 6) for e in p) / 60
                    return mi, mn, int(under[p].sum()), int(sfha[p].sum()), int(floodway[p].sum())
                P, S = stats(plain), stats(safe)
                extra = S[0] - P[0]
                street = names[int(E["n"][plain[0]])] if int(E["n"][plain[0]]) < len(names) else ""
                if LONG:
                    if not (ARGS.min_mi <= P[0] <= ARGS.max_mi): continue
                    street = " & ".join(street_names(sn)[:2])
                    # many zone/floodway/underwater segments avoided, few left, detour at most ~25% longer
                    score = (P[2] * 5 + P[3] + P[4] * 3) - (S[2] * 50 + S[3] * 5 + S[4] * 20) - max(0, extra / P[0] - 0.25) * 200
                else:
                    score = (P[2] * 5 + P[3] + P[4] * 3) - (S[2] * 50 + S[3] * 5 + S[4] * 20) - (0 if 0.2 <= extra <= 1.0 else 20 * abs(extra - 0.6)) - max(0, P[0] - 2.5) * 10
                # Google hand-off check (same as Router.decisionPoints): mid-segment waypoints, max 3
                def nodes(pp):
                    ns = [sn]
                    for e in pp:
                        a_, b_ = int(E["a"][e]), int(E["b"][e]); ns.append(b_ if a_ == ns[-1] else a_)
                    return ns
                sn_nodes = nodes(safe)
                def detours(other):
                    o = set(other); d = []; i = 0
                    while i < len(sn_nodes):
                        if sn_nodes[i] not in o:
                            j = i
                            while j + 1 < len(sn_nodes) and sn_nodes[j + 1] not in o: j += 1
                            d.append((i, j)); i = j + 1
                        else: i += 1
                    return d
                def nearest_node(la_, lo_):
                    dd3 = (lat - la_) ** 2 + ((lon - lo_) * k) ** 2
                    return next(int(i) for i in np.argsort(dd3)[:200] if any(E["fl"][e] & 1 for e in adj[i]))
                before = detours(nodes(plain)); picks = []; remaining = before; after = len(before); gap = 0.0
                def evaluate(ks):
                    stops = [sn]
                    for kk in sorted(ks): stops += [sn_nodes[kk], sn_nodes[kk + 1]]
                    stops.append(tn)
                    forced = []
                    for a_, b_ in zip(stops, stops[1:]):
                        if a_ != b_: forced += astar(a_, b_, None) or []
                    fn = [sn]
                    for e in forced:
                        a_, b_ = int(E["a"][e]), int(E["b"][e]); fn.append(b_ if a_ == fn[-1] else a_)
                    fl_, fo_ = lat[fn], lon[fn]
                    g_ = max(float(np.min(np.hypot((fo_ - lon[n]) * 111320 * k, (fl_ - lat[n]) * 110540))) for n in sn_nodes)
                    return detours(fn), g_
                while len(picks) < 3 and remaining:
                    nxt = max(remaining, key=lambda d: d[1] - d[0]); best = None
                    for f in (0.5, 1 / 3, 2 / 3):
                        kk = min(len(safe) - 1, max(0, nxt[0] + int((nxt[1] - nxt[0]) * f)))
                        if kk + 1 >= len(sn_nodes) or kk in picks: continue
                        r_, g_ = evaluate(picks + [kk])
                        if best is None or (len(r_), g_) < (len(best[1]), best[2]): best = (kk, r_, g_)
                    if best is None: break
                    picks.append(best[0]); remaining = best[1]; after = len(remaining); gap = best[2]
                    if not remaining or gap <= 50: break
                hand = {"waypoints": len(picks), "divergences_before": len(before), "divergences_after": after, "max_gap_m": round(gap)}
                out.append({"county": cname, "handoff": hand, "fips": fips, "score": round(score, 1),
                            "from": {"lat": round(float(lat[sn]), 6), "lon": round(float(lon[sn]), 6), "street": street},
                            "to": {"name": s["name"], "lat": s["lat"], "lon": s["lon"], "zone": s.get("fld_zone")},
                            "shortest": {"mi": round(P[0], 2), "min": round(P[1], 1), "underwater": P[2], "fema_zone": P[3], "floodway": P[4]},
                            "safe": {"mi": round(S[0], 2), "min": round(S[1], 1), "underwater": S[2], "fema_zone": S[3], "floodway": S[4]},
                            "extra_mi": round(extra, 2), "rule": f"under={int(under.sum())} river_alert={river}"})
        print(f"{cname}: {tried} pairs tried, alerts={sorted(haz.get(fips, set()))}, underwater edges={int(under.sum())}", flush=True)
    out.sort(key=lambda x: -x["score"])
    json.dump({"snapshot": snap, "top": out[:15]}, open(os.path.join(os.path.dirname(__file__), ARGS.out), "w"), indent=1)
    for c in out[:8]:
        print(f"{c['score']:6.1f} {c['county']:12s} {c['from']['street'][:22]:22s} ({c['from']['lat']},{c['from']['lon']}) -> {c['to']['name'][:26]:26s} | shortest {c['shortest']} | safe {c['safe']} | +{c['extra_mi']} mi | handoff {c['handoff']}")


if __name__ == "__main__":
    run()
