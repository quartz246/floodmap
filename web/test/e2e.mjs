// End-to-end check in headless Chrome against hosting/ served locally (scripts/serve-hosting.mjs) or the live site.
// Usage: node test/e2e.mjs [base] [shotsDir] [--nano]
import puppeteer from 'puppeteer-core';
import fs from 'node:fs';
const base = process.argv[2] || 'http://127.0.0.1:8192/app/';
const shots = (process.argv[3] && !process.argv[3].startsWith('--') ? process.argv[3] : '') || '/tmp/scratch/shots/';
const nano = process.argv.includes('--nano');
const only = (process.argv.find(a => a.startsWith('--only=')) || '').slice(7).split(',').filter(Boolean);
const run = s => !only.length || only.includes(s);
fs.mkdirSync(shots, { recursive: true });
const args = ['--headless=new', '--no-sandbox', '--no-first-run', '--window-size=430,932', '--ignore-gpu-blocklist'];
const opts = { executablePath: '/usr/bin/google-chrome', args };
if (nano) {
  Object.assign(opts, { ignoreDefaultArgs: true, userDataDir: '/home/user/devpost/hybridai/chrome-profile' });
  args.push('--enable-features=OptimizationGuideOnDeviceModel:BypassPerfRequirement/true,PromptAPIForGeminiNano,PromptAPIForGeminiNanoMultimodalInput', '--enable-unsafe-webgpu', '--use-gl=angle', '--use-angle=gl-egl');
} else args.push('--use-angle=swiftshader', '--enable-unsafe-swiftshader', `--user-data-dir=/tmp/scratch/profile-${Date.now()}`);
const b = await puppeteer.launch(opts);
const p = await b.newPage();
await p.emulateTimezone('America/New_York');
await p.setViewport({ width: 430, height: 932, deviceScaleFactor: 2 });
const logs = [];
p.on('console', m => { const t = m.text(); logs.push(t); if (/\[Flood\] (route|nearest|ask|map drawn|basemap|network|pack|shelters ranked|search)|error|Error|failed/i.test(t)) console.log('  PAGE', t.slice(0, 400)); });
p.on('pageerror', e => console.log('  PAGEERR', e.message));
p.on('requestfailed', r => { if (!/firestore|googleapis/.test(r.url())) console.log('  REQFAIL', r.url().slice(0, 140), r.failure()?.errorText); });
const sleep = ms => new Promise(r => setTimeout(r, ms));
const open = async q => { await p.goto(base + q, { waitUntil: 'load' }); await p.waitForFunction('window.__ready === true', { timeout: 120000 }); };
const report = () => p.evaluate(() => { const r = floodTest.store.report; return { label: r.label, zone: r.zone?.zone, ground: r.ground?.ft, groundSrc: r.ground?.source, bfe: r.bfe?.ft, depths: Object.fromEntries(r.scenarios.map(s => [s.kind, s.depthFt == null ? null : +s.depthFt.toFixed(2)])) }; });
const mapIdle = async () => { await p.waitForFunction(() => floodTest.map?.map?.loaded() && floodTest.map.map.areTilesLoaded(), { timeout: 90000 }).catch(() => console.log('  (map tiles still loading)')); await sleep(1500); return p.evaluate(() => { floodTest.map.logIdle(); return floodTest.map.stats; }); };

if (run('depth')) {
  for (const place of ['hoboken', 'eastwick', 'manville', 'oceancity', 'manayunk']) {
    await open(`?place=${place}`);
    await p.waitForFunction(() => floodTest.store.report?.region && floodTest.store.regionData[floodTest.store.report.region.id], { timeout: 60000 });
    console.log('DEPTH', place, JSON.stringify(await report()));
  }
  await p.screenshot({ path: shots + 'here_manayunk.png' });
  await open('?place=hoboken');
  await p.waitForFunction(() => floodTest.store.regionData.c34017);
  await sleep(500);
  await p.screenshot({ path: shots + 'here_hoboken.png' });
  await p.evaluate(() => document.querySelector('.figure').scrollIntoView({ block: 'center' }));
  await p.screenshot({ path: shots + 'here_hoboken_figure.png' });
}

if (run('route')) {
  await open('?place=hoboken&tab=map&route=1');
  await p.waitForFunction(() => floodTest.store.route, { timeout: 90000 });
  const r = await p.evaluate(() => { const r = floodTest.store.route; return { summary: r.summary, mi: +(r.meters / 1609.344).toFixed(2), min: +(r.seconds / 60).toFixed(1), blocked: r.blockedUsed, zone: r.zoneUsed, avoided: r.avoided, ms: r.ms, steps: r.steps.length, wps: r.handoffWaypoints.length, google: r.google, shelter: r.shelter?.name, zoneAt: r.shelter?.fld_zone }; });
  console.log('ROUTE', JSON.stringify(r));
  console.log('MAP', JSON.stringify(await mapIdle()));
  await p.screenshot({ path: shots + 'map_route_online.png' });
  // a typed destination from the offline index
  await p.click('#dest'); await p.type('#dest', 'hoboken terminal');
  await p.waitForSelector('#dest-list li[data-i]', { timeout: 30000 });
  console.log('SUGGEST', (await p.$$eval('#dest-list li', ls => ls.slice(0, 4).map(l => l.innerText.replace(/\n/g, ' ')))).join(' / '));
  await p.click('#dest-list li[data-i]');
  await p.waitForFunction(() => floodTest.store.route?.toName && !/shelter/.test(floodTest.store.route.toName), { timeout: 60000 });
  console.log('ROUTE2', await p.evaluate(() => floodTest.store.route.summary));
}

if (run('inund')) {
  // inundation routing, "now" pinned to the shipped gauge snapshot and no live refresh (same check as Android/iOS)
  for (const [place, to, label] of [['eastwick', '39.912201,-75.253056', 'Colwyn'], ['manayunk', '40.023065,-75.237495', 'Belmont Hills'], ['hoboken', '40.741136,-74.028682', 'St. Peter & Paul']]) {
    await open(`?place=${place}&live=0&now=snapshot&tab=map&route_to=${encodeURIComponent(to)}`);
    await p.waitForFunction(() => floodTest.store.route, { timeout: 90000 });
    const r = await p.evaluate(() => { const r = floodTest.store.route; return { mi: +(r.meters / 1609.344).toFixed(2), min: +(r.seconds / 60).toFixed(1), underwaterUsed: r.underwaterUsed, underwaterAvoided: r.underwaterAvoided, blocked: r.blockedUsed, inund: r.inundNote, summary: r.summary }; });
    console.log(`INUND ${place} -> ${label}: ${JSON.stringify(r)}`);
    console.log('CARD', (await p.$eval('#route-card', e => e.innerText)).replace(/\n+/g, ' | ').slice(0, 500));
    console.log('MAP', JSON.stringify(await mapIdle()));
    await p.screenshot({ path: shots + `inund_${place}.png` });
  }
}

if (run('ask')) {
  await open('?place=hoboken&tab=ask');
  const o = { expectedInputs: [{ type: 'text', languages: ['en'] }], expectedOutputs: [{ type: 'text', languages: ['en'] }] };
  console.log('DEVICE before', await p.evaluate(o => ('LanguageModel' in self) ? LanguageModel.availability(o) : 'no LanguageModel', o));
  if (nano) { // as the Dock bench: create once so Chrome registers the downloaded model, then reload
    const t = Date.now();
    console.log('DEVICE create', await p.evaluate(async o => { if (await LanguageModel.availability(o) !== 'available') (await LanguageModel.create(o)).destroy(); return LanguageModel.availability(o); }, o), (Date.now() - t) + ' ms');
    await open('?place=hoboken&tab=ask');
  }
  for (const q of ['Am I in a flood zone?', 'How deep could it get here?', "Where's the nearest shelter?", 'How do I get there safely?']) {
    const a = await p.evaluate(q => floodTest.runAsk(q), q);
    console.log(`ASK "${q}" -> [${a.source}] ${a.ms} ms tools=${a.tools.join(',')} note=${a.note}\n     ${a.text}`);
  }
  await p.screenshot({ path: shots + 'ask.png' });
}

if (run('offline')) {
  // save Hudson County (pack incl. its basemap) + the USA overview, then cut the network
  await open('?place=hoboken&tab=offline');
  await p.waitForSelector('[data-save="34017"], [data-rm="34017"]', { timeout: 30000 });
  const t0 = Date.now();
  await p.evaluate(() => floodTest.store.savePack('34017', { withNational: true }));
  console.log('SAVED', ((Date.now() - t0) / 1000).toFixed(1) + ' s', await p.evaluate(() => JSON.stringify(floodTest.store.saved)));
  await p.waitForFunction(() => navigator.serviceWorker?.controller, { timeout: 30000 }).catch(() => console.log('  (no SW controller yet)'));
  await p.screenshot({ path: shots + 'offline_tab.png' });
  await p.setOfflineMode(true);
  await open('?place=hoboken&tab=map&route=1');
  console.log('ONLINE?', await p.evaluate(() => navigator.onLine), 'banner:', await p.$eval('#offline', e => e.hidden ? 'hidden' : e.innerText));
  await p.waitForFunction(() => floodTest.store.route, { timeout: 90000 });
  console.log('ROUTE_OFFLINE', await p.evaluate(() => floodTest.store.route.summary));
  console.log('MAP_OFFLINE', JSON.stringify(await mapIdle()));
  await p.screenshot({ path: shots + 'map_route_offline.png' });
  await p.evaluate(() => floodTest.map.jump([-74.0369, 40.7436], 15.5));
  console.log('MAP_OFFLINE_Z15', JSON.stringify(await mapIdle()));
  await p.screenshot({ path: shots + 'map_offline_z15.png' });
  const a = await p.evaluate(() => floodTest.runAsk('How deep could it get here?'));
  console.log(`ASK_OFFLINE [${a.source}] ${a.ms} ms ${a.text}`);
  await p.evaluate(() => floodTest.setTab('here'));
  await sleep(500);
  console.log('DEPTH_OFFLINE', JSON.stringify(await report()));
  await p.screenshot({ path: shots + 'here_offline.png' });
  await p.setOfflineMode(false);
}
fs.writeFileSync(shots + 'console.log', logs.join('\n'));
await b.close();
