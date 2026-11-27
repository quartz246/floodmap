import SwiftUI
import MapKit
import UIKit

enum Palette {
    static func risk(_ r: Risk) -> UIColor {
        switch r {
        case .high_coastal: UIColor(red: 0.60, green: 0.30, blue: 1.00, alpha: 1)
        case .floodway: UIColor(red: 0.05, green: 0.30, blue: 1.00, alpha: 1)
        case .high: UIColor(red: 0.20, green: 0.55, blue: 1.00, alpha: 1)
        case .moderate: UIColor(red: 1.00, green: 0.70, blue: 0.10, alpha: 1)
        case .minimal: UIColor(white: 0.6, alpha: 1)
        case .undetermined: UIColor(white: 0.5, alpha: 1)
        case .water: UIColor(red: 0.1, green: 0.3, blue: 0.5, alpha: 1)
        }
    }
    static func category(_ c: FloodCategory) -> UIColor {
        switch c {
        case .major: UIColor(red: 0.78, green: 0.25, blue: 1.0, alpha: 1)
        case .moderate: UIColor(red: 1.0, green: 0.2, blue: 0.2, alpha: 1)
        case .minor: UIColor(red: 1.0, green: 0.55, blue: 0.0, alpha: 1)
        case .action: UIColor(red: 1.0, green: 0.85, blue: 0.0, alpha: 1)
        case .none: UIColor(red: 0.2, green: 0.8, blue: 0.3, alpha: 1)
        case .unknown: UIColor(white: 0.6, alpha: 1)
        }
    }
    /// NWS flood products: warnings red, advisories amber, watches yellow outline.
    static func alert(sig: String) -> UIColor {
        switch sig {
        case "W": UIColor(red: 1.0, green: 0.23, blue: 0.19, alpha: 1)
        case "Y": UIColor(red: 1.0, green: 0.62, blue: 0.1, alpha: 1)
        default: UIColor(red: 1.0, green: 0.9, blue: 0.2, alpha: 1)
        }
    }
    static let offlineLand = UIColor(red: 0.11, green: 0.12, blue: 0.14, alpha: 1)
    static let offlineWater = UIColor(red: 0.10, green: 0.22, blue: 0.36, alpha: 1)
}

enum BaseMode: String, CaseIterable, Identifiable {
    case auto, apple, outline
    var id: String { rawValue }
    var label: String { self == .auto ? "Auto" : self == .apple ? "Apple map" : "Offline outline" }
}

/// Which flood zones to draw: FEMA's live map tiles (whole USA, needs network) or the offline pack polygons.
enum ZoneMode: String, CaseIterable, Identifiable {
    case auto, fema, pack
    var id: String { rawValue }
    var label: String { self == .auto ? "Auto" : self == .fema ? "FEMA live tiles (USA)" : "Offline pack (4 areas)" }
}

final class GaugeAnnotation: MKPointAnnotation { var gauge: Gauge?; var category: FloodCategory = .unknown }
final class NatGaugeAnnotation: MKPointAnnotation { var gauge: NatGauge?; var category: FloodCategory = .unknown }
final class ShelterAnnotation: MKPointAnnotation { var shelter: Shelter? }
final class SpotAnnotation: MKPointAnnotation {}

// MARK: - FEMA NFHL live tiles

/// Tile timing, shared with the UI and the log.
final class TileStats: @unchecked Sendable {
    static let shared = TileStats()
    private let lock = NSLock()
    private var ms: [Int] = []
    private var bytes = 0
    private var fails = 0
    private var byZ: [Int: (n: Int, ms: Int)] = [:]
    func add(z: Int, ms t: Int, bytes b: Int, ok: Bool) {
        lock.lock()
        if ok { lastTileAt = Date(); ms.append(t); bytes += b; let cur = byZ[z] ?? (0, 0); byZ[z] = (cur.n + 1, cur.ms + t) } else { fails += 1 }
        let n = ms.count, f = fails
        let line: String? = (n + f) % 12 == 0 ? summaryLocked() : nil
        lock.unlock()
        if let line { log.notice("[Flood] fema tiles \(line, privacy: .public)") }
        _ = n
    }
    private var hits = 0
    private var retries = 0
    private var lastTileAt = Date.distantPast
    /// A FEMA tile was drawn in the last few seconds: the user is at a zoom where zones show.
    var recentlyDrawn: Bool { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(lastTileAt) < 8 }
    func cached() { lock.lock(); hits += 1; lastTileAt = Date(); lock.unlock() }
    func retried() { lock.lock(); retries += 1; lock.unlock() }
    var summary: String { lock.lock(); defer { lock.unlock() }; return summaryLocked() }
    var summaryShort: String {
        lock.lock(); defer { lock.unlock() }
        guard !ms.isEmpty else { return fails > 0 ? "\(fails) tiles failed (offline?)" : "no tiles yet" }
        let s = ms.sorted()
        return "\(s.count) tiles, median \(String(format: "%.1f", Double(s[s.count / 2]) / 1000)) s\(fails > 0 ? ", \(fails) failed" : "")"
    }
    private func summaryLocked() -> String {
        guard !ms.isEmpty else { return fails > 0 ? "0 ok, \(fails) failed" : "none loaded yet" }
        let s = ms.sorted()
        let zs = byZ.keys.sorted().map { "z\($0) \(byZ[$0]!.ms / max(1, byZ[$0]!.n)) ms×\(byZ[$0]!.n)" }.joined(separator: ", ")
        return "n=\(s.count) failed=\(fails) retries=\(retries) cache_hits=\(hits) median=\(s[s.count / 2]) ms p90=\(s[min(s.count - 1, s.count * 9 / 10)]) ms total=\(bytes / 1024) KB [\(zs)]"
    }
}

/// FEMA's NFHL MapServer draws flood zones only at scales of 1:36,112 and larger (zoom 14+). Below that we ask
/// for a bigger image of the same tile (z13: 512 px, z12: 1024, z11: 2048) so the server still draws, and
/// MapKit scales it into the tile. Measured from Linux: z14 256 px ~0.35 s, z12 1024 px ~0.7 s, z11 2048 px ~1.2 s.
final class FEMATileOverlay: MKTileOverlay {
    static let export = "https://hazards.fema.gov/arcgis/rest/services/public/NFHL/MapServer/export"

    static func make() -> FEMATileOverlay {
        let t = FEMATileOverlay(urlTemplate: nil)
        t.minimumZ = 11
        t.maximumZ = 20
        t.canReplaceMapContent = false
        return t
    }

    override func url(forTilePath p: MKTileOverlayPath) -> URL {
        let n = pow(2.0, Double(p.z)), r = 20037508.342789244, s = 2 * r / n
        let x0 = -r + Double(p.x) * s, y1 = r - Double(p.y) * s
        let px = p.z >= 14 ? 512 : min(4096, 256 << (14 - p.z))
        let q = "bbox=\(x0),\(y1 - s),\(x0 + s),\(y1)&bboxSR=3857&imageSR=3857&size=\(px),\(px)&format=png32&transparent=true&layers=show:28&f=image"
        return URL(string: "\(Self.export)?\(q)")!
    }

    /// Own session: at most 4 connections to FEMA (more gets connection resets), 15 s per try.
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 4
        c.timeoutIntervalForRequest = 15
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    /// FEMA answers max-age=0, so tiles are kept here: anything viewed online also shows offline later.
    static let cacheDir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("fema-tiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, (any Error)?) -> Void) {
        let file = Self.cacheDir.appendingPathComponent("\(path.z)_\(path.x)_\(path.y).png")
        if let d = try? Data(contentsOf: file) { TileStats.shared.cached(); result(d, nil); return }
        let url = url(forTilePath: path)
        let z = path.z
        let t0 = Date()
        nonisolated(unsafe) let done = result
        Self.fetch(url, tries: 3) { d, err in
            let ok = d != nil
            TileStats.shared.add(z: z, ms: Int(Date().timeIntervalSince(t0) * 1000), bytes: d?.count ?? 0, ok: ok)
            if let d { try? d.write(to: file, options: .atomic) }
            done(d, err)
        }
    }

    /// FEMA's server resets some connections under load: retry with a short back-off.
    private static func fetch(_ url: URL, tries: Int, _ done: @escaping @Sendable (Data?, (any Error)?) -> Void) {
        var req = URLRequest(url: url)
        req.setValue("floodmap-demo/1.0", forHTTPHeaderField: "User-Agent")
        session.dataTask(with: req) { d, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if err == nil, code == 200, let d, d.count > 0 { done(d, nil); return }
            if tries > 1 {
                TileStats.shared.retried()
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { fetch(url, tries: tries - 1, done) }
            } else { done(nil, err) }
        }.resume()
    }
}

// MARK: - Map

/// Whole-USA map. National layers: NWS flood alert polygons, NWPS gauges at action stage or above, state
/// outlines (offline). Street level: FEMA NFHL live tiles anywhere in the US (online) or the offline pack's
/// zone polygons for the four demo areas.
struct FloodMapView: UIViewRepresentable {
    let regions: [RegionData]
    let showOutline: Bool
    let femaTiles: Bool
    let states: [[Pt]]
    let national: NationalFile?
    let spot: CLLocationCoordinate2D?
    let simulated: Bool
    let gauges: [Gauge]
    let shelters: [Shelter]
    let recenterToken: Int
    var route: RouteResult? = nil
    var onLongPress: (CLLocationCoordinate2D) -> Void
    var onSelectGauge: (Gauge) -> Void
    var onSelectShelter: (Shelter) -> Void
    var onZoom: (Double) -> Void

    static let usa = MKCoordinateRegion(center: .init(latitude: 39.0, longitude: -96.5), span: .init(latitudeDelta: 28, longitudeDelta: 60))

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MKMapView {
        let m = MKMapView()
        m.delegate = context.coordinator
        m.pointOfInterestFilter = .excludingAll
        m.showsCompass = true
        m.showsScale = true
        m.overrideUserInterfaceStyle = .dark
        for id in ["g", "n", "s", "p"] { m.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: id) }
        m.addGestureRecognizer(UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.longPress(_:))))
        m.setRegion(Self.usa, animated: false)
        log.notice("[Flood] map opened on USA")
        return m
    }

    func updateUIView(_ m: MKMapView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync(m)
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: FloodMapView
        private var overlayKey = ""
        private var annotationKey = ""
        private var lastSpot: CLLocationCoordinate2D?
        private var recenter = 0
        private var zoneCache: [String: [MKOverlay]] = [:]
        private var outlineCache: [String: [MKOverlay]] = [:]
        private var changedAt = Date()
        private var pendingRenderLog = false
        private var counts = (zones: 0, gauges: 0, shelters: 0, alerts: 0)
        private var routeId: UUID?
        private var routeOverlays: [MKOverlay] = []

        init(_ p: FloodMapView) { parent = p }

        func sync(_ m: MKMapView) {
            let p = parent
            let okey = "\(p.regions.map(\.region.id).sorted())|\(p.showOutline)|\(p.femaTiles)|\(p.national?.fetched ?? "")|\(p.states.count)"
            if okey != overlayKey {
                let t0 = Date()
                m.removeOverlays(m.overlays); routeId = nil
                var list: [MKOverlay] = []
                if p.showOutline {
                    list.append(SolidTiles.overlay())
                    for d in p.regions { list += outline(d) }
                    if !p.states.isEmpty {
                        let ls = p.states.map { r in MKPolyline(coordinates: r.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }, count: r.count) }
                        let ml = MKMultiPolyline(ls); ml.title = "states"; list.append(ml)
                    }
                }
                var zoneClasses = 0
                if p.femaTiles { list.append(FEMATileOverlay.make()) }
                else { for d in p.regions { let z = zones(d); zoneClasses += z.count; list += z } }
                var alertPolys = 0
                if let n = p.national {
                    var by: [String: [MKPolygon]] = [:]
                    for a in n.alerts {
                        for ring in a.rings where ring.count >= 4 {
                            let cs = ring.map { CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0]) }
                            by[a.sig, default: []].append(MKPolygon(coordinates: cs, count: cs.count))
                        }
                    }
                    for sig in ["A", "Y", "W"] { if let ps = by[sig] { let mp = MKMultiPolygon(ps); mp.title = "alert:\(sig)"; list.append(mp); alertPolys += ps.count } }
                }
                if p.showOutline {
                    for d in p.regions { if let r = roads(d) { list.append(r) } }
                }
                m.addOverlays(list, level: .aboveRoads)
                counts.zones = p.femaTiles ? -1 : p.regions.reduce(0) { $0 + $1.zones.count }
                counts.alerts = alertPolys
                log.notice("[Flood] map overlays regions=\(p.regions.count) fema_tiles=\(p.femaTiles) outline=\(p.showOutline) zone_classes=\(zoneClasses) alert_polygons=\(alertPolys) states=\(p.states.count) built in \(When.ms(since: t0)) ms")
                overlayKey = okey
                markChanged()
            }
            if p.route?.id != routeId {
                m.removeOverlays(routeOverlays); routeOverlays = []
                if let r = p.route {
                    let cs = r.points.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }
                    let line = MKPolyline(coordinates: cs, count: cs.count); line.title = "route"
                    routeOverlays.append(line)
                    if !r.riskySegments.isEmpty {
                        let risky = MKMultiPolyline(r.riskySegments.map { s in MKPolyline(coordinates: s.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }, count: s.count) })
                        risky.title = "routeRisk"; routeOverlays.append(risky)
                    }
                    m.addOverlays(routeOverlays, level: .aboveLabels)
                    m.setVisibleMapRect(line.boundingMapRect, edgePadding: UIEdgeInsets(top: 160, left: 40, bottom: 200, right: 60), animated: true)
                    log.notice("[Flood] map shows route to \(r.toName, privacy: .public) points=\(r.points.count) risky=\(r.riskySegments.count)")
                }
                routeId = p.route?.id
                markChanged()
            }
            m.showsUserLocation = !p.simulated
            let natKey = p.national?.gauges.map { $0.lid + $0.status }.joined() ?? ""
            let akey = "\(p.gauges.map { $0.lid + "\($0.worst)" }.joined())|\(natKey.hashValue)|\(p.shelters.count)|\(p.spot?.latitude ?? 0),\(p.spot?.longitude ?? 0)|\(p.simulated)"
            if akey != annotationKey {
                m.removeAnnotations(m.annotations.filter { !($0 is MKUserLocation) })
                var anns: [MKAnnotation] = []
                let local = Set(p.gauges.map(\.lid))
                for g in p.gauges {
                    let a = GaugeAnnotation(); a.coordinate = g.coord; a.title = g.name; a.gauge = g; a.category = g.worst
                    a.subtitle = g.latest.map { String(format: "%.1f ft · ", $0.v) + g.worst.label }
                    anns.append(a)
                }
                for g in p.national?.gauges ?? [] where !local.contains(g.lid) {
                    let a = NatGaugeAnnotation(); a.coordinate = .init(latitude: g.lat, longitude: g.lon); a.gauge = g; a.category = g.category
                    a.title = g.name
                    a.subtitle = "\(g.category.label)\(g.observed.map { String(format: " · %.1f %@", $0, g.units ?? "ft") } ?? "")\(g.obstime.map { " · \($0) UTC" } ?? "")"
                    anns.append(a)
                }
                for s in p.shelters {
                    let a = ShelterAnnotation(); a.coordinate = s.coord; a.title = s.title; a.shelter = s
                    a.subtitle = s.open ? "OPEN (FEMA)" : "Designated shelter · not reported open"
                    anns.append(a)
                }
                if p.simulated, let sp = p.spot { let a = SpotAnnotation(); a.coordinate = sp; a.title = "Checking here"; anns.append(a) }
                m.addAnnotations(anns)
                counts.gauges = p.gauges.count + (p.national?.gauges.filter { !local.contains($0.lid) }.count ?? 0)
                counts.shelters = p.shelters.count
                annotationKey = akey
                markChanged()
            }
            // The map opens on the whole USA; it moves to the spot only when the spot changes or on the scope button.
            if let sp = p.spot {
                let moved = lastSpot.map { Geo.dist($0, sp) > 1 } ?? false
                if moved || recenter != p.recenterToken {
                    m.setRegion(MKCoordinateRegion(center: sp, latitudinalMeters: 2500, longitudinalMeters: 2500), animated: true)
                    log.notice("[Flood] map zoom to spot \(sp.latitude, format: .fixed(precision: 4)),\(sp.longitude, format: .fixed(precision: 4))")
                }
                lastSpot = sp
                recenter = p.recenterToken
            }
        }

        private func markChanged() { changedAt = Date(); pendingRenderLog = true }

        func mapViewDidFinishRenderingMap(_ mapView: MKMapView, fullyRendered: Bool) {
            guard pendingRenderLog else { return }
            pendingRenderLog = false
            let z = counts.zones < 0 ? "fema-tiles" : "\(counts.zones)"
            log.notice("[Flood] map rendered zones=\(z, privacy: .public) alerts=\(self.counts.alerts) gauges=\(self.counts.gauges) shelters=\(self.counts.shelters) fully=\(fullyRendered) ms=\(When.ms(since: self.changedAt)) zoom=\(Self.zoom(mapView), format: .fixed(precision: 1))")
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let z = Self.zoom(mapView), cb = parent.onZoom
            DispatchQueue.main.async { cb(z) }   // never mutate SwiftUI state inside a view update
        }

        static func zoom(_ m: MKMapView) -> Double {
            let w = max(1, Double(m.bounds.width))
            return log2(360 * w / 256 / max(1e-9, m.region.span.longitudeDelta))
        }

        // MARK: overlay builders (cached per region)

        static func polygon(_ rings: [[Pt]]) -> MKPolygon? {
            guard let outer = rings.first, outer.count >= 3 else { return nil }
            let holes = rings.dropFirst().compactMap { r -> MKPolygon? in
                let cs = r.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }
                return cs.count >= 3 ? MKPolygon(coordinates: cs, count: cs.count) : nil
            }
            let cs = outer.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }
            return MKPolygon(coordinates: cs, count: cs.count, interiorPolygons: holes)
        }

        private func zones(_ d: RegionData) -> [MKOverlay] {
            if let c = zoneCache[d.region.id] { return c }
            var by: [Risk: [MKPolygon]] = [:]
            for z in d.zones where z.risk != .minimal && z.risk != .water {
                if let p = Self.polygon(z.rings) { by[z.risk, default: []].append(p) }
            }
            let out: [MKOverlay] = Risk.allCases.sorted { $0.order < $1.order }.compactMap { r in
                guard let ps = by[r], !ps.isEmpty else { return nil }
                let m = MKMultiPolygon(ps); m.title = "zone:\(r.rawValue)"; return m
            }
            zoneCache[d.region.id] = out
            return out
        }

        private func outline(_ d: RegionData) -> [MKOverlay] {
            if let c = outlineCache[d.region.id] { return c }
            var out: [MKOverlay] = []
            let water = d.outline.water.compactMap(Self.polygon)
            if !water.isEmpty { let m = MKMultiPolygon(water); m.title = "water"; out.append(m) }
            let county = d.outline.county.map { l in MKPolyline(coordinates: l.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }, count: l.count) }
            if !county.isEmpty { let m = MKMultiPolyline(county); m.title = "county"; out.append(m) }
            outlineCache[d.region.id] = out
            return out
        }

        private func roads(_ d: RegionData) -> MKOverlay? {
            let key = d.region.id + ":roads"
            if let c = outlineCache[key] { return c.first }
            let lines = d.outline.roads.map { r in MKPolyline(coordinates: r.pts.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }, count: r.pts.count) }
            guard !lines.isEmpty else { return nil }
            let m = MKMultiPolyline(lines); m.title = "roads"
            outlineCache[key] = [m]
            return m
        }

        // MARK: renderers / views

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let t = overlay as? FEMATileOverlay { let r = MKTileOverlayRenderer(tileOverlay: t); r.alpha = 0.7; return r }
            if let t = overlay as? MKTileOverlay { return MKTileOverlayRenderer(tileOverlay: t) }
            if let mp = overlay as? MKMultiPolygon {
                let r = MKMultiPolygonRenderer(multiPolygon: mp)
                let title = mp.title ?? ""
                if title == "water" {
                    r.fillColor = Palette.offlineWater; r.strokeColor = UIColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 0.8); r.lineWidth = 0.5
                } else if title.hasPrefix("zone:"), let risk = Risk(rawValue: String(title.dropFirst(5))) {
                    let c = Palette.risk(risk)
                    r.fillColor = c.withAlphaComponent(risk == .moderate ? 0.30 : 0.42)
                    r.strokeColor = c.withAlphaComponent(0.9); r.lineWidth = 0.6
                } else if title.hasPrefix("alert:") {
                    let sig = String(title.dropFirst(6)), c = Palette.alert(sig: sig)
                    r.fillColor = c.withAlphaComponent(sig == "A" ? 0.08 : 0.22)
                    r.strokeColor = c.withAlphaComponent(0.95); r.lineWidth = sig == "W" ? 1.5 : 1
                }
                return r
            }
            if let pl = overlay as? MKPolyline, pl.title == "route" {
                let r = MKPolylineRenderer(polyline: pl)
                r.strokeColor = UIColor(red: 0.2, green: 0.95, blue: 1, alpha: 0.95); r.lineWidth = 7; r.lineCap = .round; r.lineJoin = .round
                return r
            }
            if let ml = overlay as? MKMultiPolyline, ml.title == "routeRisk" {
                let r = MKMultiPolylineRenderer(multiPolyline: ml)
                r.strokeColor = UIColor(red: 1, green: 0.45, blue: 0.1, alpha: 1); r.lineWidth = 8; r.lineCap = .round
                return r
            }
            if let ml = overlay as? MKMultiPolyline {
                let r = MKMultiPolylineRenderer(multiPolyline: ml)
                switch ml.title {
                case "county": r.strokeColor = UIColor(white: 0.85, alpha: 0.6); r.lineWidth = 1.2; r.lineDashPattern = [6, 4]
                case "states": r.strokeColor = UIColor(white: 0.9, alpha: 0.85); r.lineWidth = 1.2
                default: r.strokeColor = UIColor(white: 0.55, alpha: 0.55); r.lineWidth = 0.8
                }
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MKUserLocation { return nil }
            if let g = annotation as? GaugeAnnotation {
                let v = mapView.dequeueReusableAnnotationView(withIdentifier: "g", for: annotation) as! MKMarkerAnnotationView
                v.markerTintColor = Palette.category(g.category); v.glyphImage = UIImage(systemName: "water.waves")
                v.displayPriority = .required; v.canShowCallout = true
                v.rightCalloutAccessoryView = UIButton(type: .detailDisclosure)
                return v
            }
            if let g = annotation as? NatGaugeAnnotation {
                let v = mapView.dequeueReusableAnnotationView(withIdentifier: "n", for: annotation) as! MKMarkerAnnotationView
                v.markerTintColor = Palette.category(g.category); v.glyphImage = UIImage(systemName: "water.waves")
                v.displayPriority = g.category >= .moderate ? .required : .defaultHigh
                v.canShowCallout = true; v.rightCalloutAccessoryView = nil
                return v
            }
            if let s = annotation as? ShelterAnnotation {
                let v = mapView.dequeueReusableAnnotationView(withIdentifier: "s", for: annotation) as! MKMarkerAnnotationView
                let open = s.shelter?.open == true
                v.markerTintColor = open ? UIColor(red: 0.1, green: 0.75, blue: 0.35, alpha: 1) : UIColor(white: 0.45, alpha: 1)
                v.glyphImage = UIImage(systemName: "house.fill")
                v.displayPriority = open ? .required : .defaultLow
                v.clusteringIdentifier = open ? nil : "shelter"
                v.canShowCallout = true
                v.rightCalloutAccessoryView = UIButton(type: .detailDisclosure)
                return v
            }
            if annotation is SpotAnnotation {
                let v = mapView.dequeueReusableAnnotationView(withIdentifier: "p", for: annotation) as! MKMarkerAnnotationView
                v.markerTintColor = .white; v.glyphImage = UIImage(systemName: "figure.stand"); v.glyphTintColor = .black
                v.displayPriority = .required
                return v
            }
            return nil
        }

        func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView, calloutAccessoryControlTapped control: UIControl) {
            if let g = (view.annotation as? GaugeAnnotation)?.gauge { parent.onSelectGauge(g) }
            if let s = (view.annotation as? ShelterAnnotation)?.shelter { parent.onSelectShelter(s) }
        }

        @objc func longPress(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began, let m = g.view as? MKMapView else { return }
            let c = m.convert(g.location(in: m), toCoordinateFrom: m)
            log.notice("[Flood] map long-press pin \(c.latitude, format: .fixed(precision: 5)),\(c.longitude, format: .fixed(precision: 5))")
            parent.onLongPress(c)
        }
    }
}

/// Solid tiles that replace Apple's base map, so the overlays sit on a clean background when there is no
/// network (Apple tiles that were never cached would otherwise show as an empty grid).
enum SolidTiles {
    @MainActor static func overlay() -> MKTileOverlay {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("floodmap-land.png")
        if !FileManager.default.fileExists(atPath: url.path) {
            let img = UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256)).image { ctx in
                Palette.offlineLand.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
            }
            try? img.pngData()?.write(to: url)
        }
        let t = MKTileOverlay(urlTemplate: url.absoluteString)
        t.canReplaceMapContent = true
        return t
    }
}
