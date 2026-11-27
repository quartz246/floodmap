// Pure fetch + normalise logic for the live summaries (no Firebase imports, so it is testable with plain node).

export interface RegionCfg {
  fips: string;           // "34017"
  name: string;           // "Hudson County, NJ"
  state: string;          // "NJ"
  bbox: number[];         // west, south, east, north
  gauges: string[];       // NWPS lids
  tides: string[];        // CO-OPS station ids
}

export interface LiveAlert {
  id: string; event: string; severity: string; headline: string; sender: string;
  sent: string | null; onset: string | null; ends: string | null; expires: string | null;
  description: string; instruction: string; ugc: string[];
}

export interface LiveSummary {
  fips: string;
  name: string;
  updated_at: string;
  alerts: LiveAlert[];
  gauges: Record<string, { obs: [string, number] | null; crest: [string, number] | null; fcst_issued: string | null; obs_series: [string, number][] }>;
  tides: Record<string, { obs: [string, number] | null; next_high: [string, number] | null }>;
  shelters_open: { id: number; name: string; lat: number; lon: number; status: string; updated_at: string }[];
  errors: string[];
}

const UA = { "User-Agent": "floodmap-demo/1.0", Accept: "application/geo+json, application/json" };

async function getJSON(url: string, timeoutMs = 15000): Promise<any> {
  const ctl = new AbortController();
  const t = setTimeout(() => ctl.abort(), timeoutMs);
  try {
    const r = await fetch(url, { headers: UA, signal: ctl.signal });
    if (!r.ok) throw new Error(`http ${r.status} ${url}`);
    return await r.json();
  } finally {
    clearTimeout(t);
  }
}

/** NWS alerts for a state, keyed later by county through the alert's SAME (county FIPS) codes. */
export async function stateAlerts(state: string): Promise<any[]> {
  const d = await getJSON(`https://api.weather.gov/alerts/active?area=${state}`);
  return d.features ?? [];
}

export function alertsForCounty(features: any[], fips: string): LiveAlert[] {
  const same = "0" + fips;
  return features
    .map((f) => f.properties)
    .filter((p) => (p?.geocode?.SAME ?? []).includes(same))
    .map((p) => ({
      id: p.id, event: p.event ?? "", severity: p.severity ?? "", headline: p.headline ?? "", sender: p.senderName ?? "",
      sent: p.sent ?? null, onset: p.onset ?? null, ends: p.ends ?? null, expires: p.expires ?? null,
      description: String(p.description ?? "").slice(0, 1500), instruction: String(p.instruction ?? "").slice(0, 800),
      ugc: p.geocode?.UGC ?? [],
    }));
}

async function gauge(lid: string) {
  const d = await getJSON(`https://api.water.noaa.gov/nwps/v1/gauges/${lid}/stageflow`);
  const pts = (s: any): [string, number][] =>
    (s?.data ?? []).filter((p: any) => p.primary != null && p.primary > -999).map((p: any) => [p.validTime, p.primary] as [string, number]);
  const obs = pts(d.observed), fc = pts(d.forecast);
  const now = Date.now() - 30 * 60 * 1000;
  const future = fc.filter(([t]) => Date.parse(t) >= now);
  const crest = future.length ? future.reduce((a, b) => (b[1] > a[1] ? b : a)) : null;
  const series = obs.slice(-96).filter((_, i) => i % 4 === 0);
  return { obs: obs.length ? obs[obs.length - 1] : null, crest, fcst_issued: d.forecast?.issuedTime ?? null, obs_series: series };
}

async function tide(id: string) {
  const fmt = (d: Date) => d.toISOString().slice(0, 16).replace("T", " ").replace(/-/g, "");
  const now = new Date();
  const base = `https://api.tidesandcurrents.noaa.gov/api/prod/datagetter?station=${id}&datum=NAVD&units=english&time_zone=gmt&format=json&application=floodmap-demo`;
  const wl = await getJSON(`${base}&product=water_level&date=latest`);
  const hl = await getJSON(`${base}&product=predictions&interval=hilo&begin_date=${encodeURIComponent(fmt(now))}&end_date=${encodeURIComponent(fmt(new Date(now.getTime() + 36 * 3600e3)))}`);
  const last = wl.data?.[0];
  const high = (hl.predictions ?? []).find((p: any) => p.type === "H");
  return {
    obs: last ? ([last.t, parseFloat(last.v)] as [string, number]) : null,
    next_high: high ? ([high.t, parseFloat(high.v)] as [string, number]) : null,
  };
}

async function openShelters(bbox: number[]) {
  const [w, s, e, n] = [bbox[0] - 0.1, bbox[1] - 0.1, bbox[2] + 0.1, bbox[3] + 0.1];
  const url = "https://gis.fema.gov/arcgis/rest/services/NSS/FEMA_NSS/MapServer/0/query?where=1%3D1&outFields=shelter_id,shelter_name,shelter_status&returnGeometry=true&outSR=4326&f=json"
    + `&geometry=${w},${s},${e},${n}&geometryType=esriGeometryEnvelope&inSR=4326`;
  const d = await getJSON(url);
  const now = new Date().toISOString();
  return (d.features ?? []).map((f: any) => {
    const a: any = {};
    for (const k of Object.keys(f.attributes ?? {})) a[k.toLowerCase()] = f.attributes[k];
    return { id: a.shelter_id, name: a.shelter_name ?? "", lat: f.geometry?.y, lon: f.geometry?.x, status: a.shelter_status ?? "OPEN", updated_at: now };
  });
}

/** One region's summary. Every source is optional: a failure is recorded in errors[], never thrown. */
export async function summarize(r: RegionCfg, stateFeatures: any[] | null): Promise<LiveSummary> {
  const errors: string[] = [];
  const out: LiveSummary = { fips: r.fips, name: r.name, updated_at: new Date().toISOString(), alerts: [], gauges: {}, tides: {}, shelters_open: [], errors };
  if (stateFeatures) out.alerts = alertsForCounty(stateFeatures, r.fips);
  else errors.push("alerts");
  await Promise.all([
    ...r.gauges.map(async (lid) => { try { out.gauges[lid] = await gauge(lid); } catch (e) { errors.push(`gauge ${lid}`); } }),
    ...r.tides.map(async (id) => { try { out.tides[id] = await tide(id); } catch (e) { errors.push(`tide ${id}`); } }),
    (async () => { try { out.shelters_open = await openShelters(r.bbox); } catch (e) { errors.push("shelters"); } })(),
  ]);
  return out;
}

/** Warnings in `next` that were not in `prev` (by alert id): these trigger a push. */
export function newWarnings(prev: LiveAlert[] | undefined, next: LiveAlert[]): LiveAlert[] {
  const seen = new Set((prev ?? []).map((a) => a.id));
  return next.filter((a) => /warning/i.test(a.event) && /flood/i.test(a.event) && !seen.has(a.id));
}
