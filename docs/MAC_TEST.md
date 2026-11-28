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

`FLOOD_DEMO_SCRIPT=1` (`FLOOD_DEMO_SCENES="here=8,map=8,safety=12,airplane=15,offline=12,ask=15"` in seconds).
Starts at the Hoboken demo place (unless `FLOOD_DEMO_PLACE` is set) on the OpenStreetMap engine. Each scene logs
`[Flood] scene <n> start <name> epoch=<unix seconds> online=<bool>` so the recording can be cut on the log.

| Scene | What is on screen | Owner action |
|---|---|---|
| 1 here | depth + person ("4.5 ft · chest to shoulder-deep") | — |
| 2 map | NOAA forecast water (blue) vs FEMA zones (amber hatch) | — |
| 3 safety | "Get me to safety": route to St. Peter & Paul (Hoboken HS skipped, in zone AE); big Google Maps button; `scene 3 route … mi=0.88 google_button=true` | — |
| 4 airplane | `scene airplane cue …: toggle Airplane Mode now` | turn on Airplane Mode during this pause |
| 5 offline | map with the same route (OFFLINE banner), then the depth screen | — |
| 6 ask | "How deep could it get here?" answered on device (`ask … source=on-device`) | — |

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

## D. Presentation shots (each one is real in-app footage; Map engine forced to OSM/MapLibre)

Every shot logs `[Flood] scene n start <name> epoch=…`, every camera move logs `[Flood] keyframe <label> target=… got z=… pitch=… heading=…`.
Scene lengths: `FLOOD_DEMO_SCENES="zonehold=3.5,follow=14,overview=6,saved=6,route=6,here=6,ask=15"`.

| Shot | Launch flags | What it shows |
|---|---|---|
| Zone close-ups | `FLOOD_DEMO_ZONES=1` (optional `FLOOD_DEMO_ZONE_STOPS=hoboken-ae,cobbs-floodway`) | 5 stops at z15.5, pitch 50, 3.5 s each, caption from the zone polygon under the centre: `hoboken-ae` (AE, BFE 9), `hudson-forecast` (NOAA water: today's forecast if it draws, else the 1 ft map labelled "What-if, NOT today's forecast"), `oceancity-ve` (VE, BFE 11), `eastwick-x02` (X 0.2%, dots), `cobbs-floodway` (AE FLOODWAY, cross-hatch). Log: `[Flood] zone stop i/5 <id> zone=… bfe=… caption=…` |
| Saved for offline + Airplane | `FLOOD_DEMO_OFFLINE_STORY=1` | Online: the "Saved for offline" sheet (read from disk), a real re-download of the spot's county pack (`… pack v5 installed: N files, X MB in Y ms`), small yellow strip "Turn on Airplane Mode", then offline with no pause: the same sheet, zone close-ups, the route computed again on the phone, Hoboken depth, on-device Ask. |
| Flyover Philadelphia | `FLOOD_DEMO_FLYOVER=philly` | 13 s: Center City → Schuylkill (30th St, Grays Ferry, Bartram's) → Eastwick → Cobbs Creek, pitch 58-60, z15+, 3D buildings. |
| Flyover Hoboken | `FLOOD_DEMO_FLYOVER=hoboken` | 13 s: Hoboken → Jersey City (Newport, Exchange Place) → Liberty State Park → the Hudson looking north. |
| Long route | `FLOOD_DEMO_ROUTE_SHOT=1 FLOOD_DEMO_SAFETY_PAIR=hoboken-long` | Camera rides the safe route (pitch 50), then both lines tilted, then Google Maps (online). `schuylkill` is the alternative pair. |
| Layer tour | `FLOOD_DEMO_LAYERS=1` (`nyc` still works) | One layer at a time, each flown to where it has data on the phone. The legend pane opens only that layer's group. Stops: forecast water (Hoboken waterfront, today's level or the 1 ft what-if, labelled) → AE Hoboken → VE Ocean City → floodway Cobbs Creek → 0.2% Eastwick → NWS alerts (active polygon nearest Hoboken) → gauges (densest cluster) → shelters (densest cluster) → hoboken-long safe route → all layers over Hoboken. 2.5 s each (`layerhold=`). A layer with nothing today gets a 1.2 s caption and is skipped. Log: `[Flood] layer step <id> shown=0|1 caption=…` |
| Full script | `FLOOD_DEMO_SCRIPT=1 FLOOD_DEMO_SAFETY_PAIR=hoboken-long` | As C, the safety scene now rides the long route; the offline half runs back to back: zones → saved → route → depth → Ask, with "Airplane Mode · no network" under the OFFLINE banner. |

Map search: `FLOOD_DEMO_SEARCH="<text>"` types into the Map search bar letter by letter, picks the top result, logs `[Flood] search q= tier= picked= ms=` (pass the address at launch only; never commit it).

Legend: `FLOOD_DEMO_LEGEND=open|forecast|fema|live` opens the top-left legend pane after 2 s (`open` = all groups collapsed, otherwise that one group expanded), logs `[Flood] demo legend=`.

Tabs: Map (launch default) · Depth · Ask · Live; `FLOOD_DEMO_TAB=map|depth|ask|live` (`here` = depth). The Map footer line reads "Hoboken NJ · Zone AE · Nov 27 · data 2:19 PM" (offline "saved 2:19 PM"). Tap outside the legend closes it.

### Long pairs (tools/find_safety_pair.py --min-mi 5 --max-mi 15, live gauges + alerts 2026-11-27 ~23:00 UTC)

| Pair | Shortest | Safe | Google |
|---|---|---|---|
| **hoboken-long** 14th St & Willow Ave, Hoboken → Cliffside Park High School (zone X by NFHL point query, ground 246.7 ft) | 5.69 mi, 10.5 min, 84 zone, 0 floodway, 0 underwater | 6.61 mi, 12.5 min, 1 zone, 0 floodway | 2 waypoints, 0 detours left |
| Bayside Dr & Elco Ct, Bayonne → Belleview Elementary #7 | 14.47 mi, 23.1 min, 57 zone, 1 floodway, 10 underwater | 15.32 mi, 25.5 min, 3 zone, 0 floodway, 1 underwater | 3 waypoints, 1 left, 543 m gap |
| **schuylkill** Lincoln Dr & Kelly Dr, East Falls → Cheltenham Elementary (zone X) | 8.63 mi, 11.8 min, 31 zone, 3 floodway | 8.28 mi, 13.2 min, 0 zone, 0 floodway | 2 waypoints, 0 left |
| Bayard Rd & Canal Walk Blvd (Manville area) → Franklin Twp Senior Center | 6.54 mi, 7 zone, 2 floodway | 6.84 mi, 0 zone, 0 floodway | 2 waypoints, 0 left |

## Firebase AI features (Nov 27 restart: Firebase AI is the showcase)

- **Tool trace:** each Ask answer shows "Gemini called · ran on this iPhone" with the tool chips. While it thinks, it shows "calling water_height_at_me(all)…" live.
- **Plan:** "Make my plan" (or `FLOOD_DEMO_ASKS="...|@plan"`) returns structured output, `@Generable FloodPlan`.
  - Online it comes from Gemini through Firebase AI Logic; offline the same type comes from the on-device model.
  - A fixed safety rule can only raise the decision, never lower it. The card says so when it does.
  - Log: `[Flood] plan source= model= ms= decision= raised_from=`
- **Photo check:** "Check a photo", or `@photo` for the bundled public-domain FEMA photo 37218 (Brownsville TX, 2008, via Wikimedia Commons).
  - Gemini (multimodal, JSON schema) gives the depth range and the reference it used.
  - The walk/drive verdict comes from fixed NWS thresholds applied to that depth.
  - Log: `[Flood] photo check model= ms= depth_in= walk= drive= ref=`
- **Remote Config:** the cloud badge shows the model name (e.g. "Gemini 3.5 Flash-Lite · Firebase AI Logic").
  - A realtime listener applies a `model_cloud` change from the console in seconds.
  - Log: `[Flood] rc model_cloud= source=remote|default` and `remote config realtime update keys=`
- **Tabs in a script:** `@map` shows the Map tab for 5 s (route refitted), `@ask` comes back.
- **On-device on camera without Airplane Mode:** `FLOOD_DEMO_MODE=device` (the Ask menu's "On device" choice) makes the on-device model answer and plan even online. The strip says so.
- **Example:** `FLOOD_DEMO_PLACE=hoboken FLOOD_DEMO_ASKS="How deep could it get here?|Where's the nearest shelter?|@plan|@photo"`

**No spoken answers (owner, Nov 27): no talking agents.** Voice.swift and the read-aloud button are removed, and FLOOD_DEMO_SPEAK is ignored. Push-to-talk input (on-device speech recognition) stays.

## Nov 28 additions
- **Depth → Change → Enter an address:** the same search as the Map tab (offline index, then Apple's completer). `FLOOD_DEMO_DEPTH_SEARCH="<address>"` types it and takes the top result. Log: `[Flood] place search q= tier= picked=`
- **Live advice:** "What should I do now?" (first suggestion chip, or the `@advise` token) gives structured advice from the live feeds for the spot: alerts with expiry, gauges, forecast water, zone.
  - Online it comes from Gemini; offline from the on-device model on the saved feed, with the feed's age on the card.
  - The safety floor is the same as the plan's.
  - It re-advises when the feeds refresh, at most once a minute.
  - Log: `[Flood] advice source= alerts= gauge= decision= feed_age_s= online= ms=`
- **`FLOOD_DEMO_ASK_GAP=5`:** seconds to hold each answer before the next question.
- **`FLOOD_DEMO_OFFLINE_TAKE=1`:** Map online → yellow strip until Airplane Mode is on → Map 5 s → Depth 6 s → Ask "How deep could it get here?" → plan → advice, all on device.

## Neighbor mesh (Nov 28)
The Neighbors tab: phones running Flood Map find each other with MultipeerConnectivity (Bluetooth + peer-to-peer Wi-Fi, no internet).

How it works:
- A request ("my son needs an asthma inhaler") becomes a typed need. Gemini parses it online; the on-device model parses it offline.
- Every phone relays it onward (hop count, de-duplicated by id).
- A helper's phone matches it against the owner's "I can help with" list and asks the owner before answering.
- After an accept, the requester's phone picks a meeting point outside the flood zone and both get a flood-avoiding route.
- Any online phone saves the need to Firestore (`users/{uid}/mesh/{id}`).

Second device for testing with one iPhone:
`swift tools/mesh_peer.swift --offers "inhaler,drinking water" --lat 40.7505 --lon -74.0275`

It's a Mac on the same radio protocol, and it asks y/n at the Mac.

Flags:
- `FLOOD_DEMO_MESH=1`
- `FLOOD_DEMO_MESH_OFFERS="…"`
- `FLOOD_DEMO_MESH_ASK="…"`
- `FLOOD_DEMO_MESH_SOS=1`
- `FLOOD_DEMO_MESH_AUTO=1` (answers without a tap)

Logs:
- `[Flood] mesh peers=`
- `mesh need id= cat= parsed_by=`
- `mesh need received … hops=`
- `mesh offer from=`
- `mesh meetup at= route_mi=`
- `mesh uplink firestore ok`
