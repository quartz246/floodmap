import SwiftUI
import MapLibre

/// OSM vector basemap for MapLibre: Protomaps "dark" layers over local PMTiles (national z0-7 + county z0-14),
/// local glyphs and sprites, so online and offline look the same. © OpenStreetMap contributors (ODbL), Protomaps.
enum Basemap {
    static let attribution = "© OpenStreetMap contributors · Protomaps · USGS The National Map · FEMA NFHL"

    static var dir: URL? { Bundle.main.resourceURL?.appendingPathComponent("basemap", isDirectory: true) }

    /// PMTiles archives available on the phone: national first, then counties (downloaded packs, then bundled).
    static func archives() -> [(id: String, url: URL)] {
        var out: [(String, URL)] = []
        if let d = dir {
            let us = d.appendingPathComponent("basemap_us.pmtiles")
            if FileManager.default.fileExists(atPath: us.path) { out.append(("us", us)) }
        }
        for c in Counties.list {
            let name = "basemap_c\(c.fips).pmtiles"
            if let u = Pack.extraDirs.map({ $0.appendingPathComponent(name) }).first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                out.append(("c\(c.fips)", u))
            } else if let d = dir, FileManager.default.fileExists(atPath: d.appendingPathComponent(name).path) {
                out.append(("c\(c.fips)", d.appendingPathComponent(name)))
            }
        }
        return out
    }

    /// Builds the style JSON: the Protomaps layer set once per archive (national labels stop at z8.5; county
    /// layers start at z6 and draw over the national ones). Written to a temp file for MLNMapView.
    @MainActor static func styleURL() -> URL? {
        let t0 = Date()
        guard let d = dir, let data = try? Data(contentsOf: d.appendingPathComponent(Appearance.isDark ? "protomaps_dark_layers.json" : "protomaps_light_layers.json")),
              let base = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let layers = base["layers"] as? [[String: Any]] else {
            flog.error("[Flood] basemap style template missing")
            return nil
        }
        let arch = archives()
        var sources: [String: Any] = [:]
        var outLayers: [[String: Any]] = []
        // Streets for the rest of the country while online: the USGS National Map (public domain), drawn above the
        // national overview and below the saved county maps. Offline it simply does not load; saved counties still draw.
        sources["usgs"] = ["type": "raster", "tiles": ["https://basemap.nationalmap.gov/arcgis/rest/services/USGSTopo/MapServer/tile/{z}/{y}/{x}"],
                           "tileSize": 256, "maxzoom": 16, "attribution": "USGS The National Map"]
        var paint: [String: Any] = ["raster-saturation": -0.5, "raster-fade-duration": 0]
        if Appearance.isDark { paint["raster-brightness-max"] = 0.45; paint["raster-contrast"] = 0.1 }
        let online: [String: Any] = ["id": "usgs_streets", "type": "raster", "source": "usgs", "minzoom": 8.5, "paint": paint]
        for (i, a) in arch.enumerated() {
            sources["osm_\(a.id)"] = ["type": "vector", "url": "pmtiles://" + a.url.absoluteString, "attribution": base["attribution"] as? String ?? ""]
            for l in layers {
                if l["type"] as? String == "background" { if i == 0 { outLayers.append(l) }; continue }
                var c = l
                c["id"] = "\(a.id)_\(l["id"] as? String ?? "")"
                c["source"] = "osm_\(a.id)"
                if a.id == "us" {
                    if l["type"] as? String == "symbol" { c["maxzoom"] = 8.5 }
                } else {
                    c["minzoom"] = max(6.0, (l["minzoom"] as? NSNumber)?.doubleValue ?? 0)
                }
                outLayers.append(c)
            }
            if a.id == "us" || (i == 0 && !arch.contains { $0.id == "us" }) { outLayers.append(online) }
        }
        if arch.isEmpty { outLayers.append(online) }
        let style: [String: Any] = [
            "version": 8, "name": "HighGround OSM " + (Appearance.isDark ? "dark" : "light"),
            "glyphs": d.appendingPathComponent("fonts", isDirectory: true).absoluteString + "{fontstack}/{range}.pbf",
            "sprite": d.appendingPathComponent(Appearance.isDark ? "sprites/dark" : "sprites/light").absoluteString,
            "sources": sources, "layers": outLayers,
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("floodmap-style.json")
        do {
            try JSONSerialization.data(withJSONObject: style).write(to: url, options: .atomic)
        } catch {
            flog.error("[Flood] basemap style write failed: \(String(reflecting: error), privacy: .public)")
            return nil
        }
        flog.notice("[Flood] basemap style \(Appearance.isDark ? "dark" : "light", privacy: .public) built: archives=[\(arch.map(\.id).joined(separator: ","), privacy: .public)] layers=\(outLayers.count) in \(When.ms(since: t0)) ms")
        return url
    }

    /// Which archive draws the map centre at this zoom.
    static func sourceLabel(center: CLLocationCoordinate2D, zoom: Double) -> String {
        let p = Pt(x: center.longitude, y: center.latitude)
        if zoom >= 6, let c = Counties.list.first(where: { $0.contains(p) }), archives().contains(where: { $0.id == "c\(c.fips)" }) { return "pmtiles(c\(c.fips))" }
        return "national"
    }
}

/// Step 2a of the MapLibre move: the OSM basemap alone, so loading of PMTiles, glyphs and sprites can be
/// checked on the phone before the flood overlays move over from MapKit.
struct BasemapPreview: UIViewRepresentable {
    var center: CLLocationCoordinate2D?
    var zoom: Double?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MLNMapView {
        let m = MLNMapView(frame: .zero, styleURL: Basemap.styleURL())
        m.delegate = context.coordinator
        m.logoView.isHidden = true
        m.attributionButton.isHidden = true
        let z = zoom ?? (center == nil ? 3 : 14)
        m.setCenter(center ?? CLLocationCoordinate2D(latitude: 39.0, longitude: -96.5), zoomLevel: z, animated: false)
        context.coordinator.started = Date()
        flog.notice("[Flood] basemap preview open zoom=\(z, format: .fixed(precision: 1))")
        return m
    }

    func updateUIView(_ m: MLNMapView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, @preconcurrency MLNMapViewDelegate {
        var started = Date()
        var changed = Date()

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            flog.notice("[Flood] basemap style loaded sources=\(style.sources.count) layers=\(style.layers.count) in \(When.ms(since: self.started)) ms")
        }

        func mapViewDidFailLoadingMap(_ mapView: MLNMapView, withError error: any Error) {
            flog.error("[Flood] basemap failed: \((error as NSError).localizedDescription, privacy: .public)")
        }

        func mapView(_ mapView: MLNMapView, regionDidChangeAnimated animated: Bool) { changed = Date() }

        func mapViewDidFinishRenderingMap(_ mapView: MLNMapView, fullyRendered: Bool) {
            let src = Basemap.sourceLabel(center: mapView.centerCoordinate, zoom: mapView.zoomLevel)
            let ids = Set(mapView.style?.layers.compactMap { l -> String? in
                let id = l.identifier
                return (id.contains("roads") || id.contains("water") || id.contains("buildings")) ? id : nil
            } ?? [])
            let drawn = mapView.visibleFeatures(in: mapView.bounds, styleLayerIdentifiers: ids).count
            flog.notice("[Flood] basemap source=\(src, privacy: .public) zoom=\(mapView.zoomLevel, format: .fixed(precision: 1)) features=\(drawn) fully=\(fullyRendered) ms=\(When.ms(since: self.changed))")
        }
    }
}
