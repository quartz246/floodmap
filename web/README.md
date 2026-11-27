# Flood Map for the web

Same features and the same data as the iPhone app (`ios/`), as an installable PWA:
https://floodmap-ig67b1.web.app/app/ — Firebase Hosting, next to the county packs (`/packs/…`).

- **Here**: FEMA zone card, ground (USGS 1 m lidar pinned for demo places, else the pack's 3DEP grid with its
  measured error or the online EPQS 1 m value), water-vs-person figure (5'9" adult, car, doorway), 100-yr / forecast /
  now / record scenarios. Math ported line by line from `Flood.swift`; sentences from `Say.swift` (`src/say.js`).
- **Map**: MapLibre GL JS + Protomaps PMTiles (national z0-7 at `/basemap/basemap_us.pmtiles`, county z0-14 inside
  each pack). Overlays: pack flood zones (offline) or FEMA NFHL raster at z>=11 (online, "Zones: auto" like iOS),
  NWS alert polygons, NWPS gauges, shelters (orange ring = in a FEMA flood zone), the safe route with risky parts in
  red/orange, the spot pin. Tap the map to drop a pin. Attribution: © OpenStreetMap contributors · Protomaps · FEMA NFHL.
- **Routing**: `Router.swift` A* ported to a Web Worker (`src/router-core.js`): same FMRG road graphs, same cost
  (length / class speed × SFHA 6, floodway 20, blocked 1000), same flood rules, steps, shelter ranking and Google
  Maps decision-point waypoints.
- **Ask**: Firebase AI Logic hybrid (`src/assistant.js`). Gemini Nano in Chrome (`InferenceMode.PREFER_ON_DEVICE`)
  picks the tool (Chrome's on-device model has no function calling, so it classifies into one of my_zone,
  water_height_at_me, nearest_shelter, gauge_status, what_to_do, route) and the app answers with that tool's
  code-built sentence word for word. Cloud: `gemini-3.5-flash-lite` with function calling, joining the same sentences.
  No model: keyword routing. Badges: ON DEVICE / CLOUD / ON DEVICE · DATA ONLY, with ms and the tools used.
- **Live**: NWS alerts, NWPS gauges, CO-OPS tides, FEMA open shelters, NOAA national layers, USGS EPQS, fetched
  straight from the browser (all send CORS headers; checked 2026-11-27) and kept in IndexedDB with their time.
  Browsers do not allow setting User-Agent; CO-OPS calls carry `application=floodmap-demo`.
- **Offline**: a service worker caches the app shell and the global snapshot; "Save offline" stores a county pack
  (every file, incl. its basemap archive) in Cache Storage; packs viewed online are cached too. OFFLINE banner with
  data ages. Tested with Chrome's offline mode: basemap + zones + route + depth + Ask still work.
- **Search**: destination autocomplete from the pack's offline index (streets, POIs, addresses; prefix + one typo,
  as iOS). "Search online" geocodes the one submitted query with the **US Census Bureau geocoder** (free, no key,
  meant for address lookups). It sends no CORS header, so it is called as JSONP. No Nominatim, no autocomplete
  against any online service.
- **Firebase**: anonymous Auth, Firestore saved places (`users/{uid}/places`, persistent offline cache),
  Remote Config (`model_cloud`, `depth_bands`, `routing_penalties`), App Check.

## Build, test, deploy

```
cd web && npm install
npm run build          # copies the iOS pack snapshot to public/data, builds dist/ with sw.js
npm run stage          # dist -> hosting/app, national basemap + style + glyphs + sprites -> hosting/basemap
npm run serve          # local stand-in for Hosting on http://127.0.0.1:8192/app/ (range requests)
npm test               # Say/fmt and router unit tests
node test/e2e.mjs http://127.0.0.1:8192/app/ [--nano] [--only=depth,route,ask,offline]
cd .. && firebase deploy --only hosting --project floodmap-ig67b1
```
`hosting/` is the deploy folder for everything on the site: deploy only with `hosting/packs`, `hosting/app` and
`hosting/basemap` all present, or the missing paths disappear from the site (stage-hosting refuses without packs).

Env (gitignored): `web/.env.local` `VITE_FIREBASE_CONFIG` (`firebase apps:sdkconfig WEB 1:60686610782:web:2c5c17031cf6c13920dfcf`),
optional `VITE_RECAPTCHA_SITE_KEY` (Enterprise) or `VITE_RECAPTCHA_V3_SITE_KEY`; `web/.env.development.local`
`VITE_APPCHECK_DEBUG=<uuid>` (dev server only, never in a production build).

Demo URL params (mirror the iOS `FLOOD_DEMO_*` flags): `?place=hoboken|eastwick|manville|oceancity|manayunk`,
`tab=here|map|ask|live|offline`, `route=1` (nearest shelter) or `route_to=<text>`, `route_from=`, `route_mode=walk`,
`ask=<q>` or `asks=q1|q2`, `zoom=15`, `scenario=forecast`, `refresh=1`.

## Console steps (owner)

Firebase AI Logic is enforced by App Check on this project, so the deployed web app's cloud answers are refused
(401) until one of these is done; on-device and data-only answers work without it.
1. **Production (pick one):**
   - reCAPTCHA v3 (no billing): https://www.google.com/recaptcha/admin → create a v3 key for domains
     `floodmap-ig67b1.web.app`, `floodmap-ig67b1.firebaseapp.com`, `localhost`. Firebase console → App Check → Apps →
     *Flood Map Web* → reCAPTCHA → paste the **secret** key → Save. Put the **site** key in `web/.env.local` as
     `VITE_RECAPTCHA_V3_SITE_KEY=…`, then build, stage, deploy.
   - or reCAPTCHA Enterprise: Google Cloud console → Security → reCAPTCHA → create a website key for the same
     domains; Firebase console → App Check → *Flood Map Web* → reCAPTCHA Enterprise → paste the site key → Save;
     `VITE_RECAPTCHA_SITE_KEY=…` in `web/.env.local`, build, stage, deploy.
2. **Dev only:** Firebase console → App Check → Apps → *Flood Map Web* → ⋮ → Manage debug tokens → Add the value of
   `VITE_APPCHECK_DEBUG` from `web/.env.development.local`. Then `npm run dev` (http://127.0.0.1:8190/app/) can call Gemini.
3. **Authentication:** anonymous sign-in must stay enabled (it is used by iOS). Add `floodmap-ig67b1.web.app` to
   Authentication → Settings → Authorized domains if it is not there (default for the project's own Hosting site).
4. **Remote Config:** the web reads the same keys as iOS (`model_cloud`, `depth_bands`, `routing_penalties`).

Spark plan limit to watch: Hosting transfer 360 MB/day. A county pack is 14-34 MB, the USA overview map 24 MB.
