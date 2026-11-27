// Port of Pack.swift (zones, elevation grid, gauges) and Flood.swift (the depth report).
// Same math as the iPhone app: depth = FEMA flood elevation - ground (NAVD88 feet), bathtub gauge scenarios.
import { Geo, When, fmt } from './util.js';
import { Depth } from './say.js';

export const RISK_TITLE = {
  floodway: 'HIGH RISK · FLOODWAY', high: 'HIGH RISK', high_coastal: 'HIGH RISK · COASTAL WAVES', moderate: 'MODERATE RISK',
  minimal: 'MINIMAL RISK', undetermined: 'RISK NOT DETERMINED', water: 'OPEN WATER',
};
export const RISK_ORDER = { water: 0, minimal: 1, undetermined: 2, moderate: 3, high: 4, floodway: 5, high_coastal: 6 };
export const RISK_COLOR = {
  high_coastal: '#994dff', floodway: '#0d4dff', high: '#338cff', moderate: '#ffb31a', minimal: '#999999', undetermined: '#808080', water: '#1a4d80',
};

// ---------- region data (one county pack) ----------

export function buildZones(raw) {
  const out = [];
  for (const z of raw?.zones ?? []) {
    const rings = z.r;
    const outer = rings?.[0];
    if (!outer || outer.length < 3) continue;
    let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
    for (const [x, y] of outer) { if (x < minX) minX = x; if (x > maxX) maxX = x; if (y < minY) minY = y; if (y > maxY) maxY = y; }
    out.push({ zone: z.z ?? '?', subtype: z.s ?? '', risk: RISK_ORDER[z.k] != null ? z.k : 'undetermined', bfe: z.b ?? null, depth: z.d ?? null, datum: z.v ?? '', rings, minX, minY, maxX, maxY });
  }
  return out;
}

function zoneContains(z, p) {
  if (p[0] < z.minX || p[0] > z.maxX || p[1] < z.minY || p[1] > z.maxY) return false;
  if (!Geo.inRing(p, z.rings[0])) return false;
  for (let i = 1; i < z.rings.length; i++) if (Geo.inRing(p, z.rings[i])) return false;
  return true;
}

export class ElevGrid {
  constructor(h, buf) {
    this.w = h.w; this.h = h.h; this.bbox = h.bbox; this.scale = h.scale; this.resM = h.res_m;
    this.fetched = When.parse(h.fetched); this.source = h.source;
    this.data = new Int16Array(buf);
  }
  /** Bilinear sample in feet NAVD88; null outside the grid or on no-data. */
  sample(lon, lat) {
    const { w, h, bbox } = this;
    const fx = (lon - bbox[0]) / (bbox[2] - bbox[0]) * w - 0.5;
    const fy = (bbox[3] - lat) / (bbox[3] - bbox[1]) * h - 0.5;
    if (!(fx >= -0.5 && fy >= -0.5 && fx <= w - 0.5 && fy <= h - 0.5)) return null;
    const x0 = Math.max(0, Math.min(w - 2, Math.floor(fx))), y0 = Math.max(0, Math.min(h - 2, Math.floor(fy)));
    const tx = Math.min(1, Math.max(0, fx - x0)), ty = Math.min(1, Math.max(0, fy - y0));
    const d = this.data;
    const v00 = d[y0 * w + x0], v01 = d[y0 * w + x0 + 1], v10 = d[(y0 + 1) * w + x0], v11 = d[(y0 + 1) * w + x0 + 1];
    if (v00 === -32768 || v01 === -32768 || v10 === -32768 || v11 === -32768) return null;
    const a = v00 * (1 - tx) * (1 - ty) + v01 * tx * (1 - ty);
    const b = v10 * (1 - tx) * ty + v11 * tx * ty;
    return (a + b) * this.scale;
  }
}

export class RegionData {
  constructor({ region, zonesRaw, bfeRaw, elevHeader, elevBuf, elevCheck }) {
    this.region = region;
    this.zones = buildZones(zonesRaw);
    this.bfe = (bfeRaw?.lines ?? []).map(l => ({ elev: l.e, datum: l.v ?? '', pts: l.c }));
    this.elev = elevHeader && elevBuf && elevBuf.byteLength === elevHeader.w * elevHeader.h * 2 ? new ElevGrid(elevHeader, elevBuf) : null;
    this.zonesFetched = When.parse(zonesRaw?.fetched);
    this.zonesSource = zonesRaw?.source ?? 'FEMA NFHL';
    this.elevCheck = elevCheck ?? null;
  }
  /** Several polygons can overlap at edges; the highest-risk one wins (first one on ties, like Swift max(by:)). */
  zoneAt(p) {
    let best = null;
    for (const z of this.zones) if (zoneContains(z, p) && (!best || RISK_ORDER[best.risk] < RISK_ORDER[z.risk])) best = z;
    return best;
  }
}

// ---------- gauges ----------

export const CAT_LABEL = { no_flooding: 'No flooding', action: 'Action stage', minor: 'Minor flooding', moderate: 'Moderate flooding', major: 'Major flooding', unknown: 'No flood stages set' };
const CAT_RANK = { unknown: -1, no_flooding: 0, action: 1, minor: 2, moderate: 3, major: 4 };
export const catRank = c => CAT_RANK[c] ?? -1;
export const CAT_COLOR = { major: '#c740ff', moderate: '#ff3333', minor: '#ff8c00', action: '#ffd900', no_flooding: '#33cc4d', unknown: '#999999' };

export const G = {
  latest: g => g.observed?.data?.length ? tv(g.observed.data[g.observed.data.length - 1]) : null,
  /** Highest forecast point from now on (past forecast points are ignored). */
  crest(g, now = new Date()) {
    let best = null;
    for (const r of g.forecast?.data ?? []) {
      const p = tv(r); const d = When.parse(p.t);
      if ((d ?? new Date(0)) >= new Date(now - 1800e3) && (!best || best.v < p.v)) best = p;
    }
    return best;
  },
  category(g, stage) {
    if (stage == null) return 'unknown';
    const c = g.categories ?? {};
    if (c.action == null && c.minor == null) return 'unknown';
    if (c.major != null && stage >= c.major) return 'major';
    if (c.moderate != null && stage >= c.moderate) return 'moderate';
    if (c.minor != null && stage >= c.minor) return 'minor';
    if (c.action != null && stage >= c.action) return 'action';
    return 'no_flooding';
  },
  worst(g) {
    const a = G.category(g, G.latest(g)?.v), b = G.category(g, G.crest(g)?.v);
    return catRank(a) >= catRank(b) ? a : b;
  },
  navd88: (g, stage) => (g.navd88_offset != null ? stage + g.navd88_offset : null),
};
const tv = r => (Array.isArray(r) ? { t: r[0], v: r[1] } : r);

// ---------- shelters ----------

const HIGH = new Set(['high', 'floodway', 'high_coastal']);
/** In a FEMA high-risk zone (A/AE/AO/VE/floodway) per the pack's flood check (docs/PACK_FORMAT.md §8). */
export const shelterInZone = s => HIGH.has(s.zone_risk ?? '');
/** ... or FEMA's own shelter record says floodplain/surge (Pack.swift inFloodplain). */
export const shelterInFlood = s => shelterInZone(s) || s.fp100 === 'YES' || s.surge === 'YES';
/** Foundation's String.capitalized: first letter of each word upper, the rest lower. */
export const titleCase = s => (s ?? '').toLowerCase().replace(/(^|[^a-z0-9'])([a-z])/g, (m, a, b) => a + b.toUpperCase());
export const shelterTitle = s => titleCase(s.name);
export const shelterAddress = s => [titleCase(s.address), titleCase(s.city), s.state ?? ''].filter(Boolean).join(', ');
export const shelterOrg = s => ((s.org ?? '').trim() ? titleCase(s.org) : null);
/** "⚠ in flood zone AE (floodway), about 1.9 ft deep in a 100-year flood" or null. */
export function shelterZoneWarning(s) {
  if (!shelterInZone(s) || !s.fld_zone) return s.fp100 === 'YES' || s.surge === 'YES' ? '⚠ FEMA lists this site in a flood or surge area' : null;
  const d = s.depth100 != null ? (s.depth100 > 0.05 ? `, about ${fmt(s.depth100, 1)} ft deep in a 100-year flood` : '') : '';
  return `⚠ in flood zone ${s.fld_zone}${(s.zone_sub ?? '').toUpperCase().includes('FLOODWAY') ? ' (floodway)' : ''}${d}`;
}

// ---------- the report ----------

export function zoneMeaning(z) {
  if (!z) return 'No FEMA flood zone data here.';
  const zone = z.zone.toUpperCase(), sub = z.subtype.toUpperCase();
  if (z.risk === 'floodway') return 'Regulatory floodway: the river channel and nearby land that carry the deepest, fastest floodwater.';
  if (zone.startsWith('V')) return 'Coastal high-hazard area: 1% chance of flooding each year, with waves 3 ft or higher.';
  if (zone === 'AO') return `Shallow flooding (sheet flow): 1% chance each year${z.depth != null ? `, about ${Depth.feet(z.depth)} deep` : ''}.`;
  if (zone === 'A') return 'High-risk area: 1% chance of flooding each year. FEMA has not set a flood elevation here.';
  if (zone.startsWith('A')) return 'Special Flood Hazard Area: 1% chance of flooding each year, about 26% over a 30-year mortgage.';
  if (zone === 'X' && sub.includes('0.2')) return '0.2% annual chance (500-year) flood area, or 100-year flooding under 1 ft deep.';
  if (zone === 'X') return "Minimal flood hazard on FEMA's map. Not zero: FEMA says more than 25% of flood insurance claims come from outside high-risk zones.";
  if (zone === 'D') return 'Possible but undetermined flood hazard: FEMA has not studied this area.';
  if (zone === 'OPEN WATER') return 'Open water.';
  return `FEMA zone ${z.zone}.`;
}

/** FEMA BFE at a point: the polygon's static BFE, else interpolated between the two nearest BFE lines. */
export function bfeAt(p, zone, lines) {
  if (!zone) return null;
  const zu = zone.zone.toUpperCase();
  if (!(zu.startsWith('A') || zu.startsWith('V'))) return null;
  if (zone.bfe != null) return { ft: zone.bfe, method: `FEMA base flood elevation ${fmt(zone.bfe, 0)} ft ${zone.datum} for this zone` };
  if (!lines.length) return null;
  const ds = lines.map(l => ({ d: Geo.distToLine(p, l.pts), e: l.elev })).sort((a, b) => a.d - b.d);
  const first = ds[0];
  if (!(first.d < 1500)) return null;
  for (const s of ds.slice(1)) {
    if (s.d > 800 || Math.abs(s.e - first.e) > 3) break;
    if (s.e !== first.e) {
      const e = first.e + (s.e - first.e) * first.d / (first.d + s.d);
      return { ft: e, method: `Interpolated between FEMA BFE lines ${fmt(first.e, 0)} ft (${fmt(first.d, 0)} m away) and ${fmt(s.e, 0)} ft (${fmt(s.d, 0)} m away), NAVD88` };
    }
  }
  return { ft: first.e, method: `Nearest FEMA BFE line, ${fmt(first.e, 0)} ft NAVD88, ${fmt(first.d, 0)} m away` };
}

export const BATHTUB = "Bathtub estimate: assumes the water surface at the gauge is level all the way to you. It ignores the river's slope, levees, flood walls, pumps and storm drains, so the real depth can be several feet higher or lower.";

export function groundNote(g) {
  if (!g) return '';
  const upd = g.updatedFrom != null ? ` Updated online: the offline grid said ${fmt(g.updatedFrom, 1)} ft.` : '';
  return `Ground ${fmt(g.ft, 1)} ft NAVD88 from ${g.source} (${g.note}).${upd}`;
}

export const SCENARIOS = ['base', 'forecast', 'now', 'record'];
export const SCENARIO_TAB = { base: '100-yr', forecast: 'Forecast', now: 'Now', record: 'Record' };

export function report({ p, label, data, gauges, liveGround }) {
  const t0 = performance.now();
  const zone = data ? data.zoneAt(p) : null;
  let ground = liveGround ?? null;
  if (!ground && data?.elev) {
    const e = data.elev.sample(p[0], p[1]);
    if (e != null) {
      const c = data.elevCheck;
      ground = {
        ft: e, source: `offline USGS 3DEP grid, ${data.elev.resM ?? 0} m`, live: false, fetched: data.elev.fetched,
        note: c ? `measured vs 1 m lidar here: median ${fmt(c.median_abs_ft, 1)} ft off, 90% within ${fmt(c.p90_abs_ft, 1)} ft` : 'error not measured',
      };
    }
  }
  const bfe = bfeAt(p, zone, data?.bfe ?? []);
  const sc = [];
  const src = data?.zonesSource ?? 'FEMA NFHL';
  const T100 = 'FEMA 100-year flood (1% chance each year)';

  if (zone && zone.zone.toUpperCase() === 'AO' && zone.depth != null) {
    sc.push({ kind: 'base', title: T100, waterNAVD: null, depthFt: zone.depth, method: `FEMA zone AO depth: ${Depth.feet(zone.depth)} of shallow flooding.`,
      uncertainty: "FEMA's mapped average depth for the zone.", source: src, asOf: data?.zonesFetched });
  } else if (bfe && ground) {
    sc.push({ kind: 'base', title: T100, waterNAVD: bfe.ft, depthFt: bfe.ft - ground.ft, method: `Depth = flood elevation − ground. ${bfe.method}. ${groundNote(ground)}`,
      uncertainty: 'FEMA models the water level; ground comes from USGS lidar. Depth at your door can differ by a foot or more (curbs, steps, basements, fill).',
      source: src, asOf: data?.zonesFetched });
  } else {
    let why;
    if (!zone) why = !data ? 'This spot is outside the offline map pack.' : 'No FEMA flood zone polygon covers this spot.';
    else if (zone.risk === 'moderate' || zone.risk === 'minimal') why = 'FEMA does not set a flood elevation outside high-risk zones, so no depth is computed here.';
    else if (!ground) why = 'No ground elevation for this spot.';
    else why = `FEMA has not set a flood elevation here (zone ${zone.zone}).`;
    sc.push({ kind: 'base', title: T100, waterNAVD: null, depthFt: null, method: why, uncertainty: '', source: src, asOf: data?.zonesFetched });
  }

  // Gauge bathtub estimates: river gauges within 3 km, tidal within 25 km and only for low ground.
  const all = gauges ? Object.values(gauges.gauges ?? {}) : [];
  const near = all.map(g => ({ gauge: g, meters: Geo.dist(p, [g.lon, g.lat]) })).sort((a, b) => a.meters - b.meters);
  const usable = near.filter(n => {
    if (n.gauge.navd88_offset == null) return false;
    if (n.gauge.tidal) return n.meters <= 25000 && (ground?.ft ?? 99) < 20;
    return n.meters <= 3000;
  });
  const gaugeScenario = (kind, title, pick, what) => {
    if (!ground) return { kind, title, waterNAVD: null, depthFt: null, method: 'No ground elevation for this spot.', uncertainty: '', source: '', asOf: null };
    for (const n of usable) {
      const v = pick(n.gauge);
      if (!v) continue;
      const w = G.navd88(n.gauge, v.v);
      if (w == null) continue;
      return { kind, title, waterNAVD: w, depthFt: w - ground.ft,
        method: `${what(n.gauge, v)} at ${n.gauge.name} (${Geo.miles(n.meters)} away) = water at ${fmt(w, 1)} ft NAVD88 (${n.gauge.datum_method}). ${groundNote(ground)}`,
        uncertainty: BATHTUB, source: `NOAA NWPS gauge ${n.gauge.lid}`, asOf: When.parse(v.t) };
    }
    const why = !usable.length ? 'No river gauge within 2 miles (or tidal gauge within 15 miles) whose datum can be tied to ground level.'
      : `The nearby gauges have no ${kind === 'forecast' ? 'current forecast' : kind === 'record' ? 'record crest' : 'reading'}.`;
    return { kind, title, waterNAVD: null, depthFt: null, method: why, uncertainty: '', source: '', asOf: null };
  };
  const dShort = v => { const d = When.parse(v.t); return d ? When.short(d) : v.t; };
  sc.push(gaugeScenario('forecast', 'NWS forecast crest (next days)', g => G.crest(g), (g, v) => `Forecast crest ${fmt(v.v, 1)} ft on ${dShort(v)}`));
  sc.push(gaugeScenario('now', 'Water level now', g => G.latest(g), (g, v) => { const d = When.parse(v.t); return `Latest reading ${fmt(v.v, 1)} ft (${d ? When.age(d) : v.t})`; }));
  sc.push(gaugeScenario('record', 'Record flood crest', g => {
    let best = null;
    for (const c of g.crests ?? []) if (!best || best.stage < c.stage) best = c;
    return best ? { t: best.time, v: best.stage } : null;
  }, (g, v) => { const d = When.parse(v.t); return `Record crest ${fmt(v.v, 2)} ft on ${d ? When.mdy(d) : v.t}`; }));

  const r = { point: p, label, region: data?.region ?? null, zone, ground, bfe, scenarios: sc, gauges: near.slice(0, 6), zonesFetched: data?.zonesFetched ?? null, zonesSource: src };
  r.scenario = k => sc.find(s => s.kind === k);
  const base = r.scenario('base')?.depthFt;
  console.log(`[Flood] report ${label} ${p[1].toFixed(5)},${p[0].toFixed(5)} region=${data?.region?.id ?? 'none'} zone=${zone?.zone ?? 'none'} ${zone?.subtype ?? ''} ground=${ground ? fmt(ground.ft, 1) : '?'} [${ground?.source ?? '-'}] bfe=${bfe ? fmt(bfe.ft, 1) : '-'} depth100=${base != null ? fmt(base, 1) : '-'} in ${When.ms(t0)} ms`);
  return r;
}
