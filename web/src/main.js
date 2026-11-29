import './style.css';
import { store, Counties, settings } from './store.js';
import { startCloud, status as cloudStatus, cloudEnabled, app, db, ai, appCheck } from './cloud.js';
import { Agent, windowLink } from './agents.js';
import { firebaseCheck, checkHtml } from './fbcheck.js';
import { ask, EXAMPLES, deviceStatus } from './assistant.js';
import { Depth, Say } from './say.js';
import { When, Geo, fmt } from './util.js';
import { waterFigure } from './water.js';
import { RISK_TITLE, RISK_COLOR, zoneMeaning, groundNote, SCENARIOS, SCENARIO_TAB, G, CAT_LABEL, CAT_COLOR, shelterTitle, shelterAddress, shelterZoneWarning, shelterOrg } from './flood.js';
import { censusGeocode } from './live.js';

const $ = s => document.querySelector(s);
const esc = s => String(s ?? '').replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
let tab = 'here', fmap = null, askMode = localStorage.getItem('fm.askMode') || 'auto';
const answers = [];

// ---------- tabs ----------
function setTab(t) {
  tab = t;
  document.querySelectorAll('.tabs button').forEach(b => b.setAttribute('aria-selected', b.dataset.tab === t));
  document.querySelectorAll('.tab').forEach(s => (s.hidden = s.id !== `tab-${t}`));
  if (t === 'map') ensureMap().then(() => fmap.resize());
  render();
}
document.querySelectorAll('.tabs button').forEach(b => b.addEventListener('click', () => setTab(b.dataset.tab)));

let mapP;
function ensureMap() {
  mapP ??= (async () => {
    const { FloodMap } = await import('./map.js');
    const m = new FloodMap($('#map'));
    m.onPick = p => { store.setSpot({ type: 'pin', p }); };
    await m.init();
    fmap = m;
    $('#zone-mode').value = m.zoneMode;
    return m;
  })();
  return mapP;
}

// ---------- place picker ----------
function renderPicker() {
  const sel = $('#spotPick');
  const cur = store.spot.type === 'preset' ? `preset:${store.spot.preset.id}` : store.spot.type === 'pin' ? 'pin' : 'gps';
  const opts = [`<option value="gps">My location (GPS)</option>`]
    .concat(store.presets.map(p => `<option value="preset:${p.id}">${esc(p.name)}</option>`))
    .concat(store.places.map(p => `<option value="place:${p.id}">★ ${esc(p.name)}</option>`))
    .concat(store.spot.type === 'pin' ? [`<option value="pin">${esc(store.spotLabel)}</option>`] : []);
  const html = opts.join('');
  if (sel.dataset.html !== html) { sel.innerHTML = html; sel.dataset.html = html; }
  sel.value = cur;
}
$('#spotPick').addEventListener('change', e => {
  const v = e.target.value;
  if (v === 'gps') store.setSpot({ type: 'gps' });
  else if (v.startsWith('preset:')) store.setSpot({ type: 'preset', preset: store.presets.find(p => p.id === v.slice(7)) });
  else if (v.startsWith('place:')) { const p = store.places.find(x => x.id === v.slice(6)); store.setSpot({ type: 'pin', p: [p.lon, p.lat], name: p.name }); }
  store.clearRoute();
});

// ---------- offline banner ----------
function renderBanner() {
  const b = $('#offline');
  b.hidden = store.online;
  if (store.online) return;
  const ages = store.ages.filter(a => a.id !== 'zones').map(a => `${a.what} ${a.date ? When.age(a.date) : '?'}`).join(' · ');
  b.innerHTML = `<b>OFFLINE</b> · working from saved data · ${esc(ages)}`;
}

// ---------- Here ----------
function renderHere() {
  const el = $('#tab-here');
  const r = store.report;
  if (!r) {
    el.innerHTML = `<div class="card"><h2>${esc(store.spotLabel)}</h2><p>${store.gpsDenied ? 'Location is off. Pick a demo place above, or tap the map to drop a pin.' : 'Waiting for your location… or pick a demo place above.'}</p></div>`;
    return;
  }
  const z = r.zone, risk = z?.risk;
  const loading = r.region && store.loading.has(r.region.id);
  const sc = r.scenario(store.scenario);
  const d = sc?.depthFt;
  const here = store.alertsHere.filter(a => /flood/i.test(a.event));
  const sh = store.nearestShelters(1)[0];
  el.innerHTML = `
  <div class="card zone" style="border-color:${risk ? RISK_COLOR[risk] : '#555'}">
    <div class="label">${esc(r.label)}${r.region ? ` · ${esc(r.region.name)}` : ''}</div>
    ${loading ? '<h2>Loading the county pack…</h2>' : `<h2 style="color:${risk ? RISK_COLOR[risk] : '#ddd'}">${risk ? RISK_TITLE[risk] : r.region ? 'NO FEMA ZONE HERE' : 'OUTSIDE THE OFFLINE PACKS'}</h2>
    ${z ? `<div class="big">Zone ${esc(z.zone)}${z.subtype ? ` <span class="sub">${esc(z.subtype.toLowerCase())}</span>` : ''}</div>` : ''}
    <p>${esc(zoneMeaning(z))}</p>`}
    ${r.ground ? `<p class="small">${esc(groundNote(r.ground))}</p>` : ''}
    ${r.bfe ? `<p class="small">${esc(r.bfe.method)}.</p>` : ''}
  </div>
  ${here.length ? `<div class="card alert">${here.map(a => { const e = When.parse(a.ends) ?? When.parse(a.expires); return `<div><b>${esc(a.event)}</b>${e ? ` until ${When.short(e)}` : ''}</div><div class="small">${esc(a.headline)}</div>`; }).join('')}</div>` : ''}
  <div class="card water">
    <div class="label">How deep could it get here?</div>
    <div class="seg" role="tablist">${SCENARIOS.map(k => `<button data-sc="${k}" aria-selected="${k === store.scenario}">${SCENARIO_TAB[k]}</button>`).join('')}</div>
    <div class="sctitle">${esc(sc?.title ?? '')}</div>
    ${d != null ? `<div class="depth" style="color:${d > 0.05 ? '#33d6ff' : '#3ddc84'}" aria-label="${esc(Depth.phrase(d))}">${d > 0.05 ? Depth.feet(d) : 'Dry'}</div>
      <div class="band">${d > 0.05 ? `${esc(Depth.band(d))} on an adult (5'9")` : `Water stays ${Depth.feet(-d)} below this spot`}</div>
      ${Depth.carLine(d) ? `<div class="warn">🚗 ${esc(Depth.carLine(d))}</div>` : ''}
      ${d >= Depth.doorFt ? `<div class="warn">🚪 Over the top of a doorway (6'8")</div>` : ''}`
    : `<div class="band">No depth for this scenario</div><p class="small">${esc(sc?.method ?? '')}</p>`}
    ${waterFigure(Math.max(0, d ?? 0), d != null)}
    ${d != null && sc ? `<details><summary>How this is worked out, and how sure it is</summary><p>${esc(sc.method)}</p>${sc.uncertainty ? `<p class="unc">${esc(sc.uncertainty)}</p>` : ''}
      <p class="small">Source: ${esc(sc.source)}${sc.asOf ? ` · ${When.short(sc.asOf)} (${When.age(sc.asOf)})` : ''}</p></details>` : ''}
  </div>
  ${sh ? `<div class="card"><div class="label">Nearest shelter (straight line)</div><h3>${esc(shelterTitle(sh[0]))}</h3>
    <div class="small">${esc(shelterAddress(sh[0]))} · ${Say.mi(sh[1])} ${Geo.bearing(store.point, [sh[0].lon, sh[0].lat])} · ${sh[0].open ? '<b class="ok">OPEN (FEMA)</b>' : 'designated shelter, not reported open'}${shelterOrg(sh[0]) ? ` · ${esc(shelterOrg(sh[0]))}` : ''}</div>
    ${shelterZoneWarning(sh[0]) ? `<div class="warn">${esc(shelterZoneWarning(sh[0]))}</div>` : ''}
    <button class="primary" id="here-route">Safe route to the nearest shelter</button></div>` : ''}
  ${r.gauges.length ? `<div class="card"><div class="label">Gauges near here</div>${r.gauges.slice(0, 4).map(({ gauge: g, meters }) => { const w = G.worst(g), l = G.latest(g), c = G.crest(g);
    return `<div class="gauge"><span class="dot" style="background:${CAT_COLOR[w]}"></span><div><b>${esc(g.name)}</b> <span class="small">${Geo.miles(meters)}</span><div class="small">${CAT_LABEL[w]}${l ? ` · stage ${fmt(l.v, 1)} ft (${When.age(When.parse(l.t))})` : ''}${c ? ` · crest ${fmt(c.v, 1)} ft` : ''}</div></div></div>`; }).join('')}</div>` : ''}
  <div class="row"><button id="save-place" class="small">★ Save this place</button></div>
  <p class="disclaimer">Estimates for awareness, not an official forecast. Follow evacuation orders from local officials.</p>`;
  el.querySelectorAll('[data-sc]').forEach(b => b.addEventListener('click', () => { store.scenario = b.dataset.sc; render(); }));
  el.querySelector('#here-route')?.addEventListener('click', () => { setTab('map'); routeShelter(); });
  el.querySelector('#save-place')?.addEventListener('click', () => { const n = prompt('Name this place', store.spotLabel); if (n) store.savePlace(n, store.point); });
}

// ---------- Map route panel ----------
async function routeShelter() {
  const p = store.point; if (!p) return;
  await ensureMap();
  $('#route-card').hidden = false; $('#route-card').innerHTML = '<p>Finding the safest way to a shelter…</p>';
  const r = await store.routeToNearestShelter(p, store.spotLabel, $('#mode').value);
  if (!r) renderRouteCard();
}
$('#go-shelter').addEventListener('click', routeShelter);
$('#zone-mode').addEventListener('change', e => fmap?.setZoneMode(e.target.value));
let sugT;
$('#dest').addEventListener('input', e => { clearTimeout(sugT); sugT = setTimeout(() => suggest(e.target.value), 150); });
$('#dest').addEventListener('keydown', e => { if (e.key === 'Enter') { const first = $('#dest-list li'); if (first) first.click(); } });
async function suggest(q, online = null) {
  const ul = $('#dest-list');
  if (!q.trim()) { ul.hidden = true; return; }
  const items = online ?? await store.find(q, 8);
  const label = online ? 'Online results (US Census geocoder)' : store.online ? 'Offline results from saved area · press "Search online" for other addresses' : 'Offline results from saved area';
  ul.innerHTML = `<li class="hint">${label}</li>` + (items.length ? items.map((it, i) => `<li data-i="${i}"><b>${esc(it.name)}</b> <span class="small">${esc(it.kind)}</span></li>`).join('') : '<li class="hint">No match</li>');
  ul.hidden = false;
  ul.querySelectorAll('li[data-i]').forEach(li => li.addEventListener('click', async () => {
    const it = items[+li.dataset.i]; ul.hidden = true; $('#dest').value = it.name;
    const p = store.point; if (!p) return;
    $('#route-card').hidden = false; $('#route-card').innerHTML = '<p>Routing…</p>';
    await store.routeTo({ from: p, fromName: store.spotLabel, to: it.p, toName: it.name, mode: $('#mode').value });
    renderRouteCard();
  }));
}
$('#online-search').addEventListener('click', async () => {
  const q = $('#dest').value.trim(); if (!q) return;
  if (!store.online) { suggest(q); return; }
  const near = store.currentRegion?.name ?? '';
  const res = await censusGeocode(/\b(NJ|PA|New Jersey|Pennsylvania)\b/i.test(q) || !near ? q : `${q}, ${near.replace(' County', '')}`);
  console.log(`[Flood] search q=${q} source=online(census) results=${res?.length ?? 'error'}`);
  suggest(q, res ?? []);
});

function renderRouteCard() {
  const c = $('#route-card'), r = store.route;
  if (!r) { if (store.routeError) { c.hidden = false; c.innerHTML = `<p class="warn">${esc(store.routeError)}</p>`; } else c.hidden = true; return; }
  c.hidden = false;
  const destZone = store.zoneAt(r.to);
  c.innerHTML = `<div class="summary ${r.blockedUsed ? 'bad' : r.zoneUsed ? 'mid' : 'good'}">${esc(r.summary)}</div>
    ${r.inundNote ? `<p class="${r.underwaterUsed ? 'warn' : 'small'}">${r.underwaterUsed ? `⚠ Still uses ${r.underwaterUsed} street segment${r.underwaterUsed === 1 ? '' : 's'} forecast underwater: no dry way exists.` : r.underwaterAvoided ? `Avoids ${r.underwaterAvoided} segment${r.underwaterAvoided === 1 ? '' : 's'} forecast underwater.` : 'No segment on this route is forecast underwater.'} Water level from the ${esc(r.inundNote)}.</p>` : r.note ? `<p class="small">${esc(r.note)}</p>` : ''}
    ${r.shelter && shelterZoneWarning(r.shelter) ? `<p class="warn">${esc(shelterZoneWarning(r.shelter))}</p>` : ''}
    ${destZone && !r.shelter ? `<p class="small">Destination is in FEMA zone ${esc(destZone.zone)} (${RISK_TITLE[destZone.risk].toLowerCase()}).</p>` : ''}
    <details><summary>${r.steps.length} steps · computed in ${r.ms} ms on this device</summary><ol>${r.steps.map(s => `<li>${esc(s.text)}${s.meters > 0 ? ` · ${Say.mi(s.meters)}` : ''}</li>`).join('')}</ol></details>
    <div class="row"><a class="button" target="_blank" rel="noopener" href="${esc(r.google)}">Open in Google Maps</a><button class="small" id="clear-route">Clear</button></div>
    <p class="small">Google Maps gets ${r.handoffWaypoints.length} waypoint${r.handoffWaypoints.length === 1 ? '' : 's'} where this route leaves the plain shortest path; Google may still route differently between them.</p>`;
  c.querySelector('#clear-route').addEventListener('click', () => store.clearRoute());
}

// ---------- Ask ----------
async function renderAsk() {
  const el = $('#tab-ask');
  if (!el.dataset.built) {
    el.dataset.built = 1;
    el.innerHTML = `<div class="card"><div class="label">Ask about the flood at <span id="ask-place"></span></div>
      <form id="ask-form" class="row"><input id="ask-q" type="search" placeholder="Am I in a flood zone?" aria-label="Question"><button class="primary">Ask</button></form>
      <div class="chips">${EXAMPLES.map(q => `<button class="chip">${esc(q)}</button>`).join('')}</div>
      <div class="row small">Model: <select id="ask-mode"><option value="auto">Auto (on device first)</option><option value="device">On device only</option><option value="cloud">Cloud only</option></select> <span id="dev-status"></span></div></div>
      <div id="answers"></div>`;
    el.querySelector('#ask-form').addEventListener('submit', e => { e.preventDefault(); const q = $('#ask-q').value.trim(); if (q) runAsk(q); });
    el.querySelectorAll('.chip').forEach(b => b.addEventListener('click', () => runAsk(b.textContent)));
    el.querySelector('#ask-mode').value = askMode;
    el.querySelector('#ask-mode').addEventListener('change', e => { askMode = e.target.value; localStorage.setItem('fm.askMode', askMode); });
    const showDev = s => { $('#dev-status').innerHTML = s === 'available' ? 'Gemini Nano ready in this browser' : s === 'unavailable' ? 'No on-device model in this browser: cloud or data-only'
      : `Gemini Nano: ${esc(s)} <button class="small" id="dev-get">Turn on the on-device model</button>`;
      $('#dev-get')?.addEventListener('click', async () => { // user gesture: Chrome downloads / registers Gemini Nano
        $('#dev-status').textContent = 'Preparing Gemini Nano…';
        try { const o = { expectedInputs: [{ type: 'text', languages: ['en'] }], expectedOutputs: [{ type: 'text', languages: ['en'] }] };
          (await self.LanguageModel.create({ ...o, monitor(m) { m.addEventListener('downloadprogress', e => { $('#dev-status').textContent = `Downloading Gemini Nano ${Math.round(e.loaded * 100)}%`; }); } })).destroy(); }
        catch (e) { console.warn('[Flood] nano create failed', e.message); }
        showDev(await deviceStatus());
      }); };
    deviceStatus().then(showDev);
  }
  $('#ask-place').textContent = store.spotLabel;
  $('#answers').innerHTML = answers.map(a => `<div class="card answer"><div class="q">${esc(a.q)}</div>${a.pending ? '<p>Thinking…</p>' : `<p>${esc(a.text)}</p>
    <div class="meta"><span class="badge ${a.source === 'CLOUD' ? 'cloud' : 'device'}">${esc(a.source)}</span> ${a.ms} ms · tools: ${esc(a.tools.join(', ') || '-')}${a.note ? ` · ${esc(a.note)}` : ''}</div>`}</div>`).reverse().join('');
}
async function runAsk(q) {
  const a = { q, pending: true }; answers.push(a); render();
  Object.assign(a, await ask(q, askMode), { pending: false });
  render();
  return a;
}

// ---------- Live ----------
function renderLive() {
  const el = $('#tab-live');
  const gauges = Object.values(store.gauges?.value.gauges ?? {}).map(g => ({ g, w: G.worst(g), d: store.point ? Geo.dist(store.point, [g.lon, g.lat]) : 0 })).sort((a, b) => a.d - b.d).slice(0, 12);
  const alerts = store.activeAlerts.filter(a => /flood/i.test(a.event));
  el.innerHTML = `<div class="card"><div class="label">Data on this device</div>
    ${store.ages.map(a => `<div class="age"><b>${esc(a.what)}</b> <span>${a.date ? `${When.short(a.date)} · ${When.age(a.date)}` : '?'} · ${esc(a.origin)}</span></div>`).join('')}
    <div class="row"><button id="refresh" class="primary" ${store.online ? '' : 'disabled'}>${store.refreshing ? 'Updating…' : 'Update live data'}</button></div>
    ${store.lastResult ? `<p class="small">${esc(store.lastResult)} (${When.age(store.lastRefresh)})</p>` : ''}
    <p class="small">Sources: NWS api.weather.gov alerts, NOAA NWPS gauges, NOAA CO-OPS tides, FEMA open shelters, NOAA eventdriven national layers, USGS EPQS ground. Fetched straight from this browser; each copy is kept with its time.</p></div>
  <div class="card"><div class="label">Flood alerts in NJ + PA (${alerts.length})</div>${alerts.map(a => { const e = When.parse(a.ends) ?? When.parse(a.expires); return `<div class="alertrow"><b>${esc(a.event)}</b>${e ? ` until ${When.short(e)}` : ''}<div class="small">${esc(a.area.slice(0, 180))}</div></div>`; }).join('') || '<p>None active.</p>'}</div>
  <div class="card"><div class="label">Gauges nearest to you</div>${gauges.map(({ g, w, d }) => { const l = G.latest(g), c = G.crest(g);
    return `<div class="gauge"><span class="dot" style="background:${CAT_COLOR[w]}"></span><div><b>${esc(g.name)}</b> <span class="small">${Geo.miles(d)}</span><div class="small">${CAT_LABEL[w]}${l ? ` · ${fmt(l.v, 1)} ft ${When.age(When.parse(l.t))}` : ''}${c ? ` · forecast crest ${fmt(c.v, 1)} ft` : ''}${g.categories?.minor != null ? ` · flood stage ${fmt(g.categories.minor, 1)} ft` : ''}</div></div></div>`; }).join('')}</div>`;
  el.querySelector('#refresh').addEventListener('click', () => store.refreshAll('button'));
}

// ---------- Agents ----------
// The same agents as the phone apps. On the web they reach each other between HighGround windows on this computer;
// the offline phone-to-phone network needs the phone apps' radios.
let agent = null;
function startAgent() {
  if (agent || typeof BroadcastChannel === 'undefined') return;
  agent = new Agent(windowLink(), {
    point: () => store.point, online: () => navigator.onLine,
    shelters: () => store.nearestShelters(8).map(([sh]) => ({ name: shelterTitle(sh), lat: sh.lat, lon: sh.lon })),
    route: async sh => { const r = await store.routeTo({ from: store.point, fromName: store.spotLabel, to: [sh.lon, sh.lat], toName: sh.name, mode: 'walk' }); return r ? `${Say.mi(r.meters)} on foot, around the water` : null; },
  });
  agent.addEventListener('change', () => { if (tab === 'agents') renderAgents(); });
}
function renderAgents() {
  startAgent();
  const el = $('#tab-agents'), a = agent, typed = el.querySelector('#agent-text')?.value || '';
  if (!a) { el.innerHTML = '<div class="card">This browser cannot run the agents.</div>'; return; }
  const who = l => l.who === 'owner' ? 'You' : l.who === 'mine' ? `Your agent ${a.id}` : l.who === 'tool' ? '' : `Agent ${esc(l.who)}`;
  el.innerHTML = `<div class="card"><div class="label">My agent ${esc(a.id)}</div>
      <div class="small">${a.peers.size ? `<span class="ok">${a.peers.size} agent${a.peers.size === 1 ? '' : 's'} in reach: ${[...a.peers].map(esc).join(', ')}</span>` : 'No agent in reach yet. Open HighGround in a second window to see two agents work it out.'}</div>
      <p class="small">On the phones the agents talk phone to phone with no internet (Wi-Fi and Bluetooth). A browser has no such radio, so here they reach HighGround windows on this computer. Same rules: names, numbers and addresses are taken out first; agents share what their owners know, never where a person is.</p>
      <label class="small"><input type="checkbox" id="agent-share" ${a.shareReports ? 'checked' : ''}> My agent may answer others from my reports</label></div>
    ${a.cards.map(c => `<div class="card"${c.kind === 'plan' ? ' style="border:1px solid #30d158"' : ''}>${c.kind === 'plan' ? '<div class="label ok">YOUR AGENT WORKED OUT</div>' : ''}<b>${esc(c.title)}</b><div class="small" style="white-space:pre-line">${esc(c.detail)}</div>${c.status ? `<div class="ok small">${esc(c.status)}</div>` : ''}${c.shelter && c.status ? `<button class="small" data-agent-route="${esc(c.id)}">See the route on the map</button>` : ''}</div>`).join('')}
    <div class="card">${a.log.length ? a.log.map(l => l.who === 'tool' ? `<div class="small" style="opacity:.7">${esc(l.text)}</div>` : `<div style="margin:6px 0;text-align:${l.who === 'owner' || l.who === 'mine' ? 'right' : 'left'}"><div class="small">${who(l)}${l.engine ? ' · no model, rules on this device' : ''}</div><div>${esc(l.text)}</div></div>`).join('') : '<div class="small">Tell your agent what you need or what you see.</div>'}</div>
    <div class="card"><input id="agent-text" placeholder="I need… / I see…" style="width:100%" /><div style="margin-top:8px"><button id="agent-send">Send</button> <button id="agent-sos" style="background:#ff453a;color:#fff">SOS</button></div></div>`;
  const box = el.querySelector('#agent-text'); box.value = typed;
  const go = sos => { const t = box.value.trim() || (sos ? 'I am trapped by the water and need rescue.' : ''); if (!t) return; box.value = ''; a.ask(t, sos); };
  el.querySelector('#agent-send').onclick = () => go(false); el.querySelector('#agent-sos').onclick = () => go(true);
  box.onkeydown = e => { if (e.key === 'Enter') go(false); };
  el.querySelector('#agent-share').onchange = e => { a.shareReports = e.target.checked; };
  el.querySelectorAll('[data-agent-route]').forEach(b => b.onclick = () => setTab('map'));
}

// ---------- Offline ----------
async function renderOffline() {
  const el = $('#tab-offline');
  const rows = await Promise.all(store.regions.map(async r => ({ r, st: await store.packStatus(r.fips) })));
  const dev = await deviceStatus();
  el.innerHTML = `<div class="card"><div class="label">County packs for airplane mode</div>
    <p class="small">Each pack: FEMA zones, ground grid, gauges, shelters (flood-checked), the OSM road graph and search index, and the county street map. From Firebase Hosting, checked and kept in this browser.</p>
    ${rows.map(({ r, st }) => `<div class="pack"><div><b>${esc(r.name)}</b> <span class="small">v${r.manifest.version} · ${(r.manifest.total_bytes / 1048576).toFixed(1)} MB · ${st.have}/${st.total} files on device</span></div>
      ${store.downloading.has(r.fips) ? '<span class="small">saving…</span>' : st.have === st.total ? `<span class="ok">✓ works offline</span> <button class="small" data-rm="${r.fips}">Remove</button>` : `<button class="small primary" data-save="${r.fips}" ${store.online ? '' : 'disabled'}>Save offline</button>`}</div>`).join('')}
    <label class="small"><input type="checkbox" id="with-us"> also save the USA overview map (24 MB, zoom 0-7)</label>
    ${store.packNote ? `<p class="small">${esc(store.packNote)}</p>` : ''}</div>
  <div class="card"><div class="label">Saved places</div>${store.places.map(p => `<div class="pack"><span>★ ${esc(p.name)} <span class="small">${p.ground1m != null ? `ground ${fmt(p.ground1m, 1)} ft (1 m lidar, pinned)` : ''}</span></span><button class="small" data-place="${p.id}">Remove</button></div>`).join('') || '<p class="small">None yet. Use "Save this place" on the Here tab.</p>'}
    <p class="small">Kept on this device${cloudStatus.uid ? ' and synced to Firestore (users/{uid}/places, anonymous sign-in)' : ''}.</p></div>
  <div class="card"><div class="label">Cloud and model</div>
    <div class="small">Firebase: ${cloudEnabled ? 'on' : 'off'} · Auth: ${esc(cloudStatus.auth)} · App Check: ${esc(cloudStatus.appCheck)} · Remote Config: ${esc(cloudStatus.rc)}</div>
    <div class="small">On-device model (Gemini Nano in Chrome): ${esc(dev)} · Cloud model: ${esc(settings.model_cloud)}</div>
    <p><button id="fb-check">Run the Firebase check</button> <span class="small">every Firebase product this page uses, called for real</span></p><div id="fb-rows">${fbRows}</div></div>
  <p class="disclaimer">Map data © OpenStreetMap contributors (ODbL) · Protomaps · FEMA NFHL · USGS 3DEP · NOAA NWS/NWPS/CO-OPS · FEMA ESF#6 shelters.</p>`;
  el.querySelectorAll('[data-save]').forEach(b => b.addEventListener('click', () => store.savePack(b.dataset.save, { withNational: $('#with-us').checked })));
  el.querySelectorAll('[data-rm]').forEach(b => b.addEventListener('click', () => store.removePack(b.dataset.rm)));
  el.querySelectorAll('[data-place]').forEach(b => b.addEventListener('click', () => store.removePlace(b.dataset.place)));
  $('#fb-check').onclick = runFirebaseCheck;
}
let fbRows = '';
async function runFirebaseCheck() {
  if (!cloudEnabled) { fbRows = '<p class="small">No Firebase project in this build.</p>'; return render(); }
  fbRows = '<p class="small">running…</p>'; { const box = $('#fb-rows'); if (box) box.innerHTML = fbRows; }
  await firebaseCheck({ app, db, ai, appCheck, model: settings.model_cloud, scratch: uid => ['users', uid, 'checks', 'web'] }, (_, rows) => { fbRows = checkHtml(rows); const box = $('#fb-rows'); if (box) box.innerHTML = fbRows; });
}

// ---------- render ----------
let rq = false;
function render() {
  if (rq) return; rq = true;
  requestAnimationFrame(() => {
    rq = false;
    renderPicker(); renderBanner();
    if (tab === 'here') renderHere();
    if (tab === 'map') renderRouteCard();
    if (tab === 'ask') renderAsk();
    if (tab === 'live') renderLive();
    if (tab === 'agents') renderAgents();
    if (tab === 'offline') renderOffline();
  });
}
store.addEventListener('change', render);

// ---------- start + demo URL params (mirror the iOS FLOOD_DEMO_* launch flags) ----------
if (import.meta.env.DEV) window.__hg = { store, shelterTitle };   // test hook, dev server only
const params = new URLSearchParams(location.search);
async function demo() {
  const keys = [...params.keys()];
  if (!keys.length) return;
  console.log(`[Flood] demo params ${keys.map(k => `${k}=${params.get(k)}`).join(' ')}`);
  const place = params.get('place')?.toLowerCase();
  if (place) { const pr = store.presets.find(p => p.id === place); if (pr) store.setSpot({ type: 'preset', preset: pr }); else console.warn(`[Flood] demo place ${place} unknown; presets: ${store.presets.map(p => p.id).join(',')}`); }
  const sc = { '100yr': 'base', '100-yr': 'base', base: 'base', forecast: 'forecast', now: 'now', record: 'record' }[params.get('scenario')?.toLowerCase()];
  if (sc) store.scenario = sc;
  const t = params.get('tab')?.toLowerCase();
  const asks = (params.get('asks') ?? params.get('ask') ?? '').split('|').map(s => s.trim()).filter(Boolean);
  if (t) setTab(t); else if (asks.length) setTab('ask');
  if (params.get('refresh') === '1') store.refreshAll('demo flag');
  await store.whenLoaded();
  if (params.get('zoom')) { await ensureMap(); fmap.jump(store.point, +params.get('zoom')); }
  if (params.get('route') === '1' || params.get('route_to')) {
    if (!t) setTab('map');
    await ensureMap();
    const mode = params.get('route_mode') === 'walk' ? 'walk' : 'drive';
    let start = store.point ? { name: store.spotLabel, p: store.point } : null;
    if (params.get('route_from')) start = await store.resolve(params.get('route_from'));
    if (start) {
      const to = params.get('route_to');
      if (to) { const dest = await store.resolve(to); if (dest) await store.routeTo({ from: start.p, fromName: start.name, to: dest.p, toName: dest.name, mode }); else console.warn(`[Flood] demo route: destination '${to}' not found`); }
      else await store.routeToNearestShelter(start.p, start.name, mode);
      renderRouteCard();
    }
  }
  if (params.has('check')) { setTab('offline'); await runFirebaseCheck(); }
  if (params.get('agent_post')) { setTab('agents'); for (const p of params.get('agent_post').split('|')) agent?.post(p); }
  if (params.get('agent_ask')) { setTab('agents'); await new Promise(r => setTimeout(r, 1500)); agent?.ask(params.get('agent_ask')); }
  for (const q of asks) await runAsk(q);
  if (asks.length) console.log(`[Flood] demo asks done n=${asks.length}`);
  window.__demoDone = true;
}
const waitFor = (fn, ms) => new Promise(res => { const t0 = Date.now(); const tick = () => (fn() || Date.now() - t0 > ms ? res() : setTimeout(tick, 100)); tick(); });

window.floodTest = { store, ask: (q, m) => ask(q, m ?? askMode), runAsk, setTab, ensureMap: () => ensureMap(), get map() { return fmap; }, Counties, Say, Depth };

(async () => {
  await store.start();
  render();
  startCloud();
  if (store.spot.type === 'gps') store.startGPS();
  await demo();
  window.__ready = true;
  if ('serviceWorker' in navigator && import.meta.env.PROD) navigator.serviceWorker.register(`${import.meta.env.BASE_URL}sw.js`, { scope: import.meta.env.BASE_URL }).catch(e => console.warn('[Flood] sw failed', e.message));
})();
