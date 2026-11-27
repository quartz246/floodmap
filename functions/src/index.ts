// Flood Map cloud side (Firebase, Blaze). Runs as the functions' runtime service account: no keys anywhere.
//  liveFetch  every 5 min: NWS alerts, NWPS gauges, CO-OPS tides, FEMA open shelters -> regions/{fips}/live/summary;
//             FCM push to topic county_<fips> for each new flood warning.
//  packIndex  when tools/upload_packs.py uploads packs/<fips>/v<n>/manifest.json to Storage -> Firestore packs/{fips}.
import { setGlobalOptions, logger } from "firebase-functions/v2";
import { onSchedule } from "firebase-functions/v2/scheduler";
import { onObjectFinalized } from "firebase-functions/v2/storage";
import { initializeApp } from "firebase-admin/app";
import { getFirestore } from "firebase-admin/firestore";
import { getMessaging } from "firebase-admin/messaging";
import { getStorage } from "firebase-admin/storage";
import { summarize, stateAlerts, newWarnings, LiveSummary, RegionCfg } from "./live";
import regions from "./regions.json";

// Cost guard: one instance at a time, smallest memory.
setGlobalOptions({ region: "us-central1", maxInstances: 1, memory: "256MiB", timeoutSeconds: 120 });
initializeApp();

export const liveFetch = onSchedule({ schedule: "every 5 minutes", maxInstances: 1, memory: "256MiB", timeoutSeconds: 120 }, async () => {
  const t0 = Date.now();
  const db = getFirestore();
  const cfg = regions as RegionCfg[];
  const states = [...new Set(cfg.map((r) => r.state))];
  const byState: Record<string, any[] | null> = {};
  await Promise.all(states.map(async (s) => { try { byState[s] = await stateAlerts(s); } catch { byState[s] = null; } }));
  for (const r of cfg) {
    const ref = db.doc(`regions/${r.fips}/live/summary`);
    const prev = (await ref.get()).data() as LiveSummary | undefined;
    const sum = await summarize(r, byState[r.state] ?? null);
    await ref.set(sum);
    const fresh = newWarnings(prev?.alerts, sum.alerts);
    for (const a of fresh) {
      try {
        const id = await getMessaging().send({
          topic: `county_${r.fips}`,
          notification: { title: `Flood warning for ${r.name}`, body: a.headline.slice(0, 180) },
          data: { type: "warning", fips: r.fips, alert_id: a.id, event: a.event },
          apns: { headers: { "apns-priority": "10" }, payload: { aps: { "content-available": 1, sound: "default" } } },
        });
        logger.info("push sent", { fips: r.fips, event: a.event, id });
      } catch (e) {
        logger.error("push failed", { fips: r.fips, err: String(e) });
      }
    }
    logger.info("region live", { fips: r.fips, alerts: sum.alerts.length, gauges: Object.keys(sum.gauges).length, tides: Object.keys(sum.tides).length,
      open_shelters: sum.shelters_open.length, new_warnings: fresh.length, errors: sum.errors });
  }
  logger.info("liveFetch done", { regions: cfg.length, ms: Date.now() - t0 });
});

export const packIndex = onObjectFinalized({ maxInstances: 1, memory: "256MiB" }, async (ev) => {
  const name = ev.data.name ?? "";
  const m = name.match(/^packs\/(\d{5})\/v(\d+)\/manifest\.json$/);
  if (!m) return;
  const [, fips, v] = m;
  const [buf] = await getStorage().bucket(ev.data.bucket).file(name).download();
  const man = JSON.parse(buf.toString("utf8"));
  const ref = getFirestore().doc(`packs/${fips}`);
  const cur = (await ref.get()).data();
  if (cur && Number(cur.version) > Number(v)) { logger.info("older pack ignored", { fips, v, current: cur.version }); return; }
  await ref.set({
    fips, version: Number(v), name: man.name, bbox: man.bbox, built_at: man.built_at, total_bytes: man.total_bytes,
    prefix: `packs/${fips}/v${v}/`, files: man.files, attribution: man.attribution ?? "", indexed_at: new Date().toISOString(),
  });
  logger.info("pack indexed", { fips, version: v, files: Object.keys(man.files ?? {}).length });
});
