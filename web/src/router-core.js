// Port of ios/FloodMap/Router.swift: OSM road graph (FMRG binary from tools/build_roads.py), A* with the same
// edge cost (length / class speed x flood multiplier), the same flood rules, turn steps and Google Maps
// decision points. Pure functions over ArrayBuffers: runs in a Web Worker and in Node tests.
import { Geo } from './util.js';

export class RoadGraph {
  /** packs: [{ rid, roads: ArrayBuffer, names: string[] }] */
  static load(packs) {
    const t0 = performance.now();
    const g = new RoadGraph();
    const lat = [], lon = [], ea = [], eb = [], len = [], flags = [], cls = [], zone = [], ground = [], name = [], gStart = [], gCount = [], gLat = [], gLon = [];
    g.names = []; g.counties = []; g.edgeBase = {}; g.edgeCountOf = {};
    const key = new Map();
    for (const pk of packs) {
      const buf = pk.roads;
      if (!buf || buf.byteLength <= 20) continue;
      const dv = new DataView(buf);
      if (String.fromCharCode(dv.getUint8(0), dv.getUint8(1), dv.getUint8(2), dv.getUint8(3)) !== 'FMRG') continue;
      const nameBase = g.names.length;
      if (pk.names?.length) g.names.push(...pk.names); else g.names.push('');
      const nN = dv.getUint32(8, true), nE = dv.getUint32(12, true), nG = dv.getUint32(16, true);
      let o = 20;
      const local = new Int32Array(nN);
      for (let i = 0; i < nN; i++) {
        const la = dv.getInt32(o, true), lo = dv.getInt32(o + 4, true); o += 8;
        const k = la + ',' + lo;
        const ex = key.get(k);
        if (ex !== undefined) local[i] = ex;
        else { const id = lat.length; key.set(k, id); local[i] = id; lat.push(la); lon.push(lo); }
      }
      const geomBase = gLat.length, eOff = o, gOff = o + nE * 32;
      g.edgeBase[pk.rid] = ea.length; g.edgeCountOf[pk.rid] = nE;
      for (let i = 0; i < nE; i++) {
        const b = eOff + i * 32;
        ea.push(local[dv.getUint32(b, true)]); eb.push(local[dv.getUint32(b + 4, true)]);
        len.push(dv.getFloat32(b + 8, true));
        flags.push(dv.getUint8(b + 12)); cls.push(dv.getUint8(b + 13)); zone.push(dv.getUint8(b + 14));
        ground.push(dv.getInt16(b + 16, true));
        name.push(dv.getUint32(b + 20, true) + nameBase);
        gStart.push(dv.getUint32(b + 24, true) + geomBase);
        gCount.push(dv.getUint16(b + 28, true));
      }
      for (let i = 0; i < nG; i++) { gLat.push(dv.getInt32(gOff + i * 8, true)); gLon.push(dv.getInt32(gOff + i * 8 + 4, true)); }
      g.counties.push(pk.rid);
    }
    if (!g.counties.length) return null;
    g.lat = Int32Array.from(lat); g.lon = Int32Array.from(lon);
    g.ea = Int32Array.from(ea); g.eb = Int32Array.from(eb); g.len = Float32Array.from(len);
    g.flags = Uint8Array.from(flags); g.cls = Uint8Array.from(cls); g.zone = Uint8Array.from(zone); g.ground = Int16Array.from(ground);
    g.name = Int32Array.from(name); g.gStart = Int32Array.from(gStart); g.gCount = Uint16Array.from(gCount);
    g.gLat = Int32Array.from(gLat); g.gLon = Int32Array.from(gLon);
    const nN = g.lat.length, nE = g.ea.length;
    g.nodeCount = nN; g.edgeCount = nE;
    // adjacency (CSR), both directions
    const deg = new Int32Array(nN + 1);
    for (let i = 0; i < nE; i++) { deg[g.ea[i]]++; deg[g.eb[i]]++; }
    g.adjStart = new Int32Array(nN + 1);
    for (let i = 0; i < nN; i++) g.adjStart[i + 1] = g.adjStart[i] + deg[i];
    const fill = g.adjStart.slice();
    g.adj = new Int32Array(g.adjStart[nN]);
    for (let i = 0; i < nE; i++) { g.adj[fill[g.ea[i]]++] = i; g.adj[fill[g.eb[i]]++] = i; }
    g.cell = new Map();
    for (let i = 0; i < nN; i++) {
      const k = RoadGraph.cellKey(g.lat[i] / 1e6, g.lon[i] / 1e6);
      let a = g.cell.get(k); if (!a) g.cell.set(k, a = []); a.push(i);
    }
    g.loadMs = Math.round(performance.now() - t0);
    console.log(`[Flood] road graph loaded [${g.counties.join(',')}] ${nN} nodes ${nE} edges in ${g.loadMs} ms`);
    return g;
  }

  static cellKey(la, lo) { return Math.floor(la / 0.002) * 1e6 + Math.floor(lo / 0.002); }
  pt(n) { return [this.lon[n] / 1e6, this.lat[n] / 1e6]; }

  /** Nearest node that has an edge usable in this mode. */
  nearest(p, mode, maxMeters = 800) {
    let best = null;
    const cla = Math.floor(p[1] / 0.002), clo = Math.floor(p[0] / 0.002);
    for (let r = 0; r <= 3; r++) {
      for (let dy = -r; dy <= r; dy++) for (let dx = -r; dx <= r; dx++) {
        if (!(Math.abs(dy) === r || Math.abs(dx) === r)) continue;
        for (const n of this.cell.get((cla + dy) * 1e6 + (clo + dx)) ?? []) {
          const d = Geo.dist(p, this.pt(n));
          if (d < (best ? best[1] : Infinity) && this.hasEdge(n, mode)) best = [n, d];
        }
      }
      if (best && r >= 1) break;
    }
    return best && best[1] <= maxMeters ? best[0] : null;
  }

  hasEdge(n, mode) {
    const bit = MODE[mode].bit;
    for (let j = this.adjStart[n]; j < this.adjStart[n + 1]; j++) if (this.flags[this.adj[j]] & bit) return true;
    return false;
  }

  /** Edge shape from `from` node to the other end. */
  shape(e, from) {
    const pts = [this.pt(this.ea[e])];
    const s = this.gStart[e];
    for (let i = 0; i < this.gCount[e]; i++) pts.push([this.gLon[s + i] / 1e6, this.gLat[s + i] / 1e6]);
    pts.push(this.pt(this.eb[e]));
    return from === this.ea[e] ? pts : pts.reverse();
  }
}

export const MODE = {
  drive: {
    bit: 1, maxSpeed: 29,
    /** m/s by OSM class (0 motorway … 10 link). */
    speed(c) { switch (c) { case 0: return 29; case 1: return 22; case 2: return 15.6; case 3: return 13.4; case 4: case 5: return 11.2; case 10: return 15.6; case 9: return 6.7; default: return 6; } },
  },
  walk: { bit: 2, maxSpeed: 1.35, speed(c) { return c === 8 ? 1.3 : 1.35; } },
};

/** Flood rules for one request (built on the page from alerts and gauges). */
export function defaultRules() {
  return { sfha: 6, floodway: 20, blockedFactor: 1000, warningCounty: false, hotGauges: [], gaugeRadius: 2000, waterLevels: [], inund: [] };
}

export const UNDERWATER = 'forecast underwater (inundation map)';

/** Inundation rules for the counties in the graph: [{rid, sources: [{id, gauge, index, water, levelText, edges: Uint8Array, low: Uint8Array|null}]}]. */
export function addInundation(rules, g, libs) {
  rules.inund = [];
  for (const lib of libs) {
    const base = g.edgeBase[lib.rid], n = g.edgeCountOf[lib.rid];
    if (base == null) continue;
    for (const s of lib.sources) {
      if (!s.edges || s.edges.length !== n) continue;
      rules.inund.push({ base, count: n, levels: s.edges, index: s.index, low: s.low?.length === n ? s.low : null });
      let blocked = 0;
      if (s.index >= 0) for (const b of s.edges) if (b < 254 && b <= s.index) blocked++;
      console.log(`[Flood] inundation source=${s.id} gauge=${s.gauge} water=${s.water != null ? s.water.toFixed(2) : '-'} level=${s.levelText} levels=${s.nLevels} blocked_edges=${blocked} county=${lib.rid}`);
    }
  }
  if (!rules.inund.length) console.log('[Flood] inundation: no library for these counties; using the FEMA-zone rule');
}

/** -> [mult, verdict 'ok'|'zone'|'blocked', why] */
export function verdict(rules, g, e) {
  if (g.flags[e] & 16) return [1, 'ok', 'bridge'];
  const z = g.zone[e];
  const inSFHA = (z & 1) !== 0;
  // Inundation library first: blocked only where the map shows water at the current/forecast level;
  // a covered edge that stays dry gets the ordinary flood-zone penalty, not a block.
  let covered = false;
  for (const r of rules.inund ?? []) {
    if (e < r.base || e >= r.base + r.count) continue;
    const b = r.levels[e - r.base];
    if (b === 254) continue;
    covered = true;
    if (b < 254 && b <= r.index) return [rules.blockedFactor, 'blocked', UNDERWATER];
    if (r.low) { const l = r.low[e - r.base]; if (l < 254 && l <= r.index) return [rules.sfha * 2, 'zone', 'low-lying, not connected to the water']; }
  }
  if (covered) {
    if (z & 2) return [rules.floodway, 'zone', 'floodway'];
    if (inSFHA) return [rules.sfha, 'zone', 'FEMA flood zone'];
    return [1, 'ok', ''];
  }
  const p = g.pt(g.ea[e]);
  if (inSFHA && rules.warningCounty) return [rules.blockedFactor, 'blocked', 'flood zone under an active warning'];
  if (inSFHA && rules.hotGauges.some(h => Geo.dist(p, h) <= rules.gaugeRadius)) return [rules.blockedFactor, 'blocked', 'flood zone next to a gauge at flood stage'];
  const gr = g.ground[e];
  if (gr !== -32768) {
    const ft = gr / 10;
    for (const [gp, w, tidal] of rules.waterLevels) {
      if (Geo.dist(p, gp) <= (tidal ? 25000 : 3000) && ft < w && (!tidal || ft < 20)) return [rules.blockedFactor, 'blocked', 'road below the current/forecast water level'];
    }
  }
  if (z & 2) return [rules.floodway, 'zone', 'floodway'];
  if (inSFHA) return [rules.sfha, 'zone', 'FEMA flood zone'];
  return [1, 'ok', ''];
}

class Heap {
  constructor() { this.k = []; this.v = []; }
  push(key, val) {
    const k = this.k, v = this.v;
    k.push(key); v.push(val);
    let i = k.length - 1;
    while (i > 0) { const p = (i - 1) >> 1; if (k[p] <= k[i]) break; [k[p], k[i]] = [k[i], k[p]]; [v[p], v[i]] = [v[i], v[p]]; i = p; }
  }
  pop() {
    const k = this.k, v = this.v;
    if (!k.length) return -1;
    const top = v[0];
    const lk = k.pop(), lv = v.pop();
    if (k.length) {
      k[0] = lk; v[0] = lv;
      let i = 0;
      for (;;) {
        const l = 2 * i + 1, r = l + 1; let m = i;
        if (l < k.length && k[l] < k[m]) m = l;
        if (r < k.length && k[r] < k[m]) m = r;
        if (m === i) break;
        [k[i], k[m]] = [k[m], k[i]]; [v[i], v[m]] = [v[m], v[i]]; i = m;
      }
    }
    return top;
  }
}

/** Returns [[edge, fromNode], ...] or null. */
export function astar(g, s, t, mode, rules) {
  const n = g.nodeCount, M = MODE[mode];
  const dist = new Float64Array(n).fill(Infinity);
  const prev = new Int32Array(n).fill(-1);
  const done = new Uint8Array(n);
  const target = g.pt(t);
  const heap = new Heap();
  const cache = rules ? new Float64Array(g.edgeCount).fill(NaN) : null;
  dist[s] = 0; heap.push(0, s);
  for (;;) {
    const u = heap.pop();
    if (u < 0) break;
    if (done[u]) continue;
    done[u] = 1;
    if (u === t) break;
    for (let j = g.adjStart[u]; j < g.adjStart[u + 1]; j++) {
      const e = g.adj[j];
      if (!(g.flags[e] & M.bit)) continue;
      const forward = g.ea[e] === u;
      if (mode === 'drive') {
        if (forward && (g.flags[e] & 8)) continue;
        if (!forward && (g.flags[e] & 4)) continue;
      }
      const v = forward ? g.eb[e] : g.ea[e];
      if (done[v]) continue;
      let mult = 1;
      if (rules) { mult = cache[e]; if (Number.isNaN(mult)) { mult = verdict(rules, g, e)[0]; cache[e] = mult; } }
      const nd = dist[u] + g.len[e] / M.speed(g.cls[e]) * mult;
      if (nd < dist[v]) { dist[v] = nd; prev[v] = e; heap.push(nd + Geo.dist(g.pt(v), target) / M.maxSpeed, v); }
    }
  }
  if (!(dist[t] < Infinity)) return null;
  const path = [];
  let cur = t;
  while (cur !== s) {
    const e = prev[cur];
    const from = g.ea[e] === cur ? g.eb[e] : g.ea[e];
    path.push([e, from]); cur = from;
  }
  return path.reverse();
}

const pl = n => (n === 1 ? '' : 's');

export function plan(g, { from, fromName, to, toName, mode, rules }) {
  const t0 = performance.now();
  const s = g.nearest(from, mode), t = g.nearest(to, mode);
  if (s == null || t == null) return null;
  const safe = astar(g, s, t, mode, rules);
  if (!safe) return null;
  const plain = astar(g, s, t, mode, null) ?? [];
  const M = MODE[mode];
  const pts = [from], risky = [];
  let meters = 0, secs = 0, blocked = 0, zoneN = 0;
  for (const [e, fromNode] of safe) {
    const shp = g.shape(e, fromNode);
    pts.push(...shp);
    meters += g.len[e]; secs += g.len[e] / M.speed(g.cls[e]);
    const v = verdict(rules, g, e)[1];
    if (v === 'blocked') { blocked++; risky.push({ pts: shp, kind: 'blocked' }); }
    else if (v === 'zone') { zoneN++; risky.push({ pts: shp, kind: 'zone' }); }
  }
  pts.push(to);
  const safeSet = new Set(safe.map(x => x[0]));
  const avoided = plain.filter(([e]) => !safeSet.has(e) && verdict(rules, g, e)[1] !== 'ok').length;
  const stepsList = steps(g, safe, toName);
  const [wps, div] = decisionPoints(g, safe, plain);
  const underwaterAvoided = plain.filter(([e]) => !safeSet.has(e) && verdict(rules, g, e)[2] === UNDERWATER).length;
  const underwaterUsed = safe.filter(([e]) => verdict(rules, g, e)[2] === UNDERWATER).length;
  let note = '';
  if (blocked > 0) note = `${blocked} road segment${pl(blocked)} on this route may be flooded and could not be avoided (often right at the start or end). Check before you go.`;
  else if (zoneN > 0) note = `Passes through ${zoneN} segment${pl(zoneN)} in a FEMA flood zone (no active flooding reported there).`;
  return { from, to, fromName, toName, mode, meters, seconds: secs, points: pts, risky, blockedUsed: blocked, zoneUsed: zoneN, avoided,
    steps: stepsList, ms: Math.round(performance.now() - t0), note, why: '', handoffWaypoints: wps, divergences: div, underwaterAvoided, underwaterUsed, inundNote: '' };
}

/** Where the safe route leaves the plain shortest path (Google Maps waypoints), same rules as iOS. */
export function decisionPoints(g, safe, plain) {
  const nodes = p => {
    if (!p.length) return [];
    const [le, lf] = p[p.length - 1];
    return [...p.map(x => x[1]), g.ea[le] === lf ? g.eb[le] : g.ea[le]];
  };
  const sn = nodes(safe), pn = new Set(nodes(plain));
  const detours = [];
  let i = 0;
  while (i < sn.length) {
    if (!pn.has(sn[i])) {
      let j = i;
      while (j + 1 < sn.length && !pn.has(sn[j + 1])) j++;
      detours.push([i, j]); i = j + 1;
    } else i++;
  }
  let picks = [];
  for (const [a, b] of [...detours].sort((x, y) => (y[1] - y[0]) - (x[1] - x[0]))) {
    picks.push(a);
    if (b - a >= 2) picks.push(Math.trunc((a + b) / 2));
    if (picks.length >= 9) break;
  }
  if (!detours.length && sn.length > 4) picks = [Math.trunc(sn.length / 3), Math.trunc(2 * sn.length / 3)];
  const idx = [...new Set(picks.slice(0, 9))].sort((a, b) => a - b);
  return [idx.map(k => g.pt(sn[k])), detours.length];
}

export function steps(g, path, toName) {
  const out = [];
  let curName = '', acc = 0, startPt = null, lastBearing = null;
  const bearing = (a, b) => Math.atan2((b[0] - a[0]) * Math.cos(a[1] * Math.PI / 180), b[1] - a[1]) * 180 / Math.PI;
  const label = n => (n ? n : 'the unnamed road');
  path.forEach(([e, from], i) => {
    const shp = g.shape(e, from);
    const n = g.names[g.name[e]] ?? '';
    const b0 = bearing(shp[0], shp[1]), b1 = bearing(shp[shp.length - 2], shp[shp.length - 1]);
    if (i === 0) {
      curName = n; startPt = shp[0];
      out.push({ text: `Start on ${label(n)}`, meters: 0, at: shp[0] });
    } else if (n !== curName) {
      let d = b0 - (lastBearing ?? b0);
      while (d > 180) d -= 360; while (d < -180) d += 360;
      const a = Math.abs(d);
      const turn = a < 25 ? 'Continue onto' : a < 60 ? (d > 0 ? 'Bear right onto' : 'Bear left onto') : a < 150 ? (d > 0 ? 'Turn right onto' : 'Turn left onto') : 'Make a U-turn onto';
      if (out.length) out[out.length - 1].meters = acc;
      out.push({ text: `${turn} ${label(n)}`, meters: 0, at: shp[0] });
      curName = n; acc = 0;
    }
    acc += g.len[e]; lastBearing = b1;
  });
  if (out.length) out[out.length - 1].meters = acc;
  const last = path[path.length - 1];
  out.push({ text: `Arrive at ${toName}`, meters: 0, at: last ? g.pt(last[1] === g.ea[last[0]] ? g.eb[last[0]] : g.ea[last[0]]) : (startPt ?? [0, 0]) });
  return out;
}

/** Google Maps directions URL (no key): the safe route's decision points as waypoints. */
export function googleURL(r) {
  const f = p => `${p[1].toFixed(6)},${p[0].toFixed(6)}`;
  const q = new URLSearchParams({ api: '1', destination: f(r.to), origin: f(r.from), travelmode: r.mode === 'drive' ? 'driving' : 'walking' });
  if (r.handoffWaypoints?.length) q.set('waypoints', r.handoffWaypoints.map(f).join('|'));
  return 'https://www.google.com/maps/dir/?' + q.toString();
}

// ---------- offline search index (search_c<fips>.json: streets, POIs, addresses) ----------

export function buildSearch(list) {
  const out = [];
  for (const o of list) {
    for (const s of o.streets ?? []) if (s.length === 3) out.push({ name: s[0], kind: 'street', p: [s[2], s[1]] });
    for (const s of o.pois ?? []) if (s.length === 4) out.push({ name: s[0], kind: s[1], p: [s[3], s[2]] });
    for (const s of o.addresses ?? []) if (s.length === 4) out.push({ name: `${s[0]} ${s[1]}`, kind: 'address', p: [s[3], s[2]] });
  }
  for (const it of out) it.lower = it.name.toLowerCase();
  return out;
}

const oneEdit = (a, b) => { if (a.length !== b.length) return false; let n = 0; for (let i = 0; i < a.length; i++) if (a[i] !== b[i] && ++n > 1) return false; return true; };

/** Same matching as Router.find: every typed word must start a word of the entry (one typo allowed in words of
 * 5+ letters); the first limit*4 hits ranked by whole-prefix, then length. */
export function searchIndex(index, q, limit = 25) {
  const s = q.trim().toLowerCase();
  if (!s) return [];
  const tokens = s.split(' ').filter(Boolean);
  const wordMatch = (tok, words) => words.some(w => w.startsWith(tok) || (tok.length >= 5 && w.length >= tok.length && oneEdit(w.slice(0, tok.length), tok)));
  const hits = [];
  for (const it of index) {
    const words = it.lower.split(/[ \-,]/).filter(Boolean);
    if (tokens.every(t => wordMatch(t, words))) { hits.push(it); if (hits.length >= limit * 4) break; }
  }
  hits.sort((a, b) => ((a.lower.startsWith(s) ? 0 : 1) - (b.lower.startsWith(s) ? 0 : 1)) || (a.lower.length - b.lower.length));
  return hits.slice(0, limit).map(({ name, kind, p }) => ({ name, kind, p }));
}
