"""Demo regions for the offline pack. bbox = (west, south, east, north), WGS84.

Chosen 2026-11-27 against the live NWS alerts: Coastal Flood Warnings were active for Hudson County
(Hoboken), Atlantic Coastal Cape May (Ocean City), Philadelphia and Mercer/Camden (tidal Delaware River).
Atlantic City was dropped: FEMA NFHL has no digital flood zones for the city (6% bbox coverage).
Manville (Raritan River) is kept as the classic NJ river-flood town (Ida 2021, Floyd 1999).
"""

REGIONS = {
    "philadelphia": {"name": "Philadelphia, PA", "bbox": (-75.2803, 39.8670, -74.9558, 40.1379), "state": "PA"},
    "hoboken": {"name": "Hoboken, NJ", "bbox": (-74.0500, 40.7250, -74.0150, 40.7650), "state": "NJ"},
    "oceancity": {"name": "Ocean City, NJ", "bbox": (-74.6600, 39.2000, -74.5500, 39.3000), "state": "NJ"},
    "manville": {"name": "Manville, NJ", "bbox": (-74.6300, 40.5250, -74.5650, 40.5600), "state": "NJ"},
    # New York County (whole county pack, bundled by tools/bundle_county_region.py); listed last so the
    # overlapping Hoboken box wins for Hoboken points.
    "manhattan": {"name": "Manhattan, NY", "bbox": (-74.0472, 40.6795, -73.9071, 40.8822), "state": "NY"},
}

# Simulated-location presets: representative flood-zone addresses picked by tools/pick_demo_places.py
# (median depth of sampled addresses), each with its USGS EPQS 1 m lidar ground pinned at pick time.
import json as _json, os as _os
PRESETS = _json.load(open(_os.path.join(_os.path.dirname(__file__), "demo_places.json")))

UA = {"User-Agent": "floodmap-demo/1.0"}
