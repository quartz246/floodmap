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

## Cloud (free Spark plan)

- **Live data:** the app fetches NWS / NWPS / CO-OPS / FEMA directly and keeps each feed on the phone with its
  "as of" time. No server.
- **County packs:** Firebase Hosting, https://floodmap-ig67b1.web.app/packs/manifest.json (version, files, sizes,
  sha256). Build with `tools/build_county_pack.py` + `tools/build_roads.py`, stage with `tools/stage_hosting.py`
  (drops address indexes over 100k entries), deploy with `firebase deploy --only hosting`. The 4 demo counties
  also ship inside the app. Measured transfer for all 4 packs: 19.5 MB compressed (Spark allows 360 MB/day).
- **Firestore:** saved places only (`users/{uid}/places`, owner read/write) plus the client's offline cache.
  Rules: `firebase deploy --only firestore:rules` once the database exists.
- **Remote Config:** model name, depth bands, pack list, routing penalties.
- **functions/** (liveFetch every 5 min -> `regions/{fips}/live/summary`, packIndex): future work, **needs Blaze,
  not deployed**; the app does not depend on it. Local test: `cd functions && npm install && npm test`.
