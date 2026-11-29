import SwiftUI
import MapKit
import UIKit

enum Palette {
    static func risk(_ r: Risk) -> UIColor {
        switch r {
        // docs/STYLE.md: FEMA risk zones never use blue (blue = NOAA forecast water now)
        case .high_coastal: Palette.magenta
        case .floodway: Palette.redOrange
        case .high: Palette.amber
        case .moderate: Palette.tan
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
    static let amber = UIColor(red: 1.0, green: 0.702, blue: 0.0, alpha: 1)        // #FFB300  A / AE / AO
    static let magenta = UIColor(red: 0.878, green: 0.251, blue: 0.984, alpha: 1)   // #E040FB  VE
    static let redOrange = UIColor(red: 1.0, green: 0.341, blue: 0.133, alpha: 1)   // #FF5722  floodway
    static let tan = UIColor(red: 0.824, green: 0.706, blue: 0.549, alpha: 1)       // #D2B48C  0.2% (500-yr)
    static let forecastBlue = UIColor(red: 0.118, green: 0.565, blue: 1.0, alpha: 1) // #1E90FF  NOAA forecast water

    /// Hatch line spacing in points (docs/STYLE.md: 8). Denser = 6, sparser = 12. FLOOD_DEMO_HATCH=6|8|12 to compare.
    nonisolated(unsafe) static var hatchSpacing: CGFloat = {
        if let v = ProcessInfo.processInfo.environment["FLOOD_DEMO_HATCH"].flatMap(Double.init), v >= 4, v <= 20 { return CGFloat(v) }
        return 12   // Mac test: 6 is a solid wash, 12 keeps street names readable
    }()

    /// Fill patterns drawn in code (work offline): diagonal hatch, cross-hatch, sparse dots. Tile = 2 x spacing.
    static func pattern(_ kind: String, _ c: UIColor) -> UIImage {
        let step = hatchSpacing
        let s: CGFloat = step * 2
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 2; fmt.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: s, height: s), format: fmt).image { ctx in
            let g = ctx.cgContext
            g.setStrokeColor(c.withAlphaComponent(0.75).cgColor); g.setFillColor(c.withAlphaComponent(0.8).cgColor)
            switch kind {
            case "cross":
                g.setLineWidth(2)
                for o in stride(from: -s, through: s, by: step) {
                    g.move(to: CGPoint(x: o, y: s)); g.addLine(to: CGPoint(x: o + s, y: 0))
                    g.move(to: CGPoint(x: o, y: 0)); g.addLine(to: CGPoint(x: o + s, y: s))
                }
                g.strokePath()
            case "dots":
                g.fillEllipse(in: CGRect(x: s * 0.125, y: s * 0.125, width: 3, height: 3)); g.fillEllipse(in: CGRect(x: s * 0.625, y: s * 0.625, width: 3, height: 3))
            default:   // diagonal hatch
                g.setLineWidth(2.5)
                for o in stride(from: -s, through: s, by: step) { g.move(to: CGPoint(x: o, y: s)); g.addLine(to: CGPoint(x: o + s, y: 0)) }
                g.strokePath()
            }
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
        if let line { flog.notice("[Flood] fema tiles \(line, privacy: .public)") }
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
    var roads: RoadGraph? = nil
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
        flog.notice("[Flood] map opened on USA")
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
        private var changedAt = Date()
        private var pendingRenderLog = false
        private var counts = (zones: 0, gauges: 0, shelters: 0, alerts: 0)
        private var routeId: UUID?
        private var renderers = 0
        private var routeOverlays: [MKOverlay] = []

        init(_ p: FloodMapView) { parent = p }

        func sync(_ m: MKMapView) {
            let p = parent
            let gkey = p.roads.map { "\($0.counties)" } ?? "none"
            let okey = "\(p.regions.map(\.region.id).sorted())|\(p.showOutline)|\(p.femaTiles)|\(p.national?.fetched ?? "")|\(p.states.count)|\(gkey)"
            if okey != overlayKey {
                let t0 = Date()
                m.removeOverlays(m.overlays); routeId = nil
                var list: [MKOverlay] = []
                // One tile layer drawn by us (spatially indexed): offline base (land, water, state lines, saved
                // streets) and/or the saved FEMA zone polygons. Big multi-polygon overlays starved MapKit offline.
                let drawZones = !p.femaTiles
                if p.showOutline || drawZones {
                    let layers = OfflineLayers(regions: p.regions, graph: p.showOutline ? p.roads : nil, states: p.showOutline ? p.states : [])
                    list.append(OfflineTileOverlay(layers: layers, base: p.showOutline, zones: drawZones))
                }
                if p.femaTiles { list.append(FEMATileOverlay.make()) }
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
                m.addOverlays(list, level: .aboveRoads)
                counts.zones = p.femaTiles ? -1 : p.regions.reduce(0) { $0 + $1.zones.count }
                counts.alerts = alertPolys
                flog.notice("[Flood] map overlays regions=\(p.regions.count) fema_tiles=\(p.femaTiles) outline=\(p.showOutline) pack_zones=\(drawZones) road_graph=\(gkey, privacy: .public) alert_polygons=\(alertPolys) states=\(p.states.count) built in \(When.ms(since: t0)) ms")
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
                    m.setVisibleMapRect(line.boundingMapRect, edgePadding: UIEdgeInsets(top: 130, left: 50, bottom: 290, right: 80), animated: true)
                    flog.notice("[Flood] map shows route to \(r.toName, privacy: .public) points=\(r.points.count) risky=\(r.riskySegments.count)")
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
                    flog.notice("[Flood] map zoom to spot \(sp.latitude, format: .fixed(precision: 4)),\(sp.longitude, format: .fixed(precision: 4))")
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
            if parent.showOutline {
                let st = OfflineTileOverlay.stats.snapshot()
                flog.notice("[Flood] offline map check: overlays drawn=\(mapView.overlays.count) renderers=\(self.renderers) tiles=\(st.tiles) roads=\(st.roads) zones=\(st.zones) water=\(st.water) route_points=\(self.parent.route?.points.count ?? 0) route_on_map=\(mapView.overlays.contains { ($0 as? MKPolyline)?.title == "route" })")
            }
            flog.notice("[Flood] map rendered zones=\(z, privacy: .public) alerts=\(self.counts.alerts) gauges=\(self.counts.gauges) shelters=\(self.counts.shelters) fully=\(fullyRendered) ms=\(When.ms(since: self.changedAt)) zoom=\(Self.zoom(mapView), format: .fixed(precision: 1))")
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

        // MARK: renderers / views

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            renderers += 1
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
                case "county": r.strokeColor = UIColor(white: 0.35, alpha: 0.6); r.lineWidth = 1.2; r.lineDashPattern = [6, 4]
                case "states": r.strokeColor = UIColor(white: 0.3, alpha: 0.85); r.lineWidth = 1.2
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
            flog.notice("[Flood] map long-press pin \(c.latitude, format: .fixed(precision: 5)),\(c.longitude, format: .fixed(precision: 5))")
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


// MARK: - Offline tile layer (our own renderer)

/// Map features for the tile renderer, indexed so a street-level tile touches only its own roads.
final class OfflineLayers: @unchecked Sendable {
    struct Poly { let rings: [[Pt]]; let minX, minY, maxX, maxY: Double; let risk: Risk? }
    var zones: [Poly] = []
    var water: [Poly] = []
    var states: [[Pt]] = []
    var roads: [Int64: [(cls: UInt8, pts: [Pt])]] = [:]
    static let cell = 0.01

    static func key(_ x: Double, _ y: Double) -> Int64 { Int64((y / cell).rounded(.down)) << 32 | Int64(UInt32(bitPattern: Int32((x / cell).rounded(.down)))) }

    init(regions: [RegionData], graph: RoadGraph?, states: [[Pt]]) {
        let t0 = Date()
        func poly(_ rings: [[Pt]], _ r: Risk?) -> Poly? {
            guard let o = rings.first, o.count >= 3 else { return nil }
            let xs = o.map(\.x), ys = o.map(\.y)
            return Poly(rings: rings, minX: xs.min()!, minY: ys.min()!, maxX: xs.max()!, maxY: ys.max()!, risk: r)
        }
        for d in regions {
            zones += d.zones.filter { $0.risk != .minimal && $0.risk != .water }.sorted { $0.risk.order < $1.risk.order }.compactMap { poly($0.rings, $0.risk) }
            water += d.outline.water.compactMap { poly($0, nil) }
        }
        self.states = states
        if let g = graph {
            for e in 0..<g.edgeCount {
                let shp = g.shape(e, from: g.ea[e])
                var keys = Set<Int64>()
                for p in shp { keys.insert(Self.key(p.x, p.y)) }
                for k in keys { roads[k, default: []].append((g.cls[e], shp)) }
            }
        }
        flog.notice("[Flood] offline layers built: zones=\(self.zones.count) water=\(self.water.count) road_cells=\(self.roads.count) states=\(states.count) in \(When.ms(since: t0)) ms")
    }
}

final class OfflineTileOverlay: MKTileOverlay {
    final class Stats: @unchecked Sendable {
        private let lock = NSLock()
        private var t = 0, r = 0, z = 0, w = 0
        func add(_ a: Int, _ b: Int, _ c: Int, _ d: Int) { lock.lock(); t += 1; r += a; z += b; w += c; _ = d; lock.unlock() }
        func snapshot() -> (tiles: Int, roads: Int, zones: Int, water: Int) { lock.lock(); defer { lock.unlock() }; return (t, r, z, w) }
    }
    static let stats = Stats()
    let layers: OfflineLayers
    let base: Bool
    let zones: Bool

    init(layers: OfflineLayers, base: Bool, zones: Bool) {
        self.layers = layers; self.base = base; self.zones = zones
        super.init(urlTemplate: nil)
        canReplaceMapContent = base
        maximumZ = 20
    }

    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, (any Error)?) -> Void) {
        nonisolated(unsafe) let done = result
        let p = path
        DispatchQueue.global(qos: .userInitiated).async { [self] in done(self.render(p), nil) }
    }

    private func render(_ path: MKTileOverlayPath) -> Data? {
        let n = pow(2.0, Double(path.z))
        let w = Double(path.x) / n * 360 - 180, e = Double(path.x + 1) / n * 360 - 180
        func lat(_ y: Double) -> Double { atan(sinh(.pi * (1 - 2 * y / n))) * 180 / .pi }
        let north = lat(Double(path.y)), south = lat(Double(path.y + 1))
        func merc(_ la: Double) -> Double { Foundation.log(tan(.pi / 4 + la * .pi / 360)) }
        let mN = merc(north), mS = merc(south)
        let S: CGFloat = 512
        func pt(_ q: Pt) -> CGPoint { CGPoint(x: (q.x - w) / (e - w) * S, y: (mN - merc(q.y)) / (mN - mS) * S) }
        let padX = (e - w) * 0.05, padY = (north - south) * 0.05
        func hit(_ p: OfflineLayers.Poly) -> Bool { p.maxX >= w - padX && p.minX <= e + padX && p.maxY >= south - padY && p.minY <= north + padY }
        let z = path.z
        var nr = 0, nz = 0, nw = 0
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1; fmt.opaque = base
        let img = UIGraphicsImageRenderer(size: CGSize(width: S, height: S), format: fmt).image { c in
            let cg = c.cgContext
            func cgPath(_ rings: [[Pt]]) -> CGPath {
                let m = CGMutablePath()
                for r in rings where r.count >= 3 { m.addLines(between: r.map(pt)); m.closeSubpath() }
                return m
            }
            if base {
                cg.setFillColor(Palette.offlineLand.cgColor); cg.fill(CGRect(x: 0, y: 0, width: S, height: S))
                if z >= 8 {
                    cg.setFillColor(Palette.offlineWater.cgColor)
                    for p in layers.water where hit(p) { cg.addPath(cgPath(p.rings)); cg.fillPath(using: .evenOdd); nw += 1 }
                }
            }
            if zones && z >= 9 {
                for p in layers.zones where hit(p) {
                    let col = Palette.risk(p.risk ?? .high)
                    cg.addPath(cgPath(p.rings)); cg.setFillColor(col.withAlphaComponent(p.risk == .moderate ? 0.30 : 0.42).cgColor); cg.fillPath(using: .evenOdd)
                    if z >= 13 { cg.addPath(cgPath(p.rings)); cg.setStrokeColor(col.withAlphaComponent(0.9).cgColor); cg.setLineWidth(1); cg.strokePath() }
                    nz += 1
                }
            }
            if base && z >= 10 {
                let x0 = Int32(((w - padX) / OfflineLayers.cell).rounded(.down)), x1 = Int32(((e + padX) / OfflineLayers.cell).rounded(.down))
                let y0 = Int32(((south - padY) / OfflineLayers.cell).rounded(.down)), y1 = Int32(((north + padY) / OfflineLayers.cell).rounded(.down))
                cg.setLineCap(.round); cg.setLineJoin(.round)
                for pass in 0..<2 {   // minor roads first, major on top
                    for yy in y0...y1 { for xx in x0...x1 {
                        for r in layers.roads[Int64(yy) << 32 | Int64(UInt32(bitPattern: xx))] ?? [] {
                            let major = r.cls <= 4 || r.cls == 10
                            if (pass == 0) == major { continue }
                            if z < 12 && !(r.cls <= 3 || r.cls == 10) { continue }
                            if z < 14 && (r.cls == 8 || r.cls == 9 || r.cls == 6) { continue }
                            let width: CGFloat = major ? (z >= 15 ? 6 : z >= 13 ? 4 : 2.5) : (z >= 16 ? 4 : z >= 14 ? 2.5 : 1.2)
                            cg.setStrokeColor(major ? UIColor(white: 0.75, alpha: 0.9).cgColor : UIColor(white: 0.5, alpha: 0.85).cgColor)
                            cg.setLineWidth(r.cls == 8 ? 1 : width)
                            cg.addLines(between: r.pts.map(pt)); cg.strokePath(); nr += 1
                        }
                    } }
                }
            }
            if base && !layers.states.isEmpty {
                cg.setStrokeColor(UIColor(white: 0.9, alpha: 0.8).cgColor); cg.setLineWidth(z >= 8 ? 2 : 1.2)
                for r in layers.states where r.count >= 2 {
                    let xs = r.map(\.x), ys = r.map(\.y)
                    guard xs.max()! >= w, xs.min()! <= e, ys.max()! >= south, ys.min()! <= north else { continue }
                    cg.addLines(between: r.map(pt)); cg.strokePath()
                }
            }
        }
        Self.stats.add(nr, nz, nw, 0)
        return img.pngData()
    }
}
