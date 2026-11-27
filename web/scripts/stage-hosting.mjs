// Stage the web build for Firebase Hosting next to the packs: hosting/app/ (this build) and hosting/basemap/
// (national PMTiles, Protomaps style layers, glyphs, sprites). Leaves hosting/packs/ untouched.
import fs from 'node:fs';
import path from 'node:path';
const ROOT = path.resolve(import.meta.dirname, '..', '..');
const HOSTING = path.join(ROOT, 'hosting');
const DIST = path.resolve(import.meta.dirname, '..', 'dist');
const BASEMAP = path.join(ROOT, 'ios', 'FloodMap', 'Resources', 'basemap');
if (!fs.existsSync(path.join(HOSTING, 'packs', 'manifest.json'))) throw new Error('hosting/packs/manifest.json missing: run tools/stage_hosting.py first, or a deploy would delete /packs');
fs.rmSync(path.join(HOSTING, 'app'), { recursive: true, force: true });
fs.cpSync(DIST, path.join(HOSTING, 'app'), { recursive: true });
const bm = path.join(HOSTING, 'basemap');
fs.mkdirSync(bm, { recursive: true });
for (const f of ['basemap_us.pmtiles', 'protomaps_dark_layers.json']) fs.copyFileSync(path.join(BASEMAP, f), path.join(bm, f));
for (const d of ['fonts', 'sprites']) fs.cpSync(path.join(BASEMAP, d), path.join(bm, d), { recursive: true });
const count = d => fs.readdirSync(d, { recursive: true }).length;
console.log(`staged hosting/app (${count(path.join(HOSTING, 'app'))} entries) and hosting/basemap (${count(bm)} entries); hosting/packs kept (${count(path.join(HOSTING, 'packs'))} entries)`);
