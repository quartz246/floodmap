# Flood Map for iPhone

Offline-first flood zone map for New Jersey and Philadelphia. Works in Airplane Mode: FEMA zones, ground
elevation, gauges/alerts snapshot, shelters and the on-device assistant all run from the bundled pack.

Needs a Mac with **Xcode 27** and an iPhone on **iOS 27** (Apple Intelligence on for the on-device assistant).

1. `git pull`, open `ios/FloodMap.xcodeproj` (packages resolve on first open).
2. Target **FloodMap** → Signing & Capabilities → Team `YOUR_TEAM_ID`. Bundle id `com.viabox.floodmap.ig67b1`.
3. Cloud (Gemini via Firebase AI Logic) turns on when `ios/FloodMap/GoogleService-Info.plist` exists
   (gitignored; get it with `firebase apps:sdkconfig IOS 1:60686610782:ios:3e681930ee1d1cc020dfcf --project floodmap-ig67b1 --out ios/FloodMap/GoogleService-Info.plist`).
   A build phase copies it into the app if present; no project edit needed.
4. Run on the phone. Logs: every step prints a `[Flood] …` line (subsystem `com.viabox.floodmap`).

Data pack: `tools/build_all.sh` (Python, network) rebuilds `ios/FloodMap/Resources/pack/`.

## Cloud data plane (stage E, needs the Blaze plan)

Everything below runs as Firebase's own runtime service account. No service-account key is created or stored.

| Piece | Where | What |
|---|---|---|
| `liveFetch` | `functions/src/index.ts`, every 5 min, maxInstances 1, 256 MiB | NWS alerts (by county SAME code), NWPS gauges, CO-OPS tides, FEMA open shelters → `regions/{fips}/live/summary`; FCM push to topic `county_<fips>` for each new flood warning |
| `packIndex` | Storage trigger on `packs/<fips>/v<n>/manifest.json` | mirrors the pack manifest into Firestore `packs/{fips}` |
| Rules | `firestore.rules`, `storage.rules` | `regions/*`, `packs/*`: read if signed in, no client writes; `users/{uid}/**`: owner only |
| Packs | `tools/build_county_pack.py` → `data/packs/<fips>/v<n>/` → `tools/upload_packs.py` | per county: zones, BFE, 3DEP grid, outline, gauges, shelters, road graph |

Local test (real NOAA/FEMA feeds, no Firebase): `cd functions && npm install && npm test`.

Deploy (only after the project is on Blaze; check with `firebase deploy --only functions --dry-run`):
1. Console → Firestore → Create database (production mode, nam5).
2. Console → Storage → Get started (default bucket).
3. `firebase deploy --only firestore:rules,storage,functions --project floodmap-ig67b1`
4. Upload packs with your own login, no key: `gcloud auth application-default login`, then
   `.venv/bin/pip install google-cloud-storage && .venv/bin/python tools/upload_packs.py`
5. Push: Apple Developer → Keys → new key with APNs → upload the .p8 in Firebase console → Project settings →
   Cloud Messaging → Apple app configuration. The app target needs the Push Notifications capability (the
   entitlement is generated from project.yml).
