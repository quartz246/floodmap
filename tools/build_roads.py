"""OSM road graph + offline search index for a county pack (stage F). © OpenStreetMap contributors, ODbL.

Input : data/osm/<state>-latest.osm.pbf (Geofabrik), the county pack's zones/elev files.
Output: data/packs/<fips>/v<n>/roads_c<fips>.bin   graph (little-endian, see FORMAT)
        data/packs/<fips>/v<n>/search_c<fips>.json street names, POIs, addresses for offline search

Graph nodes are way ends and junctions; each edge keeps its simplified shape, length, drive/walk/oneway
flags, road class, street name, and flood attributes precomputed against the pack:
  zone bits  : 1 = FEMA SFHA (A*, V*), 2 = floodway, 4 = coastal V zone, 8 = 0.2% (500-yr)
  min ground : lowest 3DEP ground along the edge (0.1 ft NAVD88), so the phone can compare it with
               the current / forecast water level from the nearest gauge.

FORMAT  header  "FMRG" u16 version=1 u16 0 u32 nNodes u32 nEdges u32 nGeom
        nodes   nNodes x (i32 lat*1e6, i32 lon*1e6)
        edges   nEdges x (u32 a, u32 b, f32 meters, u8 flags, u8 cls, u8 zone, u8 0, i16 minGround, u16 0,
                          u32 name, u32 geomStart, u16 geomCount, u16 0)            = 32 bytes
        geom    nGeom x (i32 lat*1e6, i32 lon*1e6)   interior shape points of each edge
flags: 1 drive, 2 walk, 4 oneway forward (drive), 8 oneway backward (drive), 16 bridge
cls  : 0 motorway 1 trunk 2 primary 3 secondary 4 tertiary 5 unclassified/residential 6 service 7 living
       8 footway/path/pedestrian/steps 9 track 10 link
"""
import json, os, sys, struct, math, time, argparse
import numpy as np
import osmium
from shapely.geometry import Polygon, Point, LineString
from shapely.strtree import STRtree

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
CLS = {"motorway": 0, "trunk": 1, "primary": 2, "secondary": 3, "tertiary": 4, "unclassified": 5, "residential": 5, "service": 6,
       "living_street": 7, "footway": 8, "path": 8, "pedestrian": 8, "steps": 8, "cycleway": 8, "track": 9,
       "motorway_link": 10, "trunk_link": 10, "primary_link": 10, "secondary_link": 10, "tertiary_link": 10}
NO_WALK = {"motorway", "motorway_link", "trunk", "trunk_link"}
NO_DRIVE = {"footway", "path", "pedestrian", "steps", "cycleway", "track"}
POI_KEYS = ("amenity", "shop", "tourism", "leisure", "healthcare", "office", "public_transport", "railway", "aeroway", "building")


def build(fips, version, pbf, margin=0.01):
    d = os.path.join(ROOT, "data", "packs", fips, f"v{version}")
    man = json.load(open(os.path.join(d, "manifest.json")))
    rid = man["rid"]
    w, s, e, n = man["bbox"]
    W, S, E, N = w - margin, s - margin, e + margin, n + margin
    t0 = time.time()

    def inside(loc):
        return W <= loc.lon <= E and S <= loc.lat <= N

    ways = []          # (tags-derived info, [(lat, lon, osm_id)])
    pois, addrs = [], []
    fp = osmium.FileProcessor(pbf).with_locations()
    for o in fp:
        if o.is_node():
            if not (W <= o.location.lon <= E and S <= o.location.lat <= N):
                continue
            t = o.tags
            if "name" in t and any(k in t for k in POI_KEYS):
                kind = next(t[k] for k in POI_KEYS if k in t)
                pois.append([t["name"], kind, round(o.location.lat, 6), round(o.location.lon, 6)])
            if "addr:housenumber" in t and "addr:street" in t:
                addrs.append([t["addr:housenumber"], t["addr:street"], round(o.location.lat, 6), round(o.location.lon, 6)])
        elif o.is_way():
            t = o.tags
            hw = t.get("highway")
            if hw in CLS:
                if t.get("access") in ("private", "no") and t.get("foot") not in ("yes", "designated"):
                    continue
                if t.get("area") == "yes":
                    continue
                # size: driveways / parking aisles and sidewalk or crossing duplicates of streets are dropped
                if hw == "service" and t.get("service") in ("driveway", "parking_aisle", "drive-through", "alley"):
                    continue
                if hw == "footway" and t.get("footway") in ("sidewalk", "crossing", "access_aisle"):
                    continue
                try:
                    pts = [(nd.location.lat, nd.location.lon, nd.ref) for nd in o.nodes]
                except osmium.InvalidLocationError:
                    continue
                if not any(W <= lo <= E and S <= la <= N for la, lo, _ in pts):
                    continue
                drive = hw not in NO_DRIVE and t.get("motor_vehicle") != "no"
                walk = hw not in NO_WALK and t.get("foot") != "no"
                ow = t.get("oneway")
                fwd = drive and (ow in ("yes", "1", "true") or t.get("junction") == "roundabout" or hw in ("motorway",))
                rev = drive and ow == "-1"
                ways.append({"name": t.get("name") or t.get("ref") or "", "cls": CLS[hw], "bridge": t.get("bridge", "no") != "no", "drive": drive, "walk": walk, "fwd": fwd, "rev": rev, "pts": pts})
            elif "name" in t and any(k in t for k in POI_KEYS) and len(o.nodes) > 2:
                try:
                    la = sum(nd.location.lat for nd in o.nodes) / len(o.nodes)
                    lo = sum(nd.location.lon for nd in o.nodes) / len(o.nodes)
                except osmium.InvalidLocationError:
                    continue
                if W <= lo <= E and S <= la <= N:
                    kind = next(t[k] for k in POI_KEYS if k in t)
                    pois.append([t["name"], kind, round(la, 6), round(lo, 6)])
            if "addr:housenumber" in t and "addr:street" in t and len(o.nodes) > 2 and t.get("highway") is None:
                try:
                    la = sum(nd.location.lat for nd in o.nodes) / len(o.nodes)
                    lo = sum(nd.location.lon for nd in o.nodes) / len(o.nodes)
                except osmium.InvalidLocationError:
                    continue
                if W <= lo <= E and S <= la <= N:
                    addrs.append([t["addr:housenumber"], t["addr:street"], round(la, 6), round(lo, 6)])
    print(f"{fips}: {len(ways)} ways, {len(pois)} POIs, {len(addrs)} addresses read in {time.time()-t0:.0f} s", flush=True)

    # junctions: osm nodes used by 2+ ways or at way ends
    use = {}
    for wy in ways:
        for i, (_, _, ref) in enumerate(wy["pts"]):
            use[ref] = use.get(ref, 0) + (2 if i in (0, len(wy["pts"]) - 1) else 1)
    node_id, nodes = {}, []

    def nid(la, lo, ref):
        if ref not in node_id:
            node_id[ref] = len(nodes)
            nodes.append((int(round(la * 1e6)), int(round(lo * 1e6))))
        return node_id[ref]

    # flood attributes from the pack
    zones = json.load(open(os.path.join(d, f"zones_{rid}.json")))["zones"]
    zpolys, zbits = [], []
    for z in zones:
        k = z["k"]
        bit = 0
        if k in ("high", "floodway", "high_coastal"): bit |= 1
        if k == "floodway": bit |= 2
        if k == "high_coastal": bit |= 4
        if k == "moderate": bit |= 8
        if bit:
            try:
                zpolys.append(Polygon(z["r"][0], z["r"][1:]).buffer(0)); zbits.append(bit)
            except Exception:
                pass
    tree = STRtree(zpolys)
    eh = json.load(open(os.path.join(d, f"elev_{rid}.json")))
    grid = np.fromfile(os.path.join(d, f"elev_{rid}.bin"), dtype="<i2").reshape(eh["h"], eh["w"])
    gw, gs, ge, gn = eh["bbox"]

    def ground(la, lo):
        x = int((lo - gw) / (ge - gw) * eh["w"]); y = int((gn - la) / (gn - gs) * eh["h"])
        if 0 <= x < eh["w"] and 0 <= y < eh["h"]:
            v = int(grid[y, x]); return None if v == -32768 else v
        return None

    names, name_idx = [""], {"": 0}
    edges, geom = [], []

    def meters(a, b):
        k = math.cos(math.radians((a[0] + b[0]) / 2))
        return math.hypot((a[1] - b[1]) * 111320 * k, (a[0] - b[0]) * 110540)

    for wy in ways:
        pts = wy["pts"]
        if wy["name"] not in name_idx:
            name_idx[wy["name"]] = len(names); names.append(wy["name"])
        nm = name_idx[wy["name"]]
        start = 0
        for i in range(1, len(pts)):
            if i == len(pts) - 1 or use.get(pts[i][2], 0) >= 2:
                seg = pts[start:i + 1]
                a = nid(*seg[0]); b = nid(*seg[-1])
                if a != b:
                    L = sum(meters(seg[j], seg[j + 1]) for j in range(len(seg) - 1))
                    # sample every ~15 m for zones + ground
                    line = LineString([(p[1], p[0]) for p in seg])
                    nsamp = max(2, int(L / 15) + 1)
                    samples = [line.interpolate(t, normalized=True) for t in np.linspace(0, 1, nsamp)]
                    zb, gmin = 0, None
                    for sp in samples:
                        for ix in tree.query(sp):
                            if zpolys[ix].contains(sp): zb |= zbits[ix]
                        g = ground(sp.y, sp.x)
                        if g is not None: gmin = g if gmin is None else min(gmin, g)
                    simp = LineString([(p[1], p[0]) for p in seg]).simplify(0.00003)
                    inner = list(simp.coords)[1:-1]
                    gstart = len(geom)
                    geom += [(int(round(la * 1e6)), int(round(lo * 1e6))) for lo, la in inner]
                    flags = (1 if wy["drive"] else 0) | (2 if wy["walk"] else 0) | (4 if wy["fwd"] else 0) | (8 if wy["rev"] else 0)
                    if wy["bridge"]:   # elevated over the floodplain: no zone / ground penalty
                        flags |= 16; zb = 0; gmin = None
                    edges.append((a, b, L, flags, wy["cls"], zb, gmin if gmin is not None else -32768, nm, gstart, len(inner)))
                start = i
    # Keep each mode's largest connected component: stray fragments (cut-off footpaths, private lots) would
    # otherwise be picked as the nearest node and make routing fail.
    for bit in (1, 2):
        parent = list(range(len(nodes)))
        def find(x):
            while parent[x] != x:
                parent[x] = parent[parent[x]]; x = parent[x]
            return x
        for e_ in edges:
            if e_[3] & bit:
                ra, rb = find(e_[0]), find(e_[1])
                if ra != rb: parent[ra] = rb
        sizes = {}
        for e_ in edges:
            if e_[3] & bit:
                r = find(e_[0]); sizes[r] = sizes.get(r, 0) + 1
        if not sizes: continue
        big = max(sizes, key=sizes.get)
        cleared = 0
        for i, e_ in enumerate(edges):
            if e_[3] & bit and find(e_[0]) != big:
                edges[i] = (e_[0], e_[1], e_[2], e_[3] & ~bit & ~(12 if bit == 1 else 0)) + tuple(e_[4:]); cleared += 1
        print(f"  mode {'drive' if bit == 1 else 'walk'}: largest component {sizes[big]} edges, {cleared} stranded edges cleared", flush=True)
    out = os.path.join(d, f"roads_{rid}.bin")
    with open(out, "wb") as f:
        f.write(b"FMRG" + struct.pack("<HHIII", 1, 0, len(nodes), len(edges), len(geom)))
        f.write(np.array(nodes, dtype="<i4").tobytes())
        for (a, b, L, fl, c, zb, g, nm, gs_, gc) in edges:
            f.write(struct.pack("<IIfBBBBhHIIHH", a, b, L, fl, c, zb, 0, max(-32768, min(32767, g)), 0, nm, gs_, min(gc, 65535), 0))
        f.write(np.array(geom, dtype="<i4").reshape(-1, 2).tobytes() if geom else b"")
    # search index: street names with a point, POIs, addresses (deduped)
    street_pt = {}
    for wy in ways:
        if wy["name"] and wy["drive"] and wy["name"] not in street_pt:
            m = wy["pts"][len(wy["pts"]) // 2]; street_pt[wy["name"]] = [round(m[0], 6), round(m[1], 6)]
    seen = set(); A = []
    for hn, st, la, lo in addrs:
        k = (hn, st)
        if k not in seen: seen.add(k); A.append([hn, st, la, lo])
    search = {"fips": fips, "attribution": "© OpenStreetMap contributors, ODbL", "names": names,
              "streets": [[k, v[0], v[1]] for k, v in sorted(street_pt.items())], "pois": pois, "addresses": A}
    sp = os.path.join(d, f"search_{rid}.json")
    json.dump(search, open(sp, "w"), separators=(",", ":"))
    zc = sum(1 for e_ in edges if e_[5] & 1)
    print(f"{fips}: graph {len(nodes)} nodes, {len(edges)} edges ({zc} in SFHA), {len(geom)} shape pts -> {os.path.getsize(out)/1e6:.2f} MB; "
          f"search {len(street_pt)} streets, {len(pois)} POIs, {len(A)} addresses -> {os.path.getsize(sp)/1e6:.2f} MB; {time.time()-t0:.0f} s", flush=True)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("fips", nargs="+")
    ap.add_argument("--version", type=int, default=1)
    a = ap.parse_args()
    for f in a.fips:
        pbf = os.path.join(ROOT, "data", "osm", {"42": "pennsylvania", "36": "new-york"}.get(f[:2], "new-jersey") + "-latest.osm.pbf")
        build(f, a.version, pbf)
