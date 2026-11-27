# Flood Map map style (shared by iOS, web, Android)

Rule: **blue means water forecast now (NOAA). FEMA long-term risk never uses blue.** Zones are told apart by
pattern as well as colour, so the map works for colour-blind users (no red-vs-green distinctions).

## Water forecast now (NOAA inundation libraries, docs/PACK_FORMAT.md §13)

| Layer | Colour | Draw |
|---|---|---|
| Forecast water (current/forecast level) | `#1E90FF` | solid, no outline. Pack PNGs are `rgba(30,144,255,200)` (packs v4+); draw at opacity 0.8 (≈ 0.55-0.65 effective) |

## Flood risk zones (FEMA NFHL, long-term)

Patterns are 16×16 px tiles (drawn at 2×), generated in code (iOS `Palette.pattern`), so they work offline.

| Class (`k` in zones_*.json) | Zones | Colour | Fill | Outline |
|---|---|---|---|---|
| `high` | A, AE, AO, AH, AR | amber `#FFB300` | diagonal hatch (lines 2.5 px every 8 px, ↗), layer opacity 0.35 | 1 px amber, from z11 |
| `high_coastal` | VE, V | magenta `#E040FB` | same diagonal hatch, opacity 0.35 | 1 px magenta |
| `floodway` | AE floodway | red-orange `#FF5722` | dense cross-hatch (both diagonals every 8 px, 2 px), opacity 0.45 | 1 px red-orange |
| `moderate` | X shaded (0.2% / 500-yr) | tan `#D2B48C` | sparse dots (two 3 px dots per tile), opacity 0.5 | 1 px tan, dashed 3-2 |
| `minimal`, `water`, `undetermined` | X, open water, D | — | not drawn | — |

Pattern pixels use the class colour at alpha 0.75 (lines) / 0.8 (dots).
FEMA's own NFHL raster (online, only where no county pack covers the spot): opacity 0.7, **hue rotated 180°**
(its AE cyan becomes orange), minimum brightness 0.1.

## Other layers

| Layer | Colour |
|---|---|
| NWS warning / advisory / watch | `#FF3B30` / `#FF9E1A` / `#FFE633`; fill 0.18 only up to z9, outline 1.5 px at all zooms |
| Gauges (circle r 7, white 1.5 px edge) | action `#FFD900`, minor `#FF8C00`, moderate `#FF3333`, major `#C740FF`, none `#33CC4D`, no stages `#999999` |
| Shelters | open: green `#1ABF59` r 8, always; designated (not open): grey `#8C8C8C` r 6, from z13; in a FEMA high-risk zone: orange `#FF9500` 3 px ring |
| Route | cyan `#33F2FF` 6 px over a black 9 px casing (0.6); risky / underwater parts orange `#FF7319` 7 px |
| Spot (person) | white r 9, black 3 px edge |
| Basemap | Protomaps "dark" flavor, OSM data |

## Legend

Two sections, in this order:
1. **WATER FORECAST NOW (NOAA)**: blue swatch + source line ("NOAA coastal inundation map, The Battery forecast 7.1 ft").
2. **FLOOD RISK ZONES (FEMA, long-term)**: pattern swatches with text that names the pattern ("hatched", "cross-hatched", "dots").
Then NWS alerts and gauges. The legend starts collapsed as a "Legend" chip.

## Layer ids (toggles; display only, never routing or shelter ranking)

| id | Layer | Default |
|---|---|---|
| `forecast` | NOAA forecast water | on |
| `alerts` | NWS alerts (group) | on |
| `alerts.warning` / `alerts.advisory` / `alerts.watch` | by significance | on |
| `gauges` | river/tide gauges | on |
| `fema.ae` / `fema.ve` / `fema.floodway` / `fema.x02` | FEMA classes above | on |
| `shelters` | shelters | on |
| `route` | route line | on |

Choices persist on the device. iOS logs `[Flood] layer <id> visible=true|false`; launch flag `FLOOD_DEMO_HIDE="alerts,gauges"`.
