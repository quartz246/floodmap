// Firebase wiring (same pattern as the Dock web app): App Check, anonymous Auth, Firestore with a persistent
// offline cache (saved places), Remote Config (depth bands, routing penalties, model name), AI Logic.
// Without VITE_FIREBASE_CONFIG the app runs device-only: packs, routing and the on-device assistant still work.
import { initializeApp } from 'firebase/app';
import { initializeAppCheck, ReCaptchaEnterpriseProvider, ReCaptchaV3Provider } from 'firebase/app-check';
import { getAuth, signInAnonymously } from 'firebase/auth';
import { initializeFirestore, persistentLocalCache, persistentMultipleTabManager, collection, doc, setDoc, deleteDoc, onSnapshot, serverTimestamp } from 'firebase/firestore';
import { getRemoteConfig, fetchAndActivate, getValue } from 'firebase/remote-config';
import { getAI, GoogleAIBackend } from 'firebase/ai';
import { store, settings, Depth } from './store.js';

const raw = import.meta.env.VITE_FIREBASE_CONFIG;
export const cloudEnabled = !!raw;
const config = raw ? JSON.parse(raw) : { apiKey: 'demo', projectId: 'demo-floodmap', appId: '1:0:web:0' };
export const app = initializeApp(config);
export let appCheck = null;
export const status = { appCheck: 'off', auth: 'off', rc: 'defaults', uid: null };

// App Check (Firebase AI Logic is enforced on this project): reCAPTCHA Enterprise or reCAPTCHA v3 site key from the
// build env (site keys are public), or, in dev only, a debug token registered in the console.
const entKey = import.meta.env.VITE_RECAPTCHA_SITE_KEY, v3Key = import.meta.env.VITE_RECAPTCHA_V3_SITE_KEY;
const debug = import.meta.env.DEV && import.meta.env.VITE_APPCHECK_DEBUG;
if (cloudEnabled) {
  if (debug) self.FIREBASE_APPCHECK_DEBUG_TOKEN = debug === 'true' ? true : debug; // never in a production build
  if (entKey || v3Key || debug) {
    appCheck = initializeAppCheck(app, { provider: entKey ? new ReCaptchaEnterpriseProvider(entKey) : v3Key ? new ReCaptchaV3Provider(v3Key) : new ReCaptchaEnterpriseProvider('debug-only'), isTokenAutoRefreshEnabled: true });
    status.appCheck = entKey ? 'reCAPTCHA Enterprise' : v3Key ? 'reCAPTCHA v3' : 'debug token (dev build)';
  } else status.appCheck = 'not configured: cloud Gemini is refused until a reCAPTCHA site key is set';
}

export const ai = getAI(app, { backend: new GoogleAIBackend() });
export const db = cloudEnabled ? initializeFirestore(app, { localCache: persistentLocalCache({ tabManager: persistentMultipleTabManager() }) }) : null;

const RC_DEFAULTS = {
  model_cloud: 'gemini-3.5-flash-lite',
  depth_bands: '[["ankle",0.4],["knee",1.6],["waist",3.3],["chest",4.2],["shoulder",4.7],["neck",5.0],["head",5.75]]',
  routing_penalties: '{"sfha":6,"floodway":20,"below_water":50,"warning_sfha_blocked":1,"gauge_radius_m":2000}',
  pack_refresh_days: 7,
};

function applySettings(get, from) {
  const m = get('model_cloud'); if (m) settings.model_cloud = m;
  try { const a = JSON.parse(get('depth_bands')); const marks = a.filter(x => x.length === 2 && typeof x[1] === 'number').map(([name, ft]) => ({ name, ft })); if (marks.length >= 3) Depth.marks = marks; } catch { /* keep */ }
  try { Object.assign(settings.routing, JSON.parse(get('routing_penalties'))); } catch { /* keep */ }
  console.log(`[Flood] settings from ${from}: model=${settings.model_cloud} bands=${Depth.marks.length} routing=${Object.entries(settings.routing).map(([k, v]) => `${k}=${v}`).sort().join(',')}`);
}

export async function startCloud() {
  if (!cloudEnabled) { console.log('[Flood] cloud off: no Firebase config (device-only build)'); return; }
  applySettings(k => String(RC_DEFAULTS[k]), 'defaults');
  const rc = getRemoteConfig(app);
  rc.settings.minimumFetchIntervalMillis = 600_000;
  rc.defaultConfig = RC_DEFAULTS;
  fetchAndActivate(rc).then(() => { status.rc = 'remote'; applySettings(k => getValue(rc, k).asString(), 'remote'); store.emit(); })
    .catch(e => console.warn('[Flood] remote config failed:', e.message));
  const t0 = performance.now();
  try {
    const { user } = await signInAnonymously(getAuth(app));
    status.auth = 'anonymous'; status.uid = user.uid;
    console.log(`[Flood] anon auth ok in ${Math.round(performance.now() - t0)} ms`);
    syncPlaces(user.uid);
  } catch (e) { status.auth = 'failed: ' + (e.code || e.message); console.warn('[Flood] anon auth failed:', e.code || e.message); }
  store.emit();
}

function syncPlaces(uid) {
  const col = collection(db, `users/${uid}/places`);
  onSnapshot(col, snap => {
    const remote = snap.docs.map(d => { const x = d.data(); return typeof x.name === 'string' && typeof x.lat === 'number' ? { id: d.id, name: x.name, lat: x.lat, lon: x.lon, fips: x.fips || null,
      created: x.created_at?.toDate?.().toISOString() ?? new Date().toISOString(), ground1m: x.ground_1m ?? null } : null; }).filter(Boolean);
    store.mergeRemotePlaces(remote);
  }, e => console.warn('[Flood] places listener:', e.code || e.message));
  store.addEventListener('place-saved', ({ detail: p }) => {
    setDoc(doc(db, `users/${uid}/places/${p.id}`), { name: p.name, lat: p.lat, lon: p.lon, fips: p.fips ?? '', ground_1m: p.ground1m ?? null, created_at: serverTimestamp() }, { merge: true })
      .catch(e => console.warn('[Flood] place write failed:', e.code || e.message));
  });
  store.addEventListener('place-removed', ({ detail: id }) => deleteDoc(doc(db, `users/${uid}/places/${id}`)).catch(() => {}));
}
