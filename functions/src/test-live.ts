// Local test with the real NOAA/FEMA endpoints and no Firebase: node lib/test-live.js
import { summarize, stateAlerts, newWarnings, RegionCfg } from "./live";
import regions from "./regions.json";
(async () => {
  const t0 = Date.now();
  const cfg = regions as RegionCfg[];
  const byState: Record<string, any[]> = {};
  for (const s of new Set(cfg.map((r) => r.state))) byState[s] = await stateAlerts(s);
  for (const r of cfg) {
    const t = Date.now();
    const sum = await summarize(r, byState[r.state]);
    const bytes = Buffer.byteLength(JSON.stringify(sum));
    console.log(`${r.fips} ${r.name}: alerts=${sum.alerts.length} [${sum.alerts.map((a) => a.event).join("; ")}] gauges=${Object.keys(sum.gauges).length} tides=${Object.keys(sum.tides).length} open_shelters=${sum.shelters_open.length} errors=${JSON.stringify(sum.errors)} doc=${(bytes / 1024).toFixed(1)} KB ${Date.now() - t} ms`);
    const fresh = newWarnings([], sum.alerts);
    const again = newWarnings(sum.alerts, sum.alerts);
    console.log(`   new-warning test: first run ${fresh.length}, second run ${again.length} (dedupe)`);
  }
  console.log(`total ${Date.now() - t0} ms`);
})();
