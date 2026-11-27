// Flood Map service worker (generated at build: vite.config.js fills SHELL and VERSION).
// App shell: cache-first (works in airplane mode). Basemap fonts/sprites/style and FEMA NFHL tiles: cached as
// they are viewed. County packs and basemap archives are stored by the page itself (Cache Storage), not here.
const VERSION = '__VERSION__';
const SHELL = __SHELL__;
const SHELL_CACHE = `fm-shell-${VERSION}`;
const ASSET_CACHE = 'fm-basemap-assets';
const FEMA_CACHE = 'fm-fema-tiles';
const SCOPE = new URL(self.registration.scope).pathname; // /app/

self.addEventListener('install', e => {
  e.waitUntil((async () => {
    const c = await caches.open(SHELL_CACHE);
    await c.addAll(SHELL.map(p => new Request(SCOPE + p, { cache: 'reload' })));
    await self.skipWaiting();
  })());
});

self.addEventListener('activate', e => {
  e.waitUntil((async () => {
    for (const k of await caches.keys()) if (k.startsWith('fm-shell-') && k !== SHELL_CACHE) await caches.delete(k);
    await self.clients.claim();
  })());
});

async function cacheFirst(req, cacheName, { store = true } = {}) {
  const c = await caches.open(cacheName);
  const hit = await c.match(req, { ignoreSearch: cacheName === SHELL_CACHE });
  if (hit) return hit;
  const r = await fetch(req);
  if (store && r.ok) c.put(req, r.clone());
  return r;
}

self.addEventListener('fetch', e => {
  const req = e.request;
  if (req.method !== 'GET' || req.headers.has('range')) return;
  const u = new URL(req.url);
  if (u.origin === location.origin) {
    if (req.mode === 'navigate' && u.pathname.startsWith(SCOPE)) {
      e.respondWith((async () => (await (await caches.open(SHELL_CACHE)).match(SCOPE + 'index.html')) ?? fetch(req))());
      return;
    }
    if (u.pathname.startsWith(SCOPE)) { e.respondWith(cacheFirst(req, SHELL_CACHE, { store: false }).catch(() => fetch(req))); return; }
    if (/^\/basemap\/(fonts|sprites)\//.test(u.pathname) || u.pathname === '/basemap/protomaps_dark_layers.json') {
      e.respondWith(cacheFirst(req, ASSET_CACHE).catch(() => new Response('', { status: 504 })));
      return;
    }
    return;
  }
  if (u.host === 'hazards.fema.gov' && u.pathname.endsWith('/MapServer/export')) {
    // FEMA answers max-age=0; keep tiles so anything viewed online also shows offline later (as iOS does).
    e.respondWith(cacheFirst(req, FEMA_CACHE).catch(() => new Response('', { status: 504 })));
  }
});
