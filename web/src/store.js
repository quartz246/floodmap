// App state: the port of Store.swift + PackManager + Router (page side). County packs come from Firebase Hosting
// (/packs/<fips>/v<n>/…) and are kept in Cache Storage; the global snapshot (alerts, gauges, tides, shelters,
// national layers, guidance, demo places) ships inside the app shell; live feeds replace it when online.
import { Geo, When, fmt } from './util.js';
import { Depth, Say } from './say.js';
import { RegionData, report as buildReport, G, catRank, shelterInZone, shelterTitle } from './flood.js';
import { getFile, isCached, PACK_CACHE, MAP_CACHE } from './files.js';
import { kv } from './kv.js';
import * as Live from './live.js';
import { googleURL } from './router-core.js';
import { states as inundStates } from './inundation.js';
import { saveAssets, NATIONAL_URL } from './basemap.js';

import { DATA, HOST } from './paths.js';
export { DATA, HOST };

export const settings = {
  model_cloud: 'gemini-3.5-flash-lite',
  routing: { sfha: 6, floodway: 20, below_water: 50, warning_sfha_blocked: 1, gauge_radius_m: 2000 },
};

export const Counties = {
  list: [
    { fips: '34017', name: 'Hudson County, NJ', bbox: [-74.166, 40.643, -73.984, 40.823] },
    { fips: '42101', name: 'Philadelphia County, PA', bbox: [-75.2803, 39.867, -74.9558, 40.1379] },
    { fips: '34009', name: 'Cape May County, NJ', bbox: [-75.06, 38.85, -74.54, 39.33] },
    { fips: '34035', name: 'Somerset County, NJ', bbox: [-74.80, 40.40, -74.46, 40.78] },
  ],
  contains: (c, p) => p[0] >= c.bbox[0] && p[0] <= c.bbox[2] && p[1] >= c.bbox[1] && p[1] <= c.bbox[3],
  at(p) { return Counties.list.find(c => Counties.contains(c, p)) ?? null; },
  ugc: c => (c.fips.startsWith('34') ? 'NJC' : c.fips.startsWith('42') ? 'PAC' : '??C') + c.fips.slice(-3),
  regionFips: { philadelphia: '42101', hoboken: '34017', oceancity: '34009', manville: '34035' },
};

const fed = (value, origin) => (value ? { value, fetched: When.parse(value.fetched), origin } : null);

class Store extends EventTarget {
  constructor() {
    super();
    this.presets = [];
    this.index = null;           // hosted packs/manifest.json
    this.regions = [];
    this.regionData = {};
    this.loading = new Set();
    this.spot = { type: 'gps' };
    this.gps = null; this.gpsDenied = false;
    this.report = null;
    this.scenario = 'base';
    this.online = navigator.onLine;
    this.liveGround = {};
    this.pointCodes = null;
    this.places = [];
    this.route = null; this.routeBusy = false; this.routeError = null;
    this.saved = JSON.parse(localStorage.getItem('fm.saved') || '{}');
    this.packNote = '';
    this.downloading = new Set();
    this.lastRefresh = null; this.lastResult = '';
    this.worker = new Worker(new URL('./router-worker.js', import.meta.url), { type: 'module' });
    this.wseq = 0; this.wpending = new Map();
    this.worker.onmessage = ({ data }) => { const p = this.wpending.get(data.id); if (p) { this.wpending.delete(data.id); data.ok ? p.res(data.v) : p.rej(new Error(data.v)); } };
    addEventListener('online', () => { this.online = true; console.log('[Flood] network ONLINE'); this.emit(); if (!this.liveOff) this.refreshAll('network back'); });
    addEventListener('offline', () => { this.online = false; this.logOfflineAges(); this.emit(); });
  }

  emit(what = 'change') { this.dispatchEvent(new Event(what)); }
  call(cmd, extra) { const id = ++this.wseq; return new Promise((res, rej) => { this.wpending.set(id, { res, rej }); this.worker.postMessage({ id, cmd, ...extra }); }); }

  // ---------- start ----------

  async start() {
    const t0 = performance.now();
    const [places, guidance, gauges, tides, alerts, shelters, national, states, elevCheck] = await Promise.all(
      ['places', 'guidance', 'gauges', 'tides', 'alerts', 'shelters', 'national', 'us_states', 'elev_check'].map(n => getFile(`${DATA}${n}.json`, { cache: 'fm-shell-data', immutable: false }).catch(() => null)));
    this.presets = places?.places ?? [];
    this.guidance = guidance; this.states = states?.rings ?? [];
    this.elevCheck = elevCheck?.regions ?? {};
    this.gauges = fed(gauges, 'pack snapshot'); this.tides = fed(tides, 'pack snapshot'); this.alerts = fed(alerts, 'pack snapshot');
    this.shelters = fed(shelters, 'pack snapshot'); this.national = fed(national, 'pack snapshot');
    // Test params: ?live=0 keeps the shipped snapshot (no live fetch, no saved copies); ?now=snapshot|ISO pins the
    // clock used for the inundation level (forecast crest from that time on).
    const qp = new URLSearchParams(location.search);
    this.liveOff = qp.get('live') === '0';
    if (!this.liveOff) await this.loadCache();
    else this.places = (await kv.get('places'))?.value ?? [];
    const pin = qp.get('now');
    if (pin) this.pinnedNow = pin === 'snapshot' ? this.gauges?.fetched ?? null : When.parse(pin);
    if (this.pinnedNow) console.log(`[Flood] clock pinned to ${this.pinnedNow.toISOString()} for the inundation level`);
    try {
      this.index = await getFile(`${HOST}packs/manifest.json`, { immutable: false });
    } catch (e) { console.warn('[Flood] pack index unavailable', e.message); }
    this.regions = Object.values(this.index?.packs ?? {}).sort((a, b) => a.fips.localeCompare(b.fips))
      .map(m => ({ id: m.rid, fips: m.fips, name: m.name, bbox: m.bbox, state: m.name.slice(-2), manifest: m }));
    const s = localStorage.getItem('fm.spot');
    if (s?.startsWith('preset:')) { const pr = this.presets.find(p => p.id === s.slice(7)); if (pr) this.spot = { type: 'preset', preset: pr }; }
    else if (s?.startsWith('pin:')) { const [la, lo] = s.slice(4).split(',').map(Number); if (Number.isFinite(la)) this.spot = { type: 'pin', p: [lo, la] }; }
    console.log(`[Flood] start: ${this.presets.length} demo places, ${this.regions.length} hosted packs, gauges ${Object.keys(this.gauges?.value.gauges ?? {}).length} alerts ${this.alerts?.value.alerts.length ?? 0} shelters ${this.shelters?.value.shelters.length ?? 0} in ${When.ms(t0)} ms`);
    for (const r of this.regions) if (this.saved[r.fips]) this.mergePackFeeds(r);
    this.refreshReport('start');
    if (this.online && !this.liveOff) this.refreshAll('launch');
  }

  async loadCache() {
    for (const name of ['alerts', 'gauges', 'tides', 'shelters', 'national']) {
      const got = await kv.get('live:' + name);
      if (!got) continue;
      const at = new Date(got.fetched);
      const cur = this[name];
      if (cur?.fetched && cur.fetched >= at) continue;
      console.log(`[Flood] cache ${name} from this device, fetched ${When.short(at)} (${When.age(at)})`);
      this[name] = { value: got.value, fetched: at, origin: 'saved on device' };
    }
    const g = await kv.get('live:ground');
    for (const [k, v] of Object.entries(g?.value ?? {})) this.liveGround[k] = { ft: v, source: 'USGS 1 m lidar (EPQS, saved on this device)', live: true, fetched: null, note: 'point value from the 1 m 3DEP model' };
    this.pointCodes = (await kv.get('live:pointcodes'))?.value ?? null;
    this.places = (await kv.get('places'))?.value ?? [];
  }

  // ---------- where am I ----------

  get point() {
    if (this.spot.type === 'gps') return this.gps;
    if (this.spot.type === 'preset') return [this.spot.preset.lon, this.spot.preset.lat];
    return this.spot.p;
  }
  get spotLabel() {
    if (this.spot.type === 'gps') return this.gps ? 'My location' : this.gpsDenied ? 'Location off' : 'Finding you…';
    if (this.spot.type === 'preset') return this.spot.preset.name;
    return this.spot.name ?? 'Dropped pin';
  }
  setSpot(spot) {
    this.spot = spot;
    localStorage.setItem('fm.spot', spot.type === 'preset' ? `preset:${spot.preset.id}` : spot.type === 'pin' ? `pin:${spot.p[1]},${spot.p[0]}` : 'gps');
    console.log(`[Flood] spot = ${this.spotLabel}`);
    if (spot.type === 'gps') this.startGPS();
    this.refreshReport('spot');
  }
  startGPS() {
    if (this.gpsWatch != null || !navigator.geolocation) return;
    this.gpsWatch = navigator.geolocation.watchPosition(pos => {
      if (pos.coords.accuracy > 200) return;
      const first = !this.gps;
      this.gps = [pos.coords.longitude, pos.coords.latitude]; this.gpsDenied = false;
      if (first) console.log(`[Flood] gps fix ${this.gps[1].toFixed(4)},${this.gps[0].toFixed(4)} ±${Math.round(pos.coords.accuracy)} m`);
      if (this.spot.type === 'gps') this.refreshReport('gps');
    }, err => { this.gpsDenied = true; console.log('[Flood] location denied/unavailable: use a demo place', err.message); this.emit(); }, { enableHighAccuracy: true, maximumAge: 30000 });
  }

  regionFor(p) {
    const inside = pad => this.regions.find(r => p[0] >= r.bbox[0] - pad && p[0] <= r.bbox[2] + pad && p[1] >= r.bbox[1] - pad && p[1] <= r.bbox[3] + pad);
    return inside(0) ?? inside(0.01) ?? null;
  }
  /** Resolves once the pack for the current spot is loaded (or there is none / it failed). */
  async whenLoaded(ms = 30000) {
    const t0 = Date.now();
    for (;;) {
      const r = this.currentRegion;
      if (!r || this.regionData[r.id] || (!this.loading.has(r.id) && Date.now() - t0 > 1000) || Date.now() - t0 > ms) return;
      await new Promise(res => setTimeout(res, 100));
    }
  }
  get currentRegion() { const p = this.point; return p ? this.regionFor(p) : null; }

  packUrl(r, name) { return `${HOST}${r.manifest.base ?? `packs/${r.fips}/v${r.manifest.version}/`}${name}`; }

  async ensureLoaded(r) {
    if (this.regionData[r.id] || this.loading.has(r.id)) return;
    this.loading.add(r.id); this.emit();
    const t0 = performance.now();
    try {
      const f = n => this.packUrl(r, n);
      const [zonesRaw, bfeRaw, elevHeader, elevBuf] = await Promise.all([
        getFile(f(`zones_${r.id}.json`)), getFile(f(`bfe_${r.id}.json`)).catch(() => null),
        getFile(f(`elev_${r.id}.json`)).catch(() => null), getFile(f(`elev_${r.id}.bin`), { as: 'buf' }).catch(() => null)]);
      const d = new RegionData({ region: r, zonesRaw, bfeRaw, elevHeader, elevBuf, elevCheck: this.elevCheck[r.id] });
      this.regionData[r.id] = d;
      this.mergePackFeeds(r);
      console.log(`[Flood] pack region ${r.id} loaded: ${d.zones.length} zones, ${d.bfe.length} BFE lines, elev ${d.elev ? `${d.elev.w}x${d.elev.h}@${d.elev.resM}m` : 'none'} in ${When.ms(t0)} ms`);
    } catch (e) {
      console.warn(`[Flood] pack region ${r.id} failed: ${e.message}`);
      this.packNote = `${r.name}: ${e.message}`;
    } finally {
      this.loading.delete(r.id);
      this.refreshReport('region loaded', true);
    }
  }

  /** County pack gauges and shelters join the snapshot (Store.packInstalled). */
  async mergePackFeeds(r) {
    try {
      const [g, sf] = await Promise.all([getFile(this.packUrl(r, `gauges_${r.id}.json`)).catch(() => null), getFile(this.packUrl(r, `shelters_${r.id}.json`)).catch(() => null)]);
      if (g && this.gauges) { for (const [k, v] of Object.entries(g.gauges)) if (!this.gauges.value.gauges[k]) this.gauges.value.gauges[k] = v; this.gauges.value.regions[r.id] = Object.keys(g.gauges); }
      if (sf && this.shelters) { const have = new Set(this.shelters.value.shelters.map(s => s.id)); this.shelters.value.shelters.push(...sf.shelters.filter(s => !have.has(s.id))); }
      this.emit();
    } catch { /* offline and not saved */ }
  }

  refreshReport(reason, force = false) {
    const p = this.point;
    if (!p) { this.report = null; this.emit(); return; }
    if (!force && reason === 'gps' && this.lastReportPoint && Geo.dist(this.lastReportPoint, p) < 15 && this.report) return;
    const reg = this.regionFor(p);
    if (reg && !this.regionData[reg.id]) this.ensureLoaded(reg);
    const data = reg ? this.regionData[reg.id] : null;
    const key = groundKey(p);
    const pinned = this.pinnedGround(p);
    let ground = pinned ?? this.liveGround[key] ?? null;
    if (!pinned && ground) {
      const grid = data?.elev?.sample(p[0], p[1]);
      if (grid != null && Math.abs(ground.ft - grid) >= 0.3) ground = { ...ground, updatedFrom: grid };
    }
    this.report = buildReport({ p, label: this.spotLabel, data, gauges: this.gauges?.value, liveGround: ground });
    this.lastReportPoint = p;
    if (this.online && !pinned && !this.liveGround[key]) this.fetchGround(p);
    this.emit();
  }

  pinnedGround(p) {
    if (this.spot.type === 'preset' && this.spot.preset.ground_1m != null) {
      const at = When.parse(this.spot.preset.ground_at);
      return { ft: this.spot.preset.ground_1m, source: `USGS 1 m lidar (EPQS), pinned ${at ? When.short(at) : ''}`, live: false, fetched: at, note: 'same value online and offline' };
    }
    const sp = this.placeAt(p);
    if (sp?.ground1m != null) return { ft: sp.ground1m, source: 'USGS 1 m lidar (EPQS), pinned for this saved place', live: false, fetched: sp.groundAt ? new Date(sp.groundAt) : null, note: 'same value online and offline' };
    return null;
  }

  async fetchGround(p) {
    const key = groundKey(p);
    this.groundInFlight ??= new Set();
    if (this.groundInFlight.has(key)) return;
    this.groundInFlight.add(key);
    const v = await Live.fetchGround(p);
    this.groundInFlight.delete(key);
    if (v == null) return;
    this.liveGround[key] = { ft: v, source: 'USGS 1 m lidar (EPQS, looked up online)', live: true, fetched: new Date(), note: 'point value from the 1 m 3DEP model' };
    const all = {}; for (const [k, g] of Object.entries(this.liveGround)) if (g.live) all[k] = g.ft;
    kv.set('live:ground', { fetched: new Date().toISOString(), value: all });
    this.pinGround(p, v);
    this.refreshReport('epqs', true);
  }

  // ---------- alerts, shelters ----------

  get activeAlerts() { return (this.alerts?.value.alerts ?? []).filter(a => { const e = When.parse(a.ends) ?? When.parse(a.expires); return !e || e > new Date(); }); }
  get alertsHere() {
    const codes = new Set();
    if (this.spot.type === 'preset') [this.spot.preset.zone, this.spot.preset.county].filter(Boolean).forEach(c => codes.add(c));
    const r = this.currentRegion;
    if (r) this.presets.filter(p => p.region === r.id || Counties.regionFips[p.region] === r.fips).forEach(p => [p.zone, p.county].filter(Boolean).forEach(c => codes.add(c)));
    (this.pointCodes ?? []).forEach(c => codes.add(c));
    const p = this.point; const c = p && Counties.at(p); if (c) codes.add(Counties.ugc(c));
    return this.activeAlerts.filter(a => a.ugc.some(u => codes.has(u)));
  }
  get warningCounties() {
    const out = new Set();
    for (const a of this.activeAlerts) {
      if (!/flood/i.test(a.event) || !/warning/i.test(a.event)) continue;
      for (const c of Counties.list) if (a.ugc.includes(Counties.ugc(c)) || a.area.toLowerCase().includes(c.name.split(' County')[0].toLowerCase())) out.add(c.fips);
    }
    return out;
  }
  nearestShelters(n = 5) {
    const p = this.point, s = this.shelters?.value.shelters;
    if (!p || !s) return [];
    return s.map(x => [x, Geo.dist(p, [x.lon, x.lat])]).sort((a, b) => (a[0].open !== b[0].open ? (a[0].open ? -1 : 1) : a[1] - b[1])).slice(0, n);
  }

  // ---------- routing (worker) ----------

  /** Road graphs: every county pack saved on this device plus the counties of both ends. */
  routePacks(pts) {
    const want = new Set(Object.keys(this.saved));
    for (const p of pts) { const r = this.regionFor(p); if (r) want.add(r.fips); }
    return this.regions.filter(r => want.has(r.fips)).map(r => ({ rid: r.id, roadsUrl: this.packUrl(r, `roads_${r.id}.bin`), searchUrl: this.packUrl(r, `search_${r.id}.json`) }));
  }

  rules(p) {
    const rc = settings.routing;
    const r = { sfha: rc.sfha ?? 6, floodway: rc.floodway ?? 20, blockedFactor: 1000, warningCounty: false, hotGauges: [], gaugeRadius: rc.gauge_radius_m ?? 2000, waterLevels: [] };
    const c = Counties.at(p);
    if ((rc.warning_sfha_blocked ?? 1) > 0 && c && this.warningCounties.has(c.fips)) r.warningCounty = true;
    for (const g of Object.values(this.gauges?.value.gauges ?? {})) {
      const pt = [g.lon, g.lat];
      const w = G.worst(g);
      if (catRank(w) >= catRank('minor') && w !== 'unknown') r.hotGauges.push(pt);
      const lv = [G.latest(g)?.v, G.crest(g)?.v].filter(v => v != null);
      if (lv.length) { const nav = G.navd88(g, Math.max(...lv)); if (nav != null) r.waterLevels.push([pt, nav, !!g.tidal]); }
    }
    return r;
  }

  async routeTo({ from, fromName, to, toName, mode = 'drive', setCurrent = true }) {
    this.routeBusy = true; this.routeError = null; this.emit();
    try {
      const packs = this.routePacks([from, to]);
      const { libs, note } = await this.inundation(packs.map(p => p.rid), from);
      const res = await this.call('route', { packs, inund: libs, req: { from, fromName, to, toName, mode, rules: this.rules(from) } });
      if (!res || res.error) {
        this.routeError = res?.error ?? `No ${mode === 'drive' ? 'driving' : 'walking'} route found between these points on the saved road map.`;
        console.warn(`[Flood] route to ${toName} mode=${mode} failed: ${this.routeError}`);
        return null;
      }
      res.inundNote = note;
      res.summary = routeSay(res);
      res.google = googleURL(res);
      if (setCurrent) { this.route = res; }
      console.log(`[Flood] route${setCurrent ? '' : ' candidate'} to ${toName} mode=${mode} mi=${fmt(res.meters / 1609.344, 2)} min=${fmt(res.seconds / 60, 1)} blocked_edges=${res.blockedUsed} zone_edges=${res.zoneUsed} avoided_zone_edges=${res.avoided} underwater_avoided=${res.underwaterAvoided} underwater_used=${res.underwaterUsed} inund=${res.inundNote || 'none'} steps=${res.steps.length} ms=${res.ms}`);
      return res;
    } catch (e) { this.routeError = e.message; return null; } finally { this.routeBusy = false; this.emit(); }
  }

  /** Shelters ranked for the picker and the nearest-shelter answer (Router.rankShelters): open > designated > full,
   * then safe-route time. Sites in a FEMA high-risk zone are never picked under an active warning unless nothing
   * else is reachable, and otherwise count triple time. */
  async rankShelters(p, mode = 'drive', limit = 8) {
    const all = this.shelters?.value.shelters ?? [];
    const status = s => (s.open ? 0 : (s.status ?? '').toUpperCase().includes('FULL') ? 2 : 1);
    const d = s => Geo.dist(p, [s.lon, s.lat]);
    const cands = [...all].sort((a, b) => d(a) - d(b)).slice(0, limit + 4);
    const c = Counties.at(p);
    const warned = c ? this.warningCounties.has(c.fips) : false;
    const out = [];
    for (const s of cands) {
      const label = shelterTitle(s) + (s.open ? ' (open)' : ' (designated shelter, not reported open)');
      const r = await this.routeTo({ from: p, fromName: this.spotLabel, to: [s.lon, s.lat], toName: label, mode, setCurrent: false });
      if (r) out.push({ shelter: s, route: r });
    }
    const dry = out.filter(x => !shelterInZone(x.shelter)).map(x => x.route.seconds);
    const nearestDry = dry.length ? Math.min(...dry) : null;
    this.lastSkippedInZone = out.filter(x => shelterInZone(x.shelter) && x.route.seconds < (nearestDry ?? 0)).length;
    const key = x => [shelterInZone(x.shelter) && warned && nearestDry != null ? 1 : 0, status(x.shelter), x.route.seconds * (shelterInZone(x.shelter) ? 3 : 1)];
    out.sort((a, b) => { const ka = key(a), kb = key(b); return ka[0] - kb[0] || ka[1] - kb[1] || ka[2] - kb[2]; });
    console.log(`[Flood] shelters ranked n=${out.length} warning=${warned} in_zone=${out.filter(x => shelterInZone(x.shelter)).length} skipped_closer_in_zone=${this.lastSkippedInZone} first=${out[0] ? shelterTitle(out[0].shelter) : '-'}`);
    return out.slice(0, limit);
  }

  async routeToNearestShelter(p, fromName, mode = 'drive') {
    const ranked = await this.rankShelters(p, mode, 4);
    const top = ranked[0];
    if (!top) return null;
    const best = top.route;
    const c = Counties.at(p);
    const warned = c ? this.warningCounties.has(c.fips) : false;
    const k = this.lastSkippedInZone;
    best.shelter = top.shelter;
    best.why = (warned ? 'Nearest shelter by safe route under the active flood warning (flood-zone roads count as blocked).' : 'Nearest shelter by safe route.')
      + (k > 0 ? ` Skipped ${k} closer site${k === 1 ? '' : 's'} in a FEMA flood zone.` : '')
      + (shelterInZone(top.shelter) ? ` Warning: this site is in flood zone ${top.shelter.fld_zone ?? 'A'}${warned ? '; no reachable site outside the flood zone was found' : ''}.` : '');
    best.summary = routeSay(best);
    this.route = best; this.emit();
    console.log(`[Flood] route to ${best.toName} (chosen) mode=${mode} mi=${fmt(best.meters / 1609.344, 2)} min=${fmt(best.seconds / 60, 1)} underwater_used=${best.underwaterUsed} underwater_avoided=${best.underwaterAvoided} blocked_edges=${best.blockedUsed}`);
    console.log(`[Flood] nearest shelter by safe route: ${best.toName} ${fmt(best.seconds / 60, 1)} min zone=${top.shelter.fld_zone ?? 'not checked'}`);
    return best;
  }

  /** FEMA zone at any point covered by a loaded region (destinations, shelters without a pack check). */
  zoneAt(p) {
    for (const r of this.regions) {
      if (p[0] >= r.bbox[0] && p[0] <= r.bbox[2] && p[1] >= r.bbox[1] && p[1] <= r.bbox[3]) { const z = this.regionData[r.id]?.zoneAt(p); if (z) return z; }
    }
    return null;
  }

  /** "Now" for the inundation level: the clock, or pinned (?now=snapshot / ISO time) for reproducible tests. */
  get now() { return this.pinnedNow ?? new Date(); }

  /** Inundation libraries (docs/PACK_FORMAT.md §13) of these counties with the current level per source, and the
   * note for the spot's county ("NOAA coastal inundation map, The Battery forecast 6.9 ft"). */
  async inundation(rids, p) {
    const libs = [], notes = [];
    const spotRid = (c => (c ? `c${c.fips}` : null))(Counties.at(p));
    for (const rid of rids) {
      const r = this.regions.find(x => x.id === rid);
      if (!r?.manifest.files[`inund_${rid}.json`]) continue;
      let lib;
      try { lib = await getFile(this.packUrl(r, `inund_${rid}.json`)); } catch { continue; }
      const st = inundStates(lib, this.gauges?.value.gauges, this.now);
      libs.push({ rid, sources: st.map(x => ({ id: x.source.id, gauge: x.source.gauge, index: x.index, water: x.water, levelText: x.levelText, nLevels: x.source.levels.length,
        edgesUrl: this.packUrl(r, x.source.edges_file), lowUrl: x.source.lowlying_file ? this.packUrl(r, x.source.lowlying_file) : null })) });
      if (rid === spotRid) st.forEach(x => notes.push(`${x.label}, ${x.gaugeText}`));
    }
    return { libs, note: notes[0] ?? '' };
  }

  /** Current inundation image per library for the map's "Forecast flooding" layer (loaded packs only). */
  async inundLayers() {
    const out = [];
    for (const r of this.regions) {
      if (!this.regionData[r.id] || !r.manifest.files[`inund_${r.id}.json`]) continue;
      let lib; try { lib = await getFile(this.packUrl(r, `inund_${r.id}.json`)); } catch { continue; }
      for (const st of inundStates(lib, this.gauges?.value.gauges, this.now)) {
        out.push({ id: `${r.id}-${st.source.id}`, rid: r.id, index: st.index, levelText: st.levelText, note: `${st.label}, ${st.gaugeText}`,
          url: st.image ? this.packUrl(r, st.image) : null, bbox: st.source.image_bbox, sourceId: st.source.id });
      }
    }
    return out;
  }

  clearRoute() { this.route = null; this.emit(); }

  async find(q, limit = 25) {
    const s = q.trim().toLowerCase();
    if (!s) return [];
    const out = [];
    const parts = s.split(',').map(x => parseFloat(x.trim()));
    if (parts.length === 2 && parts.every(Number.isFinite) && Math.abs(parts[0]) <= 90) out.push({ name: `${parts[0].toFixed(5)}, ${parts[1].toFixed(5)}`, kind: 'coordinates', p: [parts[1], parts[0]] });
    for (const p of this.places) if (p.name.toLowerCase().includes(s)) out.push({ name: p.name, kind: 'saved place', p: [p.lon, p.lat] });
    for (const p of this.presets) if (p.name.toLowerCase().includes(s) || p.id.includes(s)) out.push({ name: p.name, kind: 'demo place', p: [p.lon, p.lat] });
    if (s.includes('shelter')) for (const [sh] of this.nearestShelters(5)) out.push({ name: shelterTitle(sh), kind: sh.open ? 'open shelter' : 'designated shelter', p: [sh.lon, sh.lat] });
    const pts = [this.point].filter(Boolean);
    try { out.push(...await this.call('search', { packs: this.routePacks(pts), q, limit })); } catch (e) { console.warn('[Flood] search failed', e.message); }
    return out.slice(0, limit);
  }

  async resolve(text) {
    const t = text.toLowerCase();
    if ((t === 'here' || t === 'me' || t.includes('my location') || t.includes('current')) && this.point) return { name: this.spotLabel, kind: 'spot', p: this.point };
    const pr = this.presets.find(p => p.id === t);
    if (pr) return { name: pr.name, kind: 'demo place', p: [pr.lon, pr.lat] };
    return (await this.find(text, 1))[0] ?? null;
  }

  // ---------- saved places (kept on the device; synced to Firestore by cloud.js) ----------

  placeAt(p) { return this.places.find(x => Geo.dist([x.lon, x.lat], p) < 5) ?? null; }
  savePlace(name, p) {
    const c = Counties.at(p);
    const place = { id: crypto.randomUUID(), name, lat: p[1], lon: p[0], fips: c?.fips ?? null, created: new Date().toISOString(), ground1m: null, groundAt: null };
    const lg = this.liveGround[groundKey(p)];
    if (lg?.live) { place.ground1m = lg.ft; place.groundAt = (lg.fetched ?? new Date()).toISOString(); }
    else if (this.spot.type === 'preset' && this.spot.preset.ground_1m != null && Geo.dist(p, [this.spot.preset.lon, this.spot.preset.lat]) < 5) { place.ground1m = this.spot.preset.ground_1m; place.groundAt = this.spot.preset.ground_at; }
    this.places.push(place); this.persistPlaces();
    this.dispatchEvent(new CustomEvent('place-saved', { detail: place }));
    console.log(`[Flood] place saved ${name} county=${place.fips ?? 'none'}`);
    return place;
  }
  removePlace(id) { this.places = this.places.filter(p => p.id !== id); this.persistPlaces(); this.dispatchEvent(new CustomEvent('place-removed', { detail: id })); }
  pinGround(p, ft) {
    const pl = this.places.find(x => Geo.dist([x.lon, x.lat], p) < 5 && x.ground1m == null);
    if (!pl) return;
    pl.ground1m = ft; pl.groundAt = new Date().toISOString(); this.persistPlaces();
    this.dispatchEvent(new CustomEvent('place-saved', { detail: pl }));
  }
  mergeRemotePlaces(remote) {
    const by = new Map(this.places.map(p => [p.id, p]));
    for (const r of remote) by.set(r.id, { ...by.get(r.id), ...r });
    this.places = [...by.values()].sort((a, b) => (a.created < b.created ? -1 : 1));
    this.persistPlaces(); console.log(`[Flood] places synced n=${this.places.length}`);
  }
  persistPlaces() { kv.set('places', { value: this.places }); this.emit(); }

  // ---------- offline packs ----------

  /** Save one county for airplane mode: every pack file plus the county's OSM basemap archive. */
  async savePack(fips, { withNational = false } = {}) {
    const r = this.regions.find(x => x.fips === fips);
    if (!r || this.downloading.has(fips)) return false;
    this.downloading.add(fips); this.emit();
    const t0 = performance.now();
    let bytes = 0;
    try {
      const names = Object.keys(r.manifest.files).sort();
      let i = 0;
      for (const n of names) {
        this.packNote = `${r.name}: ${++i}/${names.length} ${n}`; this.emit();
        const b = await getFile(this.packUrl(r, n), { as: 'blob' });
        bytes += b.size;
      }
      this.packNote = `${r.name}: map style, fonts${withNational ? ', USA overview map' : ''}…`; this.emit();
      await saveAssets();
      if (withNational) bytes += await saveWhole(NATIONAL_URL);
      this.saved[fips] = { version: r.manifest.version, at: new Date().toISOString(), bytes, national: withNational };
      localStorage.setItem('fm.saved', JSON.stringify(this.saved));
      this.packNote = `${r.name} saved on this device (${(bytes / 1048576).toFixed(1)} MB)`;
      console.log(`[Flood] pack ${fips} v${r.manifest.version} saved ${names.length} files ${Math.round(bytes / 1024)} KB in ${When.ms(t0)} ms`);
      this.mergePackFeeds(r);
      return true;
    } catch (e) {
      this.packNote = `${r.name}: download failed (${e.message})`;
      console.warn(`[Flood] pack ${fips} failed: ${e.message}`);
      return false;
    } finally { this.downloading.delete(fips); this.emit(); }
  }

  async removePack(fips) {
    const r = this.regions.find(x => x.fips === fips); if (!r) return;
    const c = await caches.open(PACK_CACHE);
    for (const n of Object.keys(r.manifest.files)) await c.delete(this.packUrl(r, n));
    delete this.saved[fips]; localStorage.setItem('fm.saved', JSON.stringify(this.saved));
    this.packNote = `${r.name} removed from this device`; this.emit();
  }

  async packStatus(fips) {
    const r = this.regions.find(x => x.fips === fips); if (!r) return null;
    let have = 0;
    for (const n of Object.keys(r.manifest.files)) if (await isCached(this.packUrl(r, n))) have++;
    return { have, total: Object.keys(r.manifest.files).length, national: await isCached(NATIONAL_URL, MAP_CACHE) };
  }

  // ---------- live feeds ----------

  async refreshAll(reason) {
    if (this.refreshing) return;
    this.refreshing = true; this.emit();
    const t0 = performance.now();
    console.log(`[Flood] live refresh start (${reason})`);
    const [alerts, gauges, tides, shelters, national] = await Promise.all([
      Live.fetchAlerts(), Live.fetchGauges(this.gauges?.value), Live.fetchTides(this.tides?.value), Live.fetchOpenShelters(this.shelters?.value, this.regions), Live.fetchNational()]);
    const now = new Date(), ok = [], bad = [];
    const put = (name, v, label) => { if (v) { this[name] = { value: v, fetched: now, origin: 'live' }; kv.set('live:' + name, { fetched: now.toISOString(), value: v }); ok.push(label); } else bad.push(name); };
    put('alerts', alerts, `alerts ${alerts?.alerts.length}`);
    put('gauges', gauges?.[0], `gauges ${gauges?.[1]}`);
    put('tides', tides?.[0], `tides ${tides?.[1]}`);
    put('shelters', shelters, `shelters open ${shelters?.open_now}`);
    put('national', national, `US alerts ${national?.alerts.length} gauges ${national?.gauges.length}`);
    if (this.spot.type === 'gps' && this.point) { const c = await Live.fetchPointCodes(this.point); if (c) { this.pointCodes = c; kv.set('live:pointcodes', { fetched: now.toISOString(), value: c }); } }
    this.lastRefresh = now;
    this.lastResult = bad.length ? `Updated: ${ok.join(', ')}. Failed: ${bad.join(', ')}` : 'All feeds updated';
    console.log(`[Flood] live refresh done in ${When.ms(t0)} ms ok=[${ok.join('; ')}] failed=[${bad.join(',')}]`);
    this.refreshing = false;
    this.refreshReport('live refresh', true);
  }

  get ages() {
    const out = [];
    const add = (id, what, f) => f && out.push({ id, what, date: f.fetched, origin: f.origin });
    add('alerts', 'NWS alerts', this.alerts); add('gauges', 'River & tide gauges', this.gauges); add('tides', 'Tide stations', this.tides);
    add('shelters', 'Shelters', this.shelters); add('national', 'US flood alerts & gauges', this.national);
    if (this.report) out.push({ id: 'zones', what: 'FEMA flood zones', date: this.report.zonesFetched, origin: 'pack' });
    return out;
  }
  logOfflineAges() {
    console.log(`[Flood] network OFFLINE: working from saved data; data ages ${this.ages.map(a => `${a.what}=${a.date ? When.age(a.date) : '?'}(${a.origin})`).join('; ')}`);
  }
}

const routeSay = r => Say.route({ to: r.toName, meters: r.meters, seconds: r.seconds, mode: r.mode, blocked: r.blockedUsed, zone: r.zoneUsed, avoided: r.avoided, why: r.why,
  underwaterAvoided: r.underwaterAvoided, underwaterUsed: r.underwaterUsed, inund: r.inundNote });

export const groundKey = p => `${p[1].toFixed(4)},${p[0].toFixed(4)}`;

/** Download a whole file (a county basemap archive) into Cache Storage so its tiles read offline. */
export async function saveWhole(url) {
  const c = await caches.open(MAP_CACHE);
  const have = await c.match(url);
  if (have) return +(have.headers.get('content-length') || 0) || (await have.blob()).size;
  const r = await fetch(url);
  if (!r.ok) throw new Error(`http ${r.status} for ${url.split('/').pop()}`);
  const blob = await r.blob();
  await c.put(url, new Response(blob, { headers: { 'content-type': 'application/octet-stream', 'content-length': String(blob.size) } }));
  return blob.size;
}

export const store = new Store();
export { Depth };
