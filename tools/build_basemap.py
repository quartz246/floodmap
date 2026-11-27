"""Offline OSM vector basemaps (Protomaps basemap build, © OpenStreetMap contributors, ODbL) as small PMTiles.

Reads the public Protomaps daily planet build over HTTP range requests (no API key) and writes one archive per
county pack (pack bbox, z0-15) plus a national US archive (z0-7). Written with internal_compression = NONE:
MapLibre Native has an open issue where gzip-compressed PMTiles directories fail to load
(maplibre-native "PMTiles: archives with internal_compression = gzip fail to load every tile"). Tile data is
copied byte for byte (MVT, gzip as in the source).

Usage: build_basemap.py [--build 20261126] [county fips ...] [--national]
Output: data/basemap/basemap_c<fips>.pmtiles, data/basemap/basemap_us.pmtiles
"""
import argparse, gzip, io, json, math, os, sys, time
from concurrent.futures import ThreadPoolExecutor
import requests
from pmtiles.tile import (deserialize_header, deserialize_directory, find_tile, zxy_to_tileid, serialize_header,
                          Entry, Compression, write_varint)

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
OUT = os.path.join(ROOT, "data", "basemap")
UA = {"User-Agent": "floodmap-demo/1.0"}
S = requests.Session()


class Remote:
    def __init__(self, url):
        self.url = url
        self.leaf_cache = {}
        h = self.get(0, 16384)
        self.header = deserialize_header(h[:127])
        self.root = deserialize_directory(h[self.header["root_offset"]:self.header["root_offset"] + self.header["root_length"]])
        md = self.get(self.header["metadata_offset"], self.header["metadata_length"])
        if self.header["internal_compression"] == Compression.GZIP:
            md = gzip.decompress(md)
        self.metadata = json.loads(md)

    def get(self, off, length):
        for i in range(6):
            try:
                r = S.get(self.url, headers={**UA, "Range": f"bytes={off}-{off + length - 1}"}, timeout=120)
                if r.status_code == 206:
                    return r.content
                print("  http", r.status_code, flush=True)
            except Exception as e:
                print("  retry", e, flush=True)
            time.sleep(2 * (i + 1))
        raise SystemExit("range request failed")

    def entry(self, tid):
        d = self.root
        for _ in range(4):
            e = find_tile(d, tid)
            if e is None:
                return None
            if e.run_length > 0:
                return e
            key = e.offset
            if key not in self.leaf_cache:
                self.leaf_cache[key] = deserialize_directory(self.get(self.header["leaf_directory_offset"] + e.offset, e.length))
            d = self.leaf_cache[key]
        return None


def tiles_in(bbox, z):
    w, s, e, n = bbox
    def x(lon): return int((lon + 180) / 360 * 2 ** z)
    def y(lat): return int((1 - math.asinh(math.tan(math.radians(lat))) / math.pi) / 2 * 2 ** z)
    for tx in range(max(0, x(w)), min(2 ** z - 1, x(e)) + 1):
        for ty in range(max(0, y(n)), min(2 ** z - 1, y(s)) + 1):
            yield zxy_to_tileid(z, tx, ty)


def serialize_directory_raw(entries):
    """Same as pmtiles serialize_directory, without the gzip (internal_compression = NONE)."""
    b = io.BytesIO()
    write_varint(b, len(entries))
    last = 0
    for e in entries:
        write_varint(b, e.tile_id - last); last = e.tile_id
    for e in entries: write_varint(b, e.run_length)
    for e in entries: write_varint(b, e.length)
    for i, e in enumerate(entries):
        write_varint(b, 0 if i > 0 and e.offset == entries[i - 1].offset + entries[i - 1].length else e.offset + 1)
    return b.getvalue()


def extract(src, bboxes, minz, maxz, out_path, name):
    t0 = time.time()
    ids = sorted({tid for z in range(minz, maxz + 1) for b in bboxes for tid in tiles_in(b, z)})
    with ThreadPoolExecutor(16) as ex:
        entries = list(ex.map(src.entry, ids))
    want = [(tid, e) for tid, e in zip(ids, entries) if e is not None]
    # fetch tile data in merged byte ranges
    by_off = sorted({(e.offset, e.length) for _, e in want})
    spans, cur = [], None
    for off, ln in by_off:
        if cur and off <= cur[1] + 65536 and off + ln - cur[0] < 8 << 20:
            cur[1] = max(cur[1], off + ln)
        else:
            cur = [off, off + ln]; spans.append(cur)
    base = src.header["tile_data_offset"]
    with ThreadPoolExecutor(8) as ex:
        blobs = list(ex.map(lambda sp: (sp[0], src.get(base + sp[0], sp[1] - sp[0])), spans))
    data_of = {}
    for start, blob in blobs:
        for off, ln in by_off:
            if start <= off and off + ln <= start + len(blob):
                data_of[(off, ln)] = blob[off - start:off - start + ln]
    # write: tiles in tile-id order, deduplicated by source offset
    tile_bytes = io.BytesIO(); out_entries = []; placed = {}
    for tid, e in want:
        k = (e.offset, e.length)
        if k not in placed:
            placed[k] = tile_bytes.tell(); tile_bytes.write(data_of[k])
        out_entries.append(Entry(tid, placed[k], e.length, 1))
    root = serialize_directory_raw(out_entries)
    leaves = b""
    if len(root) > 16384 - 127:   # split into leaves
        leaves_list, root_entries = [], []
        for i in range(0, len(out_entries), 4096):
            chunk = serialize_directory_raw(out_entries[i:i + 4096])
            root_entries.append(Entry(out_entries[i].tile_id, len(leaves), len(chunk), 0)); leaves += chunk
        root = serialize_directory_raw(root_entries)
    md = dict(src.metadata); md["name"] = name
    md["attribution"] = '<a href="https://protomaps.com">Protomaps</a> © <a href="https://openstreetmap.org/copyright">OpenStreetMap</a>'
    mdb = json.dumps(md).encode()
    h = dict(src.header)
    w, s, e_, n = bboxes[0] if len(bboxes) == 1 else (min(b[0] for b in bboxes), min(b[1] for b in bboxes), max(b[2] for b in bboxes), max(b[3] for b in bboxes))
    h.update(internal_compression=Compression.NONE, clustered=True, root_offset=127, root_length=len(root),
             metadata_offset=127 + len(root), metadata_length=len(mdb))
    h.update(leaf_directory_offset=h["metadata_offset"] + len(mdb), leaf_directory_length=len(leaves))
    h.update(tile_data_offset=h["leaf_directory_offset"] + len(leaves), tile_data_length=tile_bytes.tell(),
             addressed_tiles_count=len(out_entries), tile_entries_count=len(out_entries), tile_contents_count=len(placed),
             min_zoom=minz, max_zoom=maxz, min_lon_e7=int(w * 1e7), min_lat_e7=int(s * 1e7), max_lon_e7=int(e_ * 1e7), max_lat_e7=int(n * 1e7),
             center_zoom=min(maxz, max(minz, 12)), center_lon_e7=int((w + e_) / 2 * 1e7), center_lat_e7=int((s + n) / 2 * 1e7))
    with open(out_path, "wb") as f:
        f.write(serialize_header(h)); f.write(root); f.write(mdb); f.write(leaves); f.write(tile_bytes.getvalue())
    print(f"{name}: z{minz}-{maxz}, {len(out_entries)} tiles ({len(ids) - len(want)} empty), {os.path.getsize(out_path) / 1e6:.2f} MB, "
          f"{len(spans)} range requests, {time.time() - t0:.0f} s", flush=True)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("fips", nargs="*")
    ap.add_argument("--build", default="20261126")
    ap.add_argument("--national", action="store_true")
    ap.add_argument("--maxzoom", type=int, default=15)
    a = ap.parse_args()
    os.makedirs(OUT, exist_ok=True)
    src = Remote(f"https://build.protomaps.com/{a.build}.pmtiles")
    print(f"source {a.build}: spec v{src.header.get('version', '?')} tile_type={src.header['tile_type']} tile_compression={src.header['tile_compression']} "
          f"internal={src.header['internal_compression']} z{src.header['min_zoom']}-{src.header['max_zoom']}", flush=True)
    for f in a.fips:
        m = json.load(open(sorted(__import__("glob").glob(os.path.join(ROOT, "data", "packs", f, "v*", "manifest.json")))[-1]))
        extract(src, [tuple(m["bbox"])], 0, a.maxzoom, os.path.join(OUT, f"basemap_c{f}.pmtiles"), f"Flood Map basemap {m['name']}")
    if a.national:
        us = [(-125.0, 24.0, -66.5, 49.5), (-170.0, 51.0, -129.0, 71.5), (-161.0, 18.5, -154.5, 22.5)]  # CONUS, Alaska, Hawaii
        extract(src, us, 0, 7, os.path.join(OUT, "basemap_us.pmtiles"), "Flood Map basemap USA")
