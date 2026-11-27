// Port of Live.swift: NOAA / FEMA / USGS feeds fetched straight from the browser (all checked for CORS:
// api.weather.gov, api.water.noaa.gov, api.tidesandcurrents.noaa.gov, gis.fema.gov, mapservices.weather.noaa.gov,
// epqs.nationalmap.gov all answer with Access-Control-Allow-Origin). Browsers do not let a page set User-Agent,
// so the app identifies itself with CO-OPS's `application` parameter where an API has one.
import { When } from './util.js';

export async function get(url, q = {}, timeout = 12000) {
  const u = new URL(url);
  for (const k of Object.keys(q).sort()) u.searchParams.set(k, q[k]);
  const ctl = new AbortController();
  const t = setTimeout(() => ctl.abort(), timeout);
  try {
    const r = await fetch(u, { headers: { Accept: 'application/geo+json, application/json' }, signal: ctl.signal, cache: 'no-store' });
    if (r.status !== 200) { console.warn(`[Flood] http ${r.status} ${u.host}${u.pathname}`); return null; }
    return await r.json();
  } catch (e) {
    console.warn(`[Flood] fetch failed ${u.host}${u.pathname}: ${e.message}`);
    return null;
  } finally { clearTimeout(t); }
}

const iso = () => new Date().toISOString();

export async function fetchAlerts() {
  const t0 = performance.now();
  const out = [], seen = new Set();
  for (const area of ['NJ', 'PA']) {
    const j = await get('https://api.weather.gov/alerts/active', { area });
    if (!j?.features) return null;
    for (const f of j.features) {
      const p = f.properties; if (!p?.id || seen.has(p.id)) continue;
      seen.add(p.id);
      out.push({ id: p.id, event: p.event ?? '', severity: p.severity, urgency: p.urgency, headline: p.headline ?? '', area: p.areaDesc ?? '', ugc: p.geocode?.UGC ?? [],
        sent: p.sent, effective: p.effective, onset: p.onset, expires: p.expires, ends: p.ends, sender: p.senderName ?? '',
        description: (p.description ?? '').slice(0, 2500), instruction: (p.instruction ?? '').slice(0, 1200), geometry: f.geometry ?? null });
    }
  }
  console.log(`[Flood] alerts live: ${out.length} active NJ+PA, ${out.filter(a => /flood/i.test(a.event)).length} flood-related, in ${When.ms(t0)} ms`);
  return { fetched: iso(), source: 'NWS api.weather.gov/alerts/active (live)', alerts: out };
}

export async function fetchPointCodes(p) {
  const j = await get(`https://api.weather.gov/points/${p[1].toFixed(4)},${p[0].toFixed(4)}`);
  const pr = j?.properties; if (!pr) return null;
  return ['forecastZone', 'county', 'fireWeatherZone'].map(k => pr[k]?.split('/').pop()).filter(Boolean);
}

export async function fetchGauges(base) {
  if (!base) return null;
  const t0 = performance.now();
  const file = structuredClone(base);
  const lids = Object.keys(file.gauges);
  const res = await Promise.all(lids.map(async lid => [lid, await get(`https://api.water.noaa.gov/nwps/v1/gauges/${lid}/stageflow`)]));
  let n = 0;
  for (const [lid, sf] of res) {
    const g = file.gauges[lid]; if (!sf || !g) continue;
    const pts = s => (s?.data ?? []).filter(p => p.primary != null && p.primary > -999).map(p => [p.validTime, p.primary]);
    const obs = pts(sf.observed), fc = pts(sf.forecast);
    const thin = obs.slice(-192).filter((_, i) => i % 4 === 0).concat(obs.length ? [obs[obs.length - 1]] : []);
    g.observed = { issued: sf.observed?.issuedTime, data: thin };
    g.forecast = { issued: sf.forecast?.issuedTime, data: fc };
    n++;
  }
  if (!n) return null;
  file.fetched = iso(); file.source = 'NOAA NWPS api.water.noaa.gov (live)';
  console.log(`[Flood] gauges live: ${n}/${lids.length} updated in ${When.ms(t0)} ms`);
  return [file, n];
}

export async function fetchTides(base) {
  if (!base) return null;
  const t0 = performance.now();
  const file = structuredClone(base);
  const f = d => d.toISOString().slice(0, 16).replace('T', ' ').replace(/-/g, '');
  const now = new Date();
  const beg = f(new Date(now - 36 * 3600e3)), end = f(new Date(+now + 48 * 3600e3)), nowS = f(now);
  const api = 'https://api.tidesandcurrents.noaa.gov/api/prod/datagetter';
  let n = 0;
  await Promise.all(file.stations.map(async st => {
    const q = { station: st.id, datum: 'NAVD', units: 'english', time_zone: 'gmt', format: 'json', application: 'floodmap-demo' };
    const [wl, pr] = await Promise.all([
      get(api, { ...q, product: 'water_level', begin_date: beg, end_date: nowS }),
      get(api, { ...q, product: 'predictions', interval: 'hilo', begin_date: beg, end_date: end }),
    ]);
    const obs = (wl?.data ?? []).map(d => [d.t, parseFloat(d.v)]).filter(x => Number.isFinite(x[1]));
    if (obs.length) { st.observed = obs.filter((_, i) => i % 10 === 0).concat([obs[obs.length - 1]]); n++; }
    if (pr?.predictions) st.hilo = pr.predictions.map(d => [d.t, parseFloat(d.v), d.type ?? '']).filter(x => Number.isFinite(x[1]));
  }));
  if (!n) return null;
  file.fetched = iso(); file.source = 'NOAA CO-OPS api.tidesandcurrents.noaa.gov (live)';
  console.log(`[Flood] tides live: ${n}/${file.stations.length} stations in ${When.ms(t0)} ms`);
  return [file, n];
}

export async function fetchOpenShelters(base, regions) {
  if (!base || !regions.length) return null;
  const t0 = performance.now();
  const file = structuredClone(base);
  const w = Math.min(...regions.map(r => r.bbox[0])) - 0.15, s = Math.min(...regions.map(r => r.bbox[1])) - 0.15;
  const e = Math.max(...regions.map(r => r.bbox[2])) + 0.15, n = Math.max(...regions.map(r => r.bbox[3])) + 0.15;
  const j = await get('https://gis.fema.gov/arcgis/rest/services/NSS/FEMA_NSS/MapServer/0/query', {
    where: '1=1', geometry: `${w},${s},${e},${n}`, geometryType: 'esriGeometryEnvelope', inSR: '4326', outSR: '4326', outFields: '*', returnGeometry: 'true', f: 'json' });
  if (!j?.features) return null;
  const openIds = new Set();
  for (const f of j.features) {
    const a = {}; for (const [k, v] of Object.entries(f.attributes ?? {})) a[k.toLowerCase()] = v;
    const id = a.shelter_id; if (typeof id !== 'number') continue;
    openIds.add(id);
    if (!file.shelters.some(x => x.id === id)) {
      const lon = f.geometry?.x ?? a.longitude, lat = f.geometry?.y ?? a.latitude;
      if (lon == null || lat == null) continue;
      file.shelters.push({ id, name: a.shelter_name ?? 'Shelter', address: a.address ?? a.address_1 ?? '', city: a.city ?? '', state: a.state, zip: a.zip, lat, lon, open: true,
        status: a.shelter_status ?? 'OPEN', capacity: a.evacuation_capacity, ada: a.ada_compliant, wheelchair: a.wheelchair_accessible, pets: a.pet_accommodations_code,
        generator: null, fp100: null, fp500: null, surge: null, org: a.org_name ?? '', region: '' });
    }
  }
  for (const sh of file.shelters) sh.open = openIds.has(sh.id);
  file.open_now = openIds.size; file.fetched = iso(); file.source = 'FEMA ESF#6 Shelter System, open shelters layer (live)';
  console.log(`[Flood] shelters live: ${openIds.size} open (${j.features.length} features) in ${When.ms(t0)} ms`);
  return file;
}

export async function fetchNational() {
  const t0 = performance.now();
  const base = 'https://mapservices.weather.noaa.gov/eventdriven/rest/services';
  const features = async (url, q) => {
    for (let a = 0; a < 2; a++) {
      const j = await get(url, q, 20000);
      if (j?.features && (j.features.length || a === 1)) return j.features;
      await new Promise(r => setTimeout(r, 2000)); // the service sometimes answers empty mid-update
    }
    return null;
  };
  const [wf, gf] = await Promise.all([
    features(`${base}/WWA/watch_warn_adv/MapServer/1/query`, { where: "phenom in ('FL','FA','FF','CF','LS') and sig in ('W','A','Y')", outFields: 'prod_type,phenom,sig,wfo,ends,expiration,issuance',
      returnGeometry: 'true', outSR: '4326', maxAllowableOffset: '0.01', geometryPrecision: '3', f: 'json' }),
    features(`${base}/water/riv_gauges/MapServer/0/query`, { where: "status in ('action','minor','moderate','major')", outFields: 'gaugelid,status,location,waterbody,state,obstime,observed,units,flood,moderate,major',
      returnGeometry: 'true', outSR: '4326', f: 'json' }),
  ]);
  if (!wf || !gf) return null;
  const num = v => (typeof v === 'number' ? v : v != null && v !== '' && Number.isFinite(+v) ? +v : null);
  const alerts = wf.filter(f => f.geometry?.rings).map(f => ({ event: f.attributes.prod_type ?? '', sig: f.attributes.sig ?? '', wfo: f.attributes.wfo,
    ends: f.attributes.ends ?? f.attributes.expiration, issued: f.attributes.issuance, rings: f.geometry.rings.filter(r => r.length >= 4) }));
  const gauges = gf.filter(f => num(f.geometry?.x) != null).map(f => { const a = f.attributes; return { lid: a.gaugelid ?? '', status: a.status ?? '', name: `${a.waterbody ?? ''} at ${a.location ?? ''}`,
    state: a.state, obstime: a.obstime, observed: num(a.observed), units: a.units, flood: num(a.flood), moderate: num(a.moderate), major: num(a.major), lat: num(f.geometry.y), lon: num(f.geometry.x) }; });
  console.log(`[Flood] national live: ${alerts.length} flood alert polygons, ${gauges.length} gauges at action+ in ${When.ms(t0)} ms`);
  return { fetched: iso(), source: 'NOAA NWS eventdriven map services (live)', alerts, gauges };
}

/** USGS EPQS 1 m lidar point query (feet NAVD88). */
export async function fetchGround(p) {
  const t0 = performance.now();
  const d = await get('https://epqs.nationalmap.gov/v1/json', { x: p[0].toFixed(6), y: p[1].toFixed(6), units: 'Feet', wkid: '4326' }, 15000);
  const v = typeof d?.value === 'number' ? d.value : parseFloat(d?.value);
  if (!Number.isFinite(v) || v <= -1000) { console.warn('[Flood] epqs no value'); return null; }
  console.log(`[Flood] epqs ground ${p[1].toFixed(4)},${p[0].toFixed(4)} = ${v.toFixed(1)} ft in ${When.ms(t0)} ms`);
  return v;
}

/** US Census Bureau geocoder (free, no key; its terms allow single-address lookups). It sends no CORS header, but
 * it answers JSONP, so one submitted query is geocoded with a script tag. Used only when the user presses "Search online". */
export function censusGeocode(address, timeout = 15000) {
  return new Promise(resolve => {
    const cb = `__fmCensus${Date.now()}${Math.floor(Math.random() * 1e6)}`;
    const s = document.createElement('script');
    const done = v => { clearTimeout(t); delete window[cb]; s.remove(); resolve(v); };
    const t = setTimeout(() => done(null), timeout);
    window[cb] = j => done((j?.result?.addressMatches ?? []).map(m => ({ name: m.matchedAddress, kind: 'address (US Census)', p: [m.coordinates.x, m.coordinates.y] })));
    const q = new URLSearchParams({ address, benchmark: 'Public_AR_Current', format: 'jsonp', callback: cb });
    s.src = `https://geocoding.geo.census.gov/geocoder/locations/onelineaddress?${q}`;
    s.onerror = () => done(null);
    document.head.appendChild(s);
  });
}
