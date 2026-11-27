// Router port sanity on the real Hudson County pack (hosting/packs, if staged locally).
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { RoadGraph, plan, defaultRules, buildSearch, searchIndex } from '../src/router-core.js';

const root = new URL('../../hosting/packs/34017/', import.meta.url).pathname;
const ver = fs.existsSync(root) ? fs.readdirSync(root).filter(d => /^v\d+$/.test(d)).sort((a, b) => +a.slice(1) - +b.slice(1)).pop() : null;
const dir = `${root}${ver}/`;
const have = fs.existsSync(dir + 'roads_c34017.bin');

test('Hoboken 500 Jefferson St -> St. Peter & Paul Church, warning rules', { skip: !have && 'pack not staged' }, () => {
  const buf = fs.readFileSync(dir + 'roads_c34017.bin');
  const search = JSON.parse(fs.readFileSync(dir + 'search_c34017.json', 'utf8'));
  const g = RoadGraph.load([{ rid: 'c34017', roads: buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength), names: search.names }]);
  assert.ok(g.nodeCount > 1000);
  const rules = { ...defaultRules(), warningCounty: true };
  const r = plan(g, { from: [-74.036876, 40.743571], fromName: 'Hoboken', to: [-74.028682, 40.741136], toName: 'St. Peter & Paul Church', mode: 'drive', rules });
  assert.ok(r && r.meters > 500 && r.meters < 3000, 'route length');
  assert.equal(r.steps[0].text.startsWith('Start on'), true);
  console.log(`  ${(r.meters / 1609.344).toFixed(2)} mi, ${(r.seconds / 60).toFixed(1)} min, blocked=${r.blockedUsed} zone=${r.zoneUsed} avoided=${r.avoided} waypoints=${r.handoffWaypoints.length}`);
  const idx = buildSearch([search]);
  assert.equal(searchIndex(idx, 'hoboken terninal')[0]?.name, 'Hoboken Terminal'); // one substituted letter tolerated (as iOS)
});
