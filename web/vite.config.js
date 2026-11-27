import { defineConfig } from 'vite';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const ROOT = path.resolve(import.meta.dirname, '..');
const HOSTING = path.join(ROOT, 'hosting');
const BASEMAP = path.join(ROOT, 'ios', 'FloodMap', 'Resources', 'basemap');

/** Dev server: serve /packs from hosting/ and /basemap from the iOS basemap folder, with HTTP range support. */
function hostedFiles() {
  const roots = [['/packs/', path.join(HOSTING, 'packs')], ['/basemap/', BASEMAP]];
  return {
    name: 'floodmap-hosted-files',
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        const url = decodeURIComponent(req.url.split('?')[0]);
        const hit = roots.find(([pre]) => url.startsWith(pre));
        if (!hit) return next();
        const file = path.join(hit[1], url.slice(hit[0].length));
        if (!file.startsWith(hit[1]) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) { res.statusCode = 404; return res.end(); }
        serveFile(req, res, file);
      });
    },
  };
}

export function serveFile(req, res, file) {
  const size = fs.statSync(file).size;
  const type = file.endsWith('.json') ? 'application/json' : file.endsWith('.png') ? 'image/png' : 'application/octet-stream';
  res.setHeader('Content-Type', type); res.setHeader('Accept-Ranges', 'bytes');
  const m = /bytes=(\d+)-(\d*)/.exec(req.headers.range || '');
  if (m) {
    const start = +m[1], end = m[2] ? Math.min(+m[2], size - 1) : size - 1;
    res.statusCode = 206; res.setHeader('Content-Range', `bytes ${start}-${end}/${size}`); res.setHeader('Content-Length', end - start + 1);
    fs.createReadStream(file, { start, end }).pipe(res);
  } else { res.setHeader('Content-Length', size); fs.createReadStream(file).pipe(res); }
}

/** Build: write sw.js with the precache list (every emitted file) and a content version. */
function serviceWorker() {
  return {
    name: 'floodmap-sw',
    apply: 'build',
    writeBundle(opts) {
      const out = opts.dir;
      const files = [];
      const walk = d => { for (const f of fs.readdirSync(d)) { const p = path.join(d, f); fs.statSync(p).isDirectory() ? walk(p) : files.push(path.relative(out, p).split(path.sep).join('/')); } };
      walk(out);
      const shell = files.filter(f => f !== 'sw.js' && !f.endsWith('.map')).sort();
      const h = crypto.createHash('sha256');
      for (const f of shell) h.update(f).update(fs.readFileSync(path.join(out, f)));
      const version = h.digest('hex').slice(0, 12);
      const tmpl = fs.readFileSync(path.join(import.meta.dirname, 'sw.template.js'), 'utf8');
      fs.writeFileSync(path.join(out, 'sw.js'), tmpl.replace('__VERSION__', version).replace('__SHELL__', JSON.stringify(['', ...shell])));
      console.log(`sw.js: ${shell.length} shell files, version ${version}`);
    },
  };
}

export default defineConfig({
  base: '/app/',
  plugins: [hostedFiles(), serviceWorker()],
  worker: { format: 'es' },
  build: { target: 'es2022', chunkSizeWarningLimit: 2000, sourcemap: false },
  server: { host: '127.0.0.1', port: 8190 },
  preview: { host: '127.0.0.1', port: 8191 },
});
