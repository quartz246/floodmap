"""Sanity check of the bundled road graphs: route each demo preset to its 2 nearest shelters, drive and walk,
plain shortest vs flood-avoiding (SFHA edges x1000, as when a flood warning is active)."""
import struct, json, math, heapq, numpy as np, time, os, sys
sys.path.insert(0, os.path.dirname(__file__))
from regions import PRESETS
P = os.path.join(os.path.dirname(__file__), "..", "ios", "FloodMap", "Resources", "pack") + "/"
RID = {"manville": "c34035", "hoboken": "c34017", "oceancity": "c34009", "philadelphia": "c42101"}
DT = np.dtype([("a", "<u4"), ("b", "<u4"), ("L", "<f4"), ("fl", "u1"), ("c", "u1"), ("z", "u1"), ("p", "u1"), ("g", "<i2"), ("p2", "<u2"), ("n", "<u4"), ("gs", "<u4"), ("gc", "<u2"), ("p3", "<u2")])
SPD = {0: 29, 1: 22, 2: 15.6, 3: 13.4, 4: 11.2, 5: 11.2, 10: 15.6, 9: 6.7}
sh = json.load(open(P + "shelters.json"))["shelters"]
for pr in PRESETS:
    d = open(P + f"roads_{RID[pr['region']]}.bin", "rb").read()
    _, _, nN, nE, _ = struct.unpack_from("<HHIII", d, 4)
    nodes = np.frombuffer(d, dtype="<i4", count=nN * 2, offset=20).reshape(-1, 2)
    E = np.frombuffer(d, dtype=DT, count=nE, offset=20 + nN * 8)
    adj = [[] for _ in range(nN)]
    for i, (a, b) in enumerate(zip(E["a"], E["b"])): adj[a].append(i); adj[b].append(i)
    lat, lon = nodes[:, 0] / 1e6, nodes[:, 1] / 1e6
    def near(la, lo, bit):
        dd = (lat - la) ** 2 + ((lon - lo) * math.cos(math.radians(la))) ** 2
        for i in np.argsort(dd)[:300]:
            if any(E["fl"][e] & bit for e in adj[i]): return int(i)
    def dist(i, j):
        k = math.cos(math.radians(lat[i])); return math.hypot((lon[i] - lon[j]) * 111320 * k, (lat[i] - lat[j]) * 110540)
    def astar(s, t, bit, mult):
        D = {s: 0}; prev = {}; h = [(0, s)]; done = set()
        while h:
            _, u = heapq.heappop(h)
            if u in done: continue
            done.add(u)
            if u == t: break
            for e in adj[u]:
                fl = E["fl"][e]
                if not fl & bit: continue
                fwd = E["a"][e] == u
                if bit == 1 and ((fwd and fl & 8) or (not fwd and fl & 4)): continue
                v = int(E["b"][e] if fwd else E["a"][e])
                nd = D[u] + float(E["L"][e]) / (SPD.get(int(E["c"][e]), 6) if bit == 1 else 1.35) * mult(e)
                if nd < D.get(v, 1e18): D[v] = nd; prev[v] = (e, u); heapq.heappush(h, (nd + dist(v, t) / (29 if bit == 1 else 1.35), v))
        if t not in D: return None
        path = []; cur = t
        while cur != s: e, u = prev[cur]; path.append(e); cur = u
        return path[::-1]
    la, lo = pr["lat"], pr["lon"]
    for x in sorted(sh, key=lambda s: (s["lat"] - la) ** 2 + ((s["lon"] - lo) * 0.76) ** 2)[:2]:
        for mode, bit in (("drive", 1), ("walk", 2)):
            s, t = near(la, lo, bit), near(x["lat"], x["lon"], bit); t0 = time.time()
            plain = astar(s, t, bit, lambda e: 1); safe = astar(s, t, bit, lambda e: 1000 if E["z"][e] & 1 and not E["fl"][e] & 16 else 1)
            f = lambda p: f"{sum(float(E['L'][e]) for e in p) / 1609:.2f} mi/{sum(1 for e in p if E['z'][e] & 1)} sfha" if p else "NO ROUTE"
            av = len([e for e in plain if E["z"][e] & 1 and e not in set(safe)]) if plain and safe else "-"
            print(f"{pr['id']:12s} {mode:5s} -> {x['name'][:28]:28s} plain {f(plain):18s} safe {f(safe):18s} avoided {av}  {time.time() - t0:.2f}s")
