# Flood Map iOS: Mac test steps (main ≥ 51e71c1)

Build: `cd ios && xcodegen generate && xcodebuild -project FloodMap.xcodeproj -scheme FloodMap -destination 'generic/platform=iOS' build`
(Team YOUR_TEAM_ID set locally; GoogleService-Info.plist in ios/FloodMap/ for cloud answers). Install on the iPhone.
Logs: `log stream --device --predicate 'subsystem == "com.viabox.floodmap"' | grep '\[Flood\]'` (or devicectl syslog).
Launch flags go through `devicectl device process launch --environment-variables '{...}'`.

Numbers below marked *measured* come from tools/*.py on 2026-11-27 against the same packs; live gauge values move,
so inundation levels and underwater counts can change with the tide/forecast. *expected* = reasoned, not yet seen.

## A. Online

| # | Flags | Look for | Expected |
|---|---|---|---|
| A1 | none (fresh launch) | `[Flood] pack manifest 51 files 35.0 MB`, `shelter zone check n=567 in_zone=26 source=bundled`, `live refresh done … ok=[alerts …; gauges …; tides …; US alerts …; shelters …]` | measured: 567 / 26 |
| A2 | `FLOOD_DEMO_PLACE=hoboken FLOOD_DEMO_TAB=here` | `report … ground=4.5 [USGS 1 m lidar (EPQS), pinned …] bfe=9.0 depth100=4.5` | Here: "4.5 ft · chest to shoulder-deep"; ground card "pinned · same value online and offline" |
| A3 | `FLOOD_DEMO_PLACE=hoboken FLOOD_DEMO_ROUTE=1 FLOOD_DEMO_MAP=osm` | `shelters ranked … skipped_closer_in_zone=1 first=St. Peter & Paul Church`; `route to St. Peter & Paul Church … (chosen) mi=0.88`; `inundation source=slr gauge=BATN6 … level=…`; `route fit zoom=`; `offline map check (route drawn): overlays drawn=n route_features>0 route_layer_visible=true route_points>0` | measured 0.88 mi, 0 underwater at the 2 ft level; card "St. Peter & Paul Church · 0.88 mi · 2 min · none forecast underwater"; legend chip collapsed (`legend shown collapsed`, no `legend opened`) |
| A4 | `FLOOD_DEMO_PLACE=eastwick FLOOD_DEMO_ROUTE_TO="Colwyn Elementary School" FLOOD_DEMO_MAP=osm` | `route to … underwater_used=7` | measured after the coverage fix (packs v5): 12.21 mi, 7 underwater (no dry way); the detour runs through riverine flood-zone streets above the tidal range, which keep the FEMA rule |
| A5 | `FLOOD_DEMO_PLACE=manayunk FLOOD_DEMO_ROUTE_TO="Belmont Hills Elementary" FLOOD_DEMO_MAP=osm` | `route to … inund=none`; card text "No inundation map for this area: FEMA flood-zone rule used." | measured 8.49 mi (FEMA rule; the Delaware tidal map no longer covers the Schuylkill) |
| A6 | Map tab, Directions, To: `1 Castle Point Terrace, Hoboken` | `search offline q=… tier=street` | resolves to Castle Point Terrace (no house number 1 in OSM) |
| A7 | `FLOOD_DEMO_ASKS="Am I in a flood zone?|How deep could it get here?|Where's the nearest shelter?|How do I get there safely?" FLOOD_DEMO_PLACE=hoboken` | `ask q=… source=cloud tools=[my_zone] …` etc. | answers are the `say` sentences: zone AE + BFE 9 ft; "100-year flood: about 4.5 ft … chest to shoulder-deep"; shelter with straight line + road miles + "call 211"; route with "forecast underwater" wording |
| A8 | `FLOOD_DEMO_TOGGLE="gauges=off,fema.ae=off"`, then relaunch with no flags | `layer gauges visible=false`; after relaunch gauges still hidden; "Show all" logs `visible=true` | display only: the route and shelter choice don't change |
| A9 | `FLOOD_DEMO_HIDE="alerts,gauges" FLOOD_DEMO_MAP=osm` | `layers hidden by FLOOD_DEMO_HIDE: alerts,gauges` | no alert outlines, no gauge dots |
| A10 | `FLOOD_DEMO_HATCH=8` vs `=12` (OSM map, Hoboken z15) | visual | pick the hatch spacing that keeps street names readable; default 12 |
| A11 | Live tab → "Update packs now" | `packs wanted (button): 34017=demo spot …`, `pack 34017 v5 installed 23 files … ms` | packs on Hosting are v5 (measured: Hudson 14.4 MB raw, ~2–3 s on the Mac's earlier test for v2) |

## B. Airplane Mode (after A11 so the v5 pack is on the phone)

Turn on Airplane Mode, force-quit, relaunch with the flags.

| # | Flags | Look for | Expected |
|---|---|---|---|
| B1 | `FLOOD_DEMO_PLACE=hoboken FLOOD_DEMO_ROUTE=1 FLOOD_DEMO_MAP=osm` | `network OFFLINE`, `offline: working from saved data; data ages …`, `basemap source=pmtiles(c34017)`, `inundation source=slr gauge=BATN6 water=… level=…` (from the saved gauge reading), `offline map check (route drawn): … route_features>0` | same route and card as A3; amber hatch (AE) under the cyan route; blue only where the forecast puts water |
| B2 | `FLOOD_DEMO_PLACE=hoboken FLOOD_DEMO_TAB=here` | `report … ground=4.5 [USGS 1 m lidar (EPQS), pinned …]` | 4.5 ft exactly as online (no "Updated online" line) |
| B3 | `FLOOD_DEMO_ASK="How deep could it get here?" FLOOD_DEMO_PLACE=hoboken` | `ask … source=on-device` (or data-only without Apple Intelligence) | same sentence as A7 |
| B4 | Map at z4 → z11 → z15 | footer "Base: OpenStreetMap (national overview)" below z6, "(offline pack c34017)" above; `basemap source=national` / `pmtiles(c34017)` | no blank map |
| B5 | Directions → `Castle Point Terrace` | `search offline … tier=full` or `street` | offline results labelled "Offline results from saved area" |

## Known limits to note, not bugs
- NOAA's 3 ft coastal layer is broken at the source; water between 2 and 4 ft above MHHW uses the 4 ft map (conservative).
- Schuylkill (Manayunk) and river reaches outside MNVN4/BDKN4/BKWN4/MILN4 have no inundation library: FEMA-zone rule, said in the route sentence.
- Apple Maps engine (default) does not have layer toggles or the forecast layer; use `FLOOD_DEMO_MAP=osm`.

## C. Devpost video script

`FLOOD_DEMO_SCRIPT=1` (optional `FLOOD_DEMO_SPEAK=1`, `FLOOD_DEMO_SCENES="here=8,map=8,safety=12,airplane=15,offline=12,ask=15"` in seconds).
Starts at the Hoboken demo place (unless `FLOOD_DEMO_PLACE` is set) on the OpenStreetMap engine. Each scene logs
`[Flood] scene <n> start <name> epoch=<unix seconds> online=<bool>` so the recording can be cut on the log.

| Scene | What is on screen | Owner action |
|---|---|---|
| 1 here | depth + person ("4.5 ft · chest to shoulder-deep") | — |
| 2 map | NOAA forecast water (blue) vs FEMA zones (amber hatch) | — |
| 3 safety | "Get me to safety": route to St. Peter & Paul (Hoboken HS skipped, in zone AE); big Google Maps button; `scene 3 route … mi=0.88 google_button=true` | — |
| 4 airplane | `scene airplane cue …: toggle Airplane Mode now` | turn on Airplane Mode during this pause |
| 5 offline | map with the same route (OFFLINE banner), then the depth screen | — |
| 6 ask | "How deep could it get here?" answered on device (`ask … source=on-device`), spoken with FLOOD_DEMO_SPEAK=1 | — |

Ends with `[Flood] scene end epoch=…`. Hoboken under the warning depends on the live NWS alert at recording time;
without an active warning the in-zone shelter still counts triple time, so the pick is normally the same.

### Safety pair for the take (tools/find_safety_pair.py, live gauges + alerts 2026-11-27 ~17:30 UTC)

| # | From → to | Shortest: mi / min / zone / floodway | Safe: mi / min / zone / floodway | Extra | Google waypoints (after check) |
|---|---|---|---|---|---|
| 1 (picked) | Beverly Blvd & Garrett Rd, Upper Darby, by Cobbs Creek (39.955389,-75.273712; a named junction so Google geocodes the origin) → East Lansdowne Elementary School, 401 Emerson Ave | 1.49 / – / 20 / 10 | 2.04 / – / 2 / 0 | +0.55 mi | first search point 260 m away gave 1.39 vs 2.20 mi, 1 waypoint, 0 detours left |
| 2 | Mountain Ave, Somerset (40.624984,-74.43362) → North Plainfield Vermeule | 1.69 / 4.0 / 25 / 4 | 2.10 / 4.9 / 6 / 0 | +0.41 mi | 2 (0 left) |
| 3 | North Bergen, Hudson (40.792121,-74.055868) → Secaucus Library | 0.68 / 1.5 / 26 / 0 | 1.11 / 2.4 / 4 / 0 | +0.43 mi | 3 (0 left) |

No candidate's shortest path crossed forecast-underwater streets at this (low) tide: the difference comes from the
FEMA flood-zone (x6) and floodway (x20) penalties, so the card says "flood-zone", not "flooded".
Run: `FLOOD_DEMO_SCRIPT=1 FLOOD_DEMO_SAFETY_PAIR=cobbs` → scene 3 shows the dashed red "Shortest · through
flood-zone streets" and the cyan "Safe route · avoids n flood-zone segments", card "+0.81 mi to stay out of flood
zones", log `google handoff plan waypoints=1 divergences_before=1 divergences_after=0 max_gap_m=0`.
