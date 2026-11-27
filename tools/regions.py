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
}

# Simulated-location presets (lon, lat). Points picked on public streets inside each region.
PRESETS = [
    {"id": "manville", "name": "Manville NJ (south, AE zone)", "region": "manville", "lon": -74.5900, "lat": 40.5380},
    {"id": "hoboken", "name": "Hoboken NJ (west side)", "region": "hoboken", "lon": -74.0330, "lat": 40.7420},
    {"id": "oceancity", "name": "Ocean City NJ (bay side)", "region": "oceancity", "lon": -74.5795, "lat": 39.2770},
    {"id": "eastwick", "name": "Philadelphia Eastwick", "region": "philadelphia", "lon": -75.2350, "lat": 39.9000},
    {"id": "manayunk", "name": "Philadelphia Manayunk (riverside)", "region": "philadelphia", "lon": -75.2240, "lat": 40.0254},
]

UA = {"User-Agent": "floodmap-demo/1.0"}
