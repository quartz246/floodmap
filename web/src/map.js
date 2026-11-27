// Map tab: MapLibre GL JS + OSM PMTiles basemap, FEMA zones (pack polygons offline, FEMA NFHL raster online at
// z>=11 like iOS), NWS alert polygons, NWPS gauges, shelters, the safe route with risky parts in orange, the spot pin.
import * as maplibregl from 'maplibre-gl';
import workerUrl from 'maplibre-gl/dist/maplibre-gl-worker.mjs?url';
maplibregl.setWorkerUrl(workerUrl);
import 'maplibre-gl/dist/maplibre-gl.css';
import { store, Counties } from './store.js';
import { buildStyle, ATTRIBUTION, NATIONAL_URL } from './basemap.js';
import { isCached, MAP_CACHE, getFile } from './files.js';
import { RISK_COLOR, G, CAT_COLOR, CAT_LABEL, shelterInFlood, shelterTitle, shelterAddress } from './flood.js';

const FEMA = 'https://hazards.fema.gov/arcgis/rest/services/public/NFHL/MapServer/export';
const EMPTY = { type: 'FeatureCollection', features: [] };
const SIG_COLOR = { W: '#ff3b30', Y: '#ff9e1a', A: '#ffe633' };

export class FloodMap {
  constructor(el) { this.el = el; this.zoneMode = localStorage.getItem('fm.zoneMode') || 'auto'; this.drawn = new Set(); }

  async init() {
    const t0 = performance.now();
    // Offline, only archives saved on this device go in the style (the others would only fail to load).
    const counties = store.regions.filter(r => r.manifest.files[`basemap_${r.id}.pmtiles`] && (store.online || store.saved[r.fips]));
    const national = store.online || await isCached(NATIONAL_URL, MAP_CACHE);
    const style = await buildStyle(maplibregl, counties.map(r => ({ id: r.id, url: store.packUrl(r, `basemap_${r.id}.pmtiles`) })), { national });
    const p = store.point;
    this.map = new maplibregl.Map({
      container: this.el, style, center: p ?? [-96.5, 39], zoom: p ? 14 : 3, attributionControl: false, maxPitch: 0,
      dragRotate: false, pitchWithRotate: false, fadeDuration: 0,
    });
    this.map.touchZoomRotate.disableRotation();
    this.map.addControl(new maplibregl.AttributionControl({ compact: false, customAttribution: ATTRIBUTION }), 'bottom-right');
    this.map.addControl(new maplibregl.NavigationControl({ showCompass: false }), 'top-right');
    this.map.addControl(new maplibregl.ScaleControl({ unit: 'imperial' }), 'bottom-left');
    this.map.on('error', e => console.warn('[Flood] map error', e.error?.message ?? e));
    await new Promise(res => this.map.once('load', res));
    this.addLayers();
    this.map.on('click', e => this.click(e));
    this.map.on('zoomend', () => { const z = this.map.getZoom(); this.el.dataset.zoom = z.toFixed(1); });
    this.map.on('idle', () => this.logIdle());
    this.marker = new maplibregl.Marker({ color: '#ff2d55' });
    console.log(`[Flood] map ready in ${Math.round(performance.now() - t0)} ms`);
    this.update();
    store.addEventListener('change', () => this.update());
  }

  addLayers() {
    const m = this.map;
    const src = id => m.addSource(id, { type: 'geojson', data: EMPTY });
    ['states', 'natalerts', 'zones', 'gauges', 'shelters', 'route', 'risky', 'alertsHere'].forEach(src);
    // FEMA NFHL draws zones only at 1:36,112+ (z14); below that ask for a bigger image so it still draws (as iOS).
    const fema = [[11, 12, 2048], [12, 13, 1024], [13, 14, 512], [14, 24, 512]];
    for (const [minz, maxz, px] of fema) {
      m.addSource(`fema${minz}`, { type: 'raster', tileSize: 256, minzoom: minz, maxzoom: Math.min(maxz, 20), attribution: 'FEMA NFHL',
        tiles: [`${FEMA}?bbox={bbox-epsg-3857}&bboxSR=3857&imageSR=3857&size=${px},${px}&format=png32&transparent=true&layers=show:28&f=image`] });
      m.addLayer({ id: `fema${minz}`, type: 'raster', source: `fema${minz}`, minzoom: minz, maxzoom: maxz, paint: { 'raster-opacity': 0.7, 'raster-fade-duration': 0 }, layout: { visibility: 'none' } });
    }
    const riskColor = ['match', ['get', 'k'], ...Object.entries(RISK_COLOR).flat(), '#808080'];
    m.addLayer({ id: 'zones-fill', type: 'fill', source: 'zones', paint: { 'fill-color': riskColor, 'fill-opacity': ['case', ['==', ['get', 'k'], 'moderate'], 0.30, 0.42] } });
    m.addLayer({ id: 'zones-line', type: 'line', source: 'zones', minzoom: 13, paint: { 'line-color': riskColor, 'line-width': 1, 'line-opacity': 0.9 } });
    m.addLayer({ id: 'states', type: 'line', source: 'states', paint: { 'line-color': 'rgba(230,230,230,0.85)', 'line-width': 1.2 } });
    m.addLayer({ id: 'natalerts-fill', type: 'fill', source: 'natalerts', paint: { 'fill-color': ['get', 'c'], 'fill-opacity': 0.18 } });
    m.addLayer({ id: 'natalerts-line', type: 'line', source: 'natalerts', paint: { 'line-color': ['get', 'c'], 'line-width': 2 } });
    m.addLayer({ id: 'route-casing', type: 'line', source: 'route', layout: { 'line-cap': 'round', 'line-join': 'round' }, paint: { 'line-color': '#001a26', 'line-width': 11 } });
    m.addLayer({ id: 'route', type: 'line', source: 'route', layout: { 'line-cap': 'round', 'line-join': 'round' }, paint: { 'line-color': '#33f2ff', 'line-width': 7 } });
    m.addLayer({ id: 'risky', type: 'line', source: 'risky', layout: { 'line-cap': 'round' }, paint: { 'line-color': ['case', ['==', ['get', 'kind'], 'blocked'], '#ff2a1a', '#ff731a'], 'line-width': 8 } });
    m.addLayer({ id: 'gauges', type: 'circle', source: 'gauges', paint: { 'circle-radius': ['interpolate', ['linear'], ['zoom'], 4, 4, 12, 8], 'circle-color': ['get', 'c'], 'circle-stroke-color': '#000', 'circle-stroke-width': 1.5 } });
    m.addLayer({ id: 'shelters', type: 'circle', source: 'shelters', minzoom: 8, paint: { 'circle-radius': ['interpolate', ['linear'], ['zoom'], 8, 4, 14, 9], 'circle-color': ['case', ['get', 'open'], '#1abf59', '#737373'],
      'circle-stroke-color': ['case', ['get', 'flood'], '#ff8c00', '#ffffff'], 'circle-stroke-width': ['case', ['get', 'flood'], 3, 1.5] } });
    m.addLayer({ id: 'shelters-label', type: 'symbol', source: 'shelters', minzoom: 13, layout: { 'text-field': ['get', 'name'], 'text-font': ['NotoSans-Medium'], 'text-size': 12, 'text-offset': [0, 1.2], 'text-anchor': 'top' },
      paint: { 'text-color': '#fff', 'text-halo-color': '#000', 'text-halo-width': 1.5 } });
    m.getSource('states').setData({ type: 'FeatureCollection', features: (store.states ?? []).map(r => ({ type: 'Feature', properties: {}, geometry: { type: 'LineString', coordinates: r } })) });
  }

  setZoneMode(mode) { this.zoneMode = mode; localStorage.setItem('fm.zoneMode', mode); this.update(); }
  get femaOn() { return this.zoneMode === 'fema' || (this.zoneMode === 'auto' && store.online); }

  update() {
    const m = this.map; if (!m?.getSource('zones')) return;
    // zones from every loaded pack
    const loaded = Object.keys(store.regionData).sort().join(',');
    if (loaded !== this.zonesKey) {
      this.zonesKey = loaded;
      const feats = [];
      for (const d of Object.values(store.regionData)) {
        const zs = [...d.zones].sort((a, b) => order(a.risk) - order(b.risk));
        for (const z of zs) feats.push({ type: 'Feature', properties: { k: z.risk, z: z.zone }, geometry: { type: 'Polygon', coordinates: z.rings } });
      }
      m.getSource('zones').setData({ type: 'FeatureCollection', features: feats });
      this.zoneCount = feats.length;
    }
    const fema = this.femaOn;
    for (const z of [11, 12, 13, 14]) m.setLayoutProperty(`fema${z}`, 'visibility', fema ? 'visible' : 'none');
    m.setLayerZoomRange('zones-fill', 0, fema ? 11 : 24);
    m.setLayerZoomRange('zones-line', 13, fema ? 13 : 24);
    // national alerts
    const nk = store.national?.value.fetched;
    if (nk !== this.natKey) {
      this.natKey = nk;
      const fs = [];
      for (const a of store.national?.value.alerts ?? []) for (const r of a.rings) fs.push({ type: 'Feature', properties: { c: SIG_COLOR[a.sig] ?? SIG_COLOR.A, e: a.event }, geometry: { type: 'Polygon', coordinates: [r] } });
      m.getSource('natalerts').setData({ type: 'FeatureCollection', features: fs });
    }
    // gauges: pack gauges (category of now/forecast) + national gauges at action stage or above
    const gk = `${store.gauges?.fetched}|${Object.keys(store.gauges?.value.gauges ?? {}).length}|${store.national?.fetched}`;
    if (gk !== this.gaugeKey) {
      this.gaugeKey = gk;
      const fs = [], seen = new Set();
      for (const g of Object.values(store.gauges?.value.gauges ?? {})) {
        const w = G.worst(g); seen.add(g.lid);
        fs.push({ type: 'Feature', properties: { lid: g.lid, name: g.name, c: CAT_COLOR[w] ?? CAT_COLOR.unknown, cat: CAT_LABEL[w], now: G.latest(g)?.v ?? null }, geometry: { type: 'Point', coordinates: [g.lon, g.lat] } });
      }
      for (const g of store.national?.value.gauges ?? []) if (!seen.has(g.lid)) fs.push({ type: 'Feature', properties: { lid: g.lid, name: g.name, c: CAT_COLOR[g.status] ?? CAT_COLOR.unknown, cat: CAT_LABEL[g.status] ?? g.status, now: g.observed }, geometry: { type: 'Point', coordinates: [g.lon, g.lat] } });
      m.getSource('gauges').setData({ type: 'FeatureCollection', features: fs });
    }
    const sk = `${store.shelters?.fetched}|${store.shelters?.value.shelters.length}`;
    if (sk !== this.shelterKey) {
      this.shelterKey = sk;
      m.getSource('shelters').setData({ type: 'FeatureCollection', features: (store.shelters?.value.shelters ?? []).map(s => ({ type: 'Feature',
        properties: { id: s.id, name: shelterTitle(s), open: !!s.open, flood: shelterInFlood(s), addr: shelterAddress(s), zone: s.fld_zone ?? '' }, geometry: { type: 'Point', coordinates: [s.lon, s.lat] } })) });
    }
    // route
    const r = store.route;
    if (r !== this.routeShown) {
      this.routeShown = r;
      m.getSource('route').setData(r ? { type: 'Feature', properties: {}, geometry: { type: 'LineString', coordinates: r.points } } : EMPTY);
      m.getSource('risky').setData(r ? { type: 'FeatureCollection', features: r.risky.map(x => ({ type: 'Feature', properties: { kind: x.kind }, geometry: { type: 'LineString', coordinates: x.pts } })) } : EMPTY);
      if (r) { const b = new maplibregl.LngLatBounds(); r.points.forEach(p => b.extend(p)); m.fitBounds(b, { padding: 60, duration: 0, maxZoom: 16 }); }
    }
    this.updateInund();
    const p = store.point;
    if (p) { this.marker.setLngLat(p).addTo(m); if (!this.spotKey || this.spotKey !== p.join()) { const first = !this.spotKey; this.spotKey = p.join(); if (!r) m.jumpTo({ center: p, zoom: first ? m.getZoom() : Math.max(m.getZoom(), 13) }); } }
  }

  /** "Forecast flooding": the inundation map image for the current/forecast level (blue), per library, plus a legend row. */
  async updateInund() {
    const key = `${Object.keys(store.regionData).sort()}|${store.gauges?.fetched}|${store.pinnedNow}`;
    if (key === this.inundKey || this.inundBusy) return;
    this.inundBusy = true; this.inundKey = key;
    try {
      const layers = await store.inundLayers();
      const m = this.map;
      for (const id of this.inundIds ?? []) { if (m.getLayer(id)) m.removeLayer(id); if (m.getSource(id)) m.removeSource(id); }
      this.inundIds = [];
      let shown = 0;
      for (const l of layers) {
        if (l.index < 0 || !l.url || l.bbox?.length !== 4) continue;
        const blob = await getFile(l.url, { as: 'blob' }).catch(() => null); // from the device when saved
        if (!blob) continue;
        const [w, s, e, n] = l.bbox, id = `inund-${l.id}`;
        m.addSource(id, { type: 'image', url: URL.createObjectURL(blob), coordinates: [[w, n], [e, n], [e, s], [w, s]] });
        m.addLayer({ id, type: 'raster', source: id, paint: { 'raster-opacity': 0.75, 'raster-fade-duration': 0 } }, 'natalerts-fill');
        this.inundIds.push(id); shown++;
      }
      console.log(`[Flood] map forecast flooding layers=${shown} [${layers.map(l => `${l.sourceId}@${l.levelText}`).join(', ')}]`);
      const c = store.point && Counties.at(store.point);
      const here = layers.find(l => c && l.rid === `c${c.fips}`);
      this.legend ??= Object.assign(document.createElement('div'), { className: 'legend' });
      this.el.appendChild(this.legend);
      this.legend.innerHTML = `<details><summary class="lg-title">Legend · forecast flooding</summary><div><span class="sw" style="background:#2878ff"></span>${here ? `${esc(here.note)} → ${esc(here.levelText)}` : 'inundation map (where available)'}</div>
        <div><span class="sw" style="background:#338cff;opacity:.6"></span>FEMA 100-year zone</div><div><span class="sw" style="background:#ff2a1a"></span>route part forecast underwater / blocked</div></details>`;
      this.inundShown = shown;
    } catch (e) { console.warn('[Flood] forecast flooding layer failed', e.message); }
    finally { this.inundBusy = false; }
  }

  click(e) {
    const f = this.map.queryRenderedFeatures(e.point, { layers: ['shelters', 'gauges'] })[0];
    if (f) {
      const pr = f.properties;
      const html = f.layer.id === 'shelters'
        ? `<b>${esc(pr.name)}</b><br>${esc(pr.addr)}<br>${pr.open ? 'OPEN (FEMA)' : 'Designated shelter · not reported open'}${pr.flood ? '<br><b style="color:#ff8c00">FEMA lists this site in a flood or surge area' + (pr.zone ? ` (zone ${esc(pr.zone)})` : '') + '</b>' : ''}`
        : `<b>${esc(pr.name)}</b><br>${esc(pr.cat)}${pr.now != null && pr.now !== 'null' ? ` · gauge stage ${(+pr.now).toFixed(1)} ft` : ''}`;
      new maplibregl.Popup({ closeButton: true, maxWidth: '280px' }).setLngLat(e.lngLat).setHTML(html).addTo(this.map);
      return;
    }
    this.onPick?.([e.lngLat.lng, e.lngLat.lat]);
  }

  jump(p, zoom) { this.map?.jumpTo({ center: p, zoom: zoom ?? this.map.getZoom() }); }
  resize() { this.map?.resize(); }

  /** Logs what is on screen (the offline check reads this). */
  logIdle() {
    const m = this.map;
    const q = ids => m.queryRenderedFeatures({ layers: ids.filter(id => m.getLayer(id)) }).length;
    const z = m.getZoom();
    const near = store.regions.find(r => { const c = m.getCenter(); return c.lng >= r.bbox[0] && c.lng <= r.bbox[2] && c.lat >= r.bbox[1] && c.lat <= r.bbox[3]; });
    const basemapIds = m.getStyle().layers.filter(l => /(_roads_|_water|_buildings|_earth)/.test(l.id)).map(l => l.id);
    this.stats = { zoom: +z.toFixed(1), basemap: q(basemapIds), zones: q(['zones-fill']), route: q(['route']), risky: q(['risky']), shelters: q(['shelters']), gauges: q(['gauges']),
      fema: this.femaOn && z >= 11, inund: this.inundShown ?? 0, source: near && z >= 6 ? `pmtiles(${near.id})` : 'national', online: store.online };
    const key = JSON.stringify(this.stats);
    if (key !== this.lastStats) { this.lastStats = key; console.log(`[Flood] map drawn ${key}`); }
  }
}

const order = k => ({ water: 0, minimal: 1, undetermined: 2, moderate: 3, high: 4, floodway: 5, high_coastal: 6 }[k] ?? 0);
const esc = s => String(s ?? '').replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
