# Flood Map pack format (shared by iOS, web, Android)

Packs are static files. Builders: `tools/*.py`. Hosting: Firebase Hosting (free Spark plan),
`https://floodmap-ig67b1.web.app/`. Byte-range requests are supported (HTTP 206), so PMTiles can be read remotely.
All coordinates are WGS84 `[lon, lat]`; all elevations are **feet NAVD88**; times are ISO 8601 UTC.
Change this file in the same commit as any format change, and bump the pack `version`.

## 1. Hosted county packs

`GET /packs/manifest.json` (Cache-Control 300 s):

```json
{ "updated": "2026-11-27T08:27:41+00:00",
  "packs": { "34017": { "fips": "34017", "rid": "c34017", "name": "Hudson County, NJ",
                        "bbox": [w, s, e, n], "version": 1, "built_at": "...", "attribution": "...",
                        "base": "packs/34017/v1/", "total_bytes": 6580000,
                        "files": { "zones_c34017.json": { "bytes": 123, "sha256": "hex" }, ... } } } }
```

Files live at `/{base}{file}` (Cache-Control 7 days, immutable: a new build gets a new `v<n>`).
Clients must check every file's sha256 before installing. Region id of a county pack = `c<fips>`.

| File | What |
|---|---|
| `zones_<rid>.json` | FEMA NFHL flood zones (§3) |
| `bfe_<rid>.json` | FEMA BFE lines (§4) |
| `elev_<rid>.bin` + `elev_<rid>.json` | USGS 3DEP ground grid (§5) |
| `outline_<rid>.json` | Census water / roads / county lines (§6) |
| `gauges_<rid>.json` | NOAA NWPS gauges (§7) |
| `shelters_<rid>.json` | FEMA ESF#6 shelters with flood check (§8) |
| `county_<rid>.json` | `{fips, name, geometry}` county polygon (GeoJSON geometry, simplified) |
| `roads_<rid>.bin` | OSM road graph (§9) |
| `search_<rid>.json` | Offline search index (§10); address lists over 100k entries are omitted on Hosting |
| `basemap_<rid>.pmtiles` | OSM vector basemap, Protomaps schema, z0-14 (§11) *(being added to the hosted packs)* |

Demo regions bundled in the iOS app use region ids `philadelphia`, `hoboken`, `oceancity`, `manville`
(small bboxes) with the same file formats, plus `manifest.json`, `places.json`, `alerts.json`, `tides.json`,
`national.json`, `us_states.json`, `guidance.json`, `elev_check.json`.

## 2. Demo places (`manifest.json` → `presets`)

`{id, name, region, lon, lat, address, ground_1m, ground_at, fema_zone, bfe, sample_n, sample_depth_ft, zone, county}`.
`ground_1m` is USGS EPQS 1 m lidar ground pinned at pick time: **use it unchanged online and offline**.
`zone`/`county` are NWS UGC codes (alerts matching); `fema_zone` is the FEMA zone.
Picked by `tools/pick_demo_places.py` (median-depth flood-zone address of a neighbourhood sample).

## 3. Zones `zones_<rid>.json`

`{region, name, bbox, fetched, source, zones: [ {z, s, k, b, d, v, r} ]}`
- `z` FLD_ZONE (`AE`, `VE`, `A`, `AO`, `X`, `OPEN WATER`, …), `s` ZONE_SUBTY, `v` vertical datum (NAVD88)
- `k` risk class: `high_coastal` (V*), `floodway`, `high` (A*), `moderate` (X 0.2%), `minimal` (X), `undetermined` (D), `water`
- `b` static BFE ft or null; `d` AO depth ft or null
- `r` rings `[[ [lon,lat], ... ], hole, ...]`, simplified ~2 m, 5 decimals
Point lookup: when several polygons contain a point, the highest risk wins (water < minimal < undetermined < moderate < high < floodway < high_coastal).

## 4. BFE lines `bfe_<rid>.json`

`{lines: [ {e, u, v, c: [[lon,lat],...]} ]}`. Riverine AE zones carry no static BFE: interpolate between the two
nearest lines with different `e` (second line within 800 m and within 3 ft of the first), else the nearest line within 1,500 m.

## 5. Ground grid `elev_<rid>.bin` / `.json`

Header `{w, h, bbox, res_m, scale: 0.1, unit: "ft", datum: "NAVD88", nodata: -32768, fetched, source}`.
`bbox` is the extent the server actually rendered (square degree pixels). Binary: int16 little-endian,
row 0 = north, value × 0.1 = ft. Sample bilinearly at pixel centres. Measured error vs 1 m lidar: `elev_check.json`.

## 6. Outline `outline_<rid>.json`

`{water: [rings], roads: [{k: "p"|"s"|"l", c: [[lon,lat],...]}], county: [[[lon,lat],...]]}` (Census TIGERweb).

## 7. Gauges `gauges_<rid>.json` (and bundled `gauges.json`)

`{fetched, source, regions: {rid: [lid]}, gauges: {lid: {lid, name, lat, lon, unit, categories: {action, minor, moderate, major},
navd88_offset, datum_method, tidal, impacts: [{stage, text}], crests: [{time, stage}], observed: {issued, data: [[t, v]]},
forecast: {issued, data: [[t, v]]}, obs_category, fcst_category}}}`.
Stage → water surface ft NAVD88 = stage + `navd88_offset` (null = cannot be tied to ground).

## 8. Shelters `shelters_<rid>.json` (and bundled `shelters.json`)

`{fetched, source, open_now, flood_checked, shelters: [ {id, name, address, city, state, zip, lat, lon, open, status,
capacity, ada, wheelchair, pets, generator, fp100, fp500, surge, org, region,
fld_zone, zone_sub, zone_risk, ground_1m, bfe, depth100} ]}`
- `open` = FEMA open-shelter layer at fetch time; otherwise a designated site, *not reported open*.
- Flood check (`tools/annotate_shelters.py`): `fld_zone`/`zone_sub`/`zone_risk` from §3 point-in-polygon (null = no zone data, not checked),
  `ground_1m` EPQS 1 m, `bfe` (§4 rule), `depth100 = bfe - ground_1m`.
- No point-of-contact names, phones or emails are stored.

## 9. Road graph `roads_<rid>.bin` (© OpenStreetMap contributors, ODbL)

Little-endian. Header `"FMRG"`, u16 version=1, u16 0, u32 nNodes, u32 nEdges, u32 nGeom.
Nodes: nNodes × (i32 lat·1e6, i32 lon·1e6). Edges: nEdges × 32 bytes:
`u32 a, u32 b, f32 meters, u8 flags, u8 cls, u8 zone, u8 0, i16 minGround (0.1 ft, -32768 unknown), u16 0, u32 nameIdx, u32 geomStart, u16 geomCount, u16 0`.
Geometry: nGeom × (i32 lat·1e6, i32 lon·1e6), interior shape points of each edge (a→b order).
- flags: 1 drive, 2 walk, 4 one-way a→b only (drive), 8 one-way b→a only (drive), 16 bridge (no flood penalties)
- cls: 0 motorway, 1 trunk, 2 primary, 3 secondary, 4 tertiary, 5 residential/unclassified, 6 service, 7 living street, 8 footway/path/steps/cycleway, 9 track, 10 link
- zone bits: 1 SFHA (A*/V*), 2 floodway, 4 coastal V, 8 0.2% (500-yr)
- nameIdx indexes `names` in §10. Only each mode's largest connected component keeps its mode bit.
- Packs overlap at county edges; join graphs on identical node coordinates.
Routing cost used by the apps: time × penalty; SFHA ×6, floodway ×20; blocked (×1000) for SFHA under an active flood
warning, within 2 km of a gauge at/forecast ≥ minor, or ground below the gauge water level; bridges exempt (Remote Config `routing_penalties`).

## 10. Search index `search_<rid>.json`

`{fips, attribution, names: [street names by nameIdx], streets: [[name, lat, lon]], pois: [[name, kind, lat, lon]],
addresses: [[housenumber, street, lat, lon]], addresses_omitted?: n}`.

## 11. Basemap PMTiles

PMTiles v3, MVT tiles gzip-compressed, **directories uncompressed (internal_compression = none)** because of a MapLibre
Native issue with gzip directories. Protomaps basemap schema (build 20261126). County: pack bbox z0-14.
National: `basemap_us.pmtiles` z0-7 (CONUS, Alaska, Hawaii). Style: Protomaps "dark" layers (`tools/basemap_style`),
glyphs Noto Sans Regular/Medium/Italic (OFL), sprite Protomaps dark (MIT). Attribution: "© OpenStreetMap contributors, Protomaps".

## 12. National layer `national.json`

`{fetched, source, alerts: [{event, sig: "W"|"Y"|"A", wfo, ends, issued, rings}], gauges: [{lid, status, name, state, obstime,
observed, units, flood, moderate, major, lat, lon}]}` from NOAA eventdriven map services (live in the apps).

## 13. Inundation libraries (pack v3+) — "forecast flooding"

`inund_<rid>.json`: `{rid, fips, built_at, edges, sources: [...]}`; each source:

| field | meaning |
|---|---|
| `id`, `kind` | `slr` + `coastal`, or the gauge lid (lowercase) + `riverine` |
| `name`, `url`, `fetched` | provenance (NOAA OCM `dc_slr` coastal inundation; NWS `NWS_FIM/FIM_<lid>` libraries) |
| `gauge`, `station` | NWPS gauge whose reading selects the level (coastal: tidal gauge, MLLW stage) |
| `level_unit` | `ft above MHHW` (coastal), `ft stage`, or `ft elevation (stage + gauge zero)` |
| `mhhw_stage` | coastal: the gauge's stage at MHHW (from the NWPS datum table); level = stage − mhhw_stage |
| `gauge_zero` | riverine elevation libraries: level = stage + gauge_zero |
| `mhhw_navd88`, `coverage` | coastal: CO-OPS MHHW in NAVD88; edges whose lowest ground is above the top level + 1 ft are outside the library (254). Riverine: edges more than ~300 m from the largest mapped extent are outside (254). (packs v5+) |
| `levels` | mapped levels, ascending (coastal 1..10 ft; `missing_levels`: 3 ft, broken at the source) |
| `edges_file` | one uint8 per road edge of `roads_<rid>.bin` (same pack version): index into `levels` of the lowest level at which the edge is under water (≥25% of 10 m samples); 255 = not flooded at any mapped level; 254 = outside the library raster |
| `lowlying_file` | coastal only: same, for low-lying areas not connected to the water (penalty, not a block) |
| `images`, `image_bbox` | per level a PNG (blue = under water) to draw over `image_bbox` [w,s,e,n] (EPSG:3857 pixels); key = level (coastal, e.g. "2") or level index (riverine) |
| `flooded_edges_by_level` | counts, for checking |

Between two mapped levels (coastal, e.g. 2.51 ft with the 3 ft map missing): a street is underwater if it floods at
the lower map, or at the upper map with its lowest ground (roads graph `minGround`) below the water elevation
(mhhw_navd88 + water). Hazard type (packs-independent, apps): uncovered FEMA-zone streets are blocked only under a
river alert (Flood/Flash Flood Warning or Advisory) or a river gauge at/forecast ≥ minor nearby; under a coastal-only
alert they keep the flood-zone penalty (unless the county has no coastal library).
Level selection (apps): water = max(latest stage, forecast crest) in the library unit; index = first level ≥ water
(round up); below the first level − 0.5 ft → nothing under water. Routing: edges with level ≤ index are blocked
("forecast underwater"); other FEMA-zone edges covered by a library get the flood-zone penalty instead of the
warning block; edges outside every library (254) keep the FEMA-zone rule, and a route with no covered edge says
"No inundation map for this area: FEMA flood-zone rule used."
Coverage built 2026-11-27: Hudson (Battery BATN6), Cape May (Ocean City ONCN4), Philadelphia (PHBP1 tidal Delaware)
coastal; Somerset riverine MNVN4, BDKN4, BKWN4, MILN4. No library: Schuylkill (Manayunk) and the Millstone/Raritan
outside those reaches.
