// OSM vector basemap: Protomaps "dark" layers over PMTiles archives on Firebase Hosting (national z0-7 plus one
// archive per county, z0-14), same layer set as iOS Basemap.swift. A county archive saved for offline is read
// from Cache Storage (slices of the stored file); otherwise tiles come by HTTP range requests.
import { Protocol, PMTiles, FetchSource } from 'pmtiles';
import { MAP_CACHE, PACK_CACHE } from './files.js';
import { HOST } from './paths.js';

export const ATTRIBUTION = '© OpenStreetMap contributors · Protomaps · FEMA NFHL';
export const ASSET_CACHE = 'fm-basemap-assets';

/** Reads a whole archive kept in Cache Storage; falls back to HTTP range requests when it is not saved. */
class CachedSource {
  constructor(url, cache) { this.url = url; this.cache = cache; this.net = new FetchSource(url); this.blob = undefined; }
  getKey() { return this.url; }
  async local() {
    if (this.blob === undefined) {
      try { const r = await (await caches.open(this.cache)).match(this.url); this.blob = r ? await r.blob() : null; } catch { this.blob = null; }
      if (this.blob) console.log(`[Flood] basemap ${this.url.split('/').pop()} from this device (${(this.blob.size / 1048576).toFixed(1)} MB)`);
    }
    return this.blob;
  }
  async getBytes(offset, length, signal, etag) {
    const b = await this.local();
    if (b) return { data: await b.slice(offset, offset + length).arrayBuffer() };
    return this.net.getBytes(offset, length, signal, etag);
  }
}

let protocol;
export function installProtocol(maplibregl) {
  if (protocol) return protocol;
  protocol = new Protocol();
  maplibregl.addProtocol('pmtiles', protocol.tile);
  return protocol;
}

/** National archive on Hosting; county archives are part of the county packs (packs v2, docs/PACK_FORMAT.md §11). */
export const NATIONAL_URL = `${HOST}basemap/basemap_us.pmtiles`;

/** Style: national archive first, then each county archive (county layers from z6 draw over the national ones). */
export async function buildStyle(maplibregl, counties, { national = true } = {}) {
  const t0 = performance.now();
  const p = installProtocol(maplibregl);
  const tmpl = await assetJSON(`${HOST}basemap/protomaps_dark_layers.json`);
  const arch = [...(national ? [{ id: 'us', url: NATIONAL_URL, cache: MAP_CACHE }] : []), ...counties.filter(c => c.url).map(c => ({ id: c.id, url: c.url, cache: PACK_CACHE }))];
  const sources = {}, layers = [];
  arch.forEach((a, i) => {
    const url = a.url;
    p.add(new PMTiles(new CachedSource(url, a.cache)));
    sources[`osm_${a.id}`] = { type: 'vector', url: `pmtiles://${url}`, attribution: ATTRIBUTION };
    for (const l of tmpl.layers) {
      if (l.type === 'background') { if (i === 0) layers.push(l); continue; }
      const c = { ...l, id: `${a.id}_${l.id}`, source: `osm_${a.id}` };
      if (a.id === 'us') { if (l.type === 'symbol') c.maxzoom = 8.5; }
      else c.minzoom = Math.max(6, l.minzoom ?? 0);
      layers.push(c);
    }
  });
  console.log(`[Flood] basemap style built: archives=[${arch.map(a => a.id).join(',')}] layers=${layers.length} in ${Math.round(performance.now() - t0)} ms`);
  return { version: 8, name: 'Flood Map OSM dark', glyphs: `${HOST}basemap/fonts/{fontstack}/{range}.pbf`, sprite: `${HOST}basemap/sprites/dark`, sources, layers };
}

async function assetJSON(url) {
  const c = await caches.open(ASSET_CACHE);
  try {
    const r = await fetch(url);
    if (r.ok) { await c.put(url, r.clone()); return r.json(); }
  } catch { /* offline */ }
  const hit = await c.match(url);
  if (!hit) throw new Error('basemap style not saved on this device');
  return hit.json();
}

/** Glyphs, sprites and the style template, for airplane mode (small: ~0.9 MB). */
export async function saveAssets() {
  const c = await caches.open(ASSET_CACHE);
  const urls = [`${HOST}basemap/protomaps_dark_layers.json`];
  for (const f of ['dark.json', 'dark.png', 'dark@2x.json', 'dark@2x.png']) urls.push(`${HOST}basemap/sprites/${f}`);
  for (const font of ['NotoSans-Regular', 'NotoSans-Medium', 'NotoSans-Italic']) for (const r of ['0-255', '256-511', '8192-8447']) urls.push(`${HOST}basemap/fonts/${encodeURIComponent(font)}/${r}.pbf`);
  await Promise.all(urls.map(async u => { if (!(await c.match(u))) { const r = await fetch(u); if (r.ok) await c.put(u, r); } }));
  return urls.length;
}
