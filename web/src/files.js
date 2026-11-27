// Pack and basemap files: Cache Storage first for versioned (immutable) files, so anything viewed once also
// works in airplane mode. Shared by the page and the routing worker (both have `caches` and `fetch`).
export const PACK_CACHE = 'fm-packs-v1';
export const MAP_CACHE = 'fm-basemap-v1';

const memo = new Map();

/** Fetch a file; versioned pack paths are cache-first, everything else network-first with the cache as fallback. */
export async function getFile(url, { as = 'json', cache = PACK_CACHE, immutable = /\/v\d+\//.test(url), store = true } = {}) {
  const key = `${as}|${url}`;
  if (memo.has(key)) return memo.get(key);
  const p = (async () => {
    const c = await caches.open(cache);
    let resp = immutable ? await c.match(url) : null;
    if (!resp) {
      try {
        const net = await fetch(url, { cache: immutable ? 'default' : 'no-cache' });
        if (!net.ok) throw new Error(`http ${net.status}`);
        if (store) await c.put(url, net.clone());
        resp = net;
      } catch (e) {
        resp = await c.match(url);
        if (!resp) throw new Error(`${url}: ${e.message} and not saved on this device`);
      }
    }
    return as === 'json' ? resp.json() : as === 'buf' ? resp.arrayBuffer() : resp.blob();
  })();
  memo.set(key, p);
  p.catch(() => memo.delete(key));
  return p;
}

export async function isCached(url, cache = PACK_CACHE) {
  const c = await caches.open(cache);
  return !!(await c.match(url));
}
