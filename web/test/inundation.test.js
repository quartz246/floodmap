// Same check as android InundationRouteTest / tools/compare_inundation_routes.py: bundled iOS pack snapshot, "now"
// pinned to the gauges snapshot time, 2 nearest shelters per demo place, warning rule + inundation libraries.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { RoadGraph, plan, defaultRules, addInundation } from '../src/router-core.js';
import { states } from '../src/inundation.js';
import { Say } from '../src/say.js';
import { When } from '../src/util.js';
import { shelterTitle } from '../src/flood.js';

const PACK = new URL('../../ios/FloodMap/Resources/pack/', import.meta.url).pathname;
const J = f => JSON.parse(fs.readFileSync(PACK + f, 'utf8'));
const B = f => { const b = fs.readFileSync(PACK + f); return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength); };
const RID = { manville: '34035', hoboken: '34017', oceancity: '34009', philadelphia: '42101' };
const WARNED = new Set(['34017', '34009', '42101']); // NWS coastal flood warnings at the 2026-11-27 snapshot

test('inundation routes on the snapshot', { skip: !fs.existsSync(PACK + 'inund_c42101.json') && 'no bundled pack' }, () => {
  const gf = J('gauges.json'), now = When.parse(gf.fetched);
  const shelters = J('shelters.json').shelters;
  const graphs = {}, rows = [];
  for (const pr of J('manifest.json').presets) {
    const fips = RID[pr.region], rid = `c${fips}`;
    const g = graphs[fips] ??= RoadGraph.load([{ rid, roads: B(`roads_${rid}.bin`), names: J(`search_${rid}.json`).names }]);
    const lib = J(`inund_${rid}.json`);
    const st = states(lib, gf.gauges, now);
    const libs = [{ rid, sources: st.map(x => ({ id: x.source.id, gauge: x.source.gauge, index: x.index, water: x.water, levelText: x.levelText, nLevels: x.source.levels.length,
      edges: new Uint8Array(B(x.source.edges_file)), low: x.source.lowlying_file ? new Uint8Array(B(x.source.lowlying_file)) : null })) }];
    const note = st[0] ? `${st[0].label}, ${st[0].gaugeText}` : '';
    const k = Math.cos(pr.lat * Math.PI / 180);
    const near = [...shelters].sort((a, b) => ((a.lat - pr.lat) ** 2 + ((a.lon - pr.lon) * k) ** 2) - ((b.lat - pr.lat) ** 2 + ((b.lon - pr.lon) * k) ** 2)).slice(0, 2);
    for (const sh of near) {
      const rules = { ...defaultRules(), warningCounty: WARNED.has(fips) };
      addInundation(rules, g, libs);
      const r = plan(g, { from: [pr.lon, pr.lat], fromName: pr.name, to: [sh.lon, sh.lat], toName: shelterTitle(sh), mode: 'drive', rules });
      const summary = Say.route({ to: r.toName, meters: r.meters, seconds: r.seconds, mode: 'drive', blocked: r.blockedUsed, zone: r.zoneUsed, avoided: r.avoided, why: '', underwaterAvoided: r.underwaterAvoided, underwaterUsed: r.underwaterUsed, inund: note });
      rows.push({ place: pr.id, shelter: r.toName, mi: r.meters / 1609.344, min: r.seconds / 60, blocked: r.blockedUsed, uw: r.underwaterUsed, summary });
    }
  }
  for (const r of rows) console.log(`  ${r.place.padEnd(10)} ${r.shelter.slice(0, 28).padEnd(28)} ${r.mi.toFixed(2)} mi ${r.min.toFixed(1)} min blocked=${r.blocked} underwater_used=${r.uw}\n    SAY ${r.summary}`);
  const hob = rows.find(r => r.place === 'hoboken' && r.shelter.startsWith('St. Peter'));
  assert.ok(Math.abs(hob.mi - 0.88) <= 0.01); assert.equal(hob.uw, 0);
  assert.ok(Math.abs(rows.find(r => r.place === 'eastwick' && r.shelter.startsWith('Colwyn')).mi - 2.21) <= 0.02);
  assert.ok(Math.abs(rows.find(r => r.place === 'manayunk' && r.shelter.startsWith('Belmont')).mi - 1.46) <= 0.02);
});
