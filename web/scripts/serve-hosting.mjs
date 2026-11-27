// Local stand-in for Firebase Hosting: serves hosting/ (app, packs, basemap) with HTTP range requests.
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { serveFile } from '../vite.config.js';
const ROOT = path.resolve(import.meta.dirname, '..', '..', 'hosting');
const port = +(process.argv[2] || 8192);
const TYPES = { '.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript', '.css': 'text/css', '.json': 'application/json', '.svg': 'image/svg+xml', '.png': 'image/png', '.webmanifest': 'application/manifest+json' };
http.createServer((req, res) => {
  let p = decodeURIComponent(req.url.split('?')[0]);
  if (p.endsWith('/')) p += 'index.html';
  const file = path.join(ROOT, p);
  if (!file.startsWith(ROOT) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) { res.statusCode = 404; return res.end('not found'); }
  const t = TYPES[path.extname(file)];
  if (t) { res.setHeader('Content-Type', t); const b = fs.readFileSync(file); res.setHeader('Content-Length', b.length); return res.end(b); }
  serveFile(req, res, file);
}).listen(port, '127.0.0.1', () => console.log(`hosting/ on http://127.0.0.1:${port}/app/`));
