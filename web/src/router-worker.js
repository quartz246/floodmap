// Routing worker: holds the merged road graph and search index off the main thread.
import { RoadGraph, plan, buildSearch, searchIndex, addInundation } from './router-core.js';
import { getFile } from './files.js';

let graph = null, graphKey = '', index = [], loading = null;

async function ensure(packs) {
  const key = packs.map(p => p.rid).sort().join(',');
  if (key === graphKey && graph) return graph;
  if (loading?.key === key) return loading.p;
  const p = (async () => {
    const t0 = performance.now();
    const loaded = [];
    const searches = [];
    for (const pk of packs) {
      try {
        const [roads, search] = await Promise.all([getFile(pk.roadsUrl, { as: 'buf' }), getFile(pk.searchUrl).catch(() => null)]);
        loaded.push({ rid: pk.rid, roads, names: search?.names ?? [] });
        if (search) searches.push(search);
      } catch (e) { console.warn(`[Flood] roads ${pk.rid} unavailable: ${e.message}`); }
    }
    graph = RoadGraph.load(loaded);
    index = buildSearch(searches);
    graphKey = key;
    console.log(`[Flood] search index ${index.length} entries from [${key}] (graph+index ${Math.round(performance.now() - t0)} ms)`);
    return graph;
  })();
  loading = { key, p };
  try { return await p; } finally { loading = null; }
}

self.onmessage = async ({ data: m }) => {
  const reply = (ok, v) => self.postMessage({ id: m.id, ok, v });
  try {
    if (m.cmd === 'load') { const g = await ensure(m.packs); return reply(true, g ? { nodes: g.nodeCount, edges: g.edgeCount, counties: g.counties, ms: g.loadMs } : null); }
    if (m.cmd === 'route') {
      const g = await ensure(m.packs);
      if (!g) return reply(true, { error: 'No road map for this area yet.' });
      const libs = [];
      for (const lib of m.inund ?? []) {
        const sources = [];
        for (const s of lib.sources) {
          try {
            const edges = new Uint8Array(await getFile(s.edgesUrl, { as: 'buf' }));
            const low = s.lowUrl ? new Uint8Array(await getFile(s.lowUrl, { as: 'buf' }).catch(() => new ArrayBuffer(0))) : null;
            sources.push({ ...s, edges, low });
          } catch (e) { console.warn(`[Flood] inundation ${lib.rid}/${s.id} unavailable: ${e.message}`); }
        }
        libs.push({ rid: lib.rid, sources });
      }
      addInundation(m.req.rules, g, libs);
      return reply(true, plan(g, m.req));
    }
    if (m.cmd === 'search') { await ensure(m.packs); return reply(true, searchIndex(index, m.q, m.limit ?? 25)); }
    reply(false, 'unknown command ' + m.cmd);
  } catch (e) { reply(false, e.message || String(e)); }
};
