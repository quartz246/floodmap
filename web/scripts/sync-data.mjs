// Copy the global snapshot the iOS app bundles (same data) into public/data for the web app shell.
import fs from 'node:fs';
import path from 'node:path';
const ROOT = path.resolve(import.meta.dirname, '..', '..');
const SRC = path.join(ROOT, 'ios', 'FloodMap', 'Resources', 'pack');
const OUT = path.resolve(import.meta.dirname, '..', 'public', 'data');
fs.mkdirSync(OUT, { recursive: true });
let n = 0, bytes = 0;
for (const f of ['places', 'guidance', 'gauges', 'tides', 'alerts', 'shelters', 'national', 'us_states', 'elev_check']) {
  const src = path.join(SRC, `${f}.json`);
  const raw = JSON.parse(fs.readFileSync(src, 'utf8'));   // validates the JSON
  const s = JSON.stringify(raw);
  fs.writeFileSync(path.join(OUT, `${f}.json`), s);
  n++; bytes += s.length;
}
console.log(`sync-data: ${n} snapshot files, ${(bytes / 1048576).toFixed(2)} MB -> public/data`);
