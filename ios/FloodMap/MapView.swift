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
    static let offlineLand = UIColor(red: 0.11, green: 0.12, blue: 0.14, alpha: 1)
    static let offlineWater = UIColor(red: 0.10, green: 0.22, blue: 0.36, alpha: 1)
}

enum BaseMode: String, CaseIterable, Identifiable {
    case auto, apple, outline
    var id: String { rawValue }
    var label: String { self == .auto ? "Auto" : self == .apple ? "Apple map" : "Offline outline" }
}

final class GaugeAnnotation: MKPointAnnotation { var gauge: Gauge?; var category: FloodCategory = .unknown }
final class ShelterAnnotation: MKPointAnnotation { var shelter: Shelter? }
final class SpotAnnotation: MKPointAnnotation {}

/// MKMapView with FEMA zones as one multipolygon per risk class (fast even for Philadelphia's ~3,500 polygons),
/// an optional offline base (solid tiles + Census water/roads/county lines), gauges, shelters and the spot.
struct FloodMapView: UIViewRepresentable {
    let data: RegionData?
    let showOutline: Bool
    let spot: CLLocationCoordinate2D?
    let simulated: Bool
    let gauges: [Gauge]
    let shelters: [Shelter]
    let recenterToken: Int
    var onLongPress: (CLLocationCoordinate2D) -> Void
    var onSelectGauge: (Gauge) -> Void
    var onSelectShelter: (Shelter) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MKMapView {
        let m = MKMapView()
        m.delegate = context.coordinator
        m.pointOfInterestFilter = .excludingAll
        m.showsCompass = true
        m.showsScale = true
        m.overrideUserInterfaceStyle = .dark
        m.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: "g")
        m.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: "s")
        m.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: "p")
        let lp = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.longPress(_:)))
        m.addGestureRecognizer(lp)
        return m
    }

    func updateUIView(_ m: MKMapView, context: Context) {
        let c = context.coordinator
        c.parent = self
        c.sync(m)
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: FloodMapView
        private var regionId: String?
        private var outlineOn: Bool?
        private var baseOverlays: [MKOverlay] = []
        private var zoneOverlays: [MKOverlay] = []
        private var lastSpot: CLLocationCoordinate2D?
        private var annotationKey = ""
        private var recenter = -1

        init(_ p: FloodMapView) { parent = p }

        func sync(_ m: MKMapView) {
            let rid = parent.data?.region.id
            if rid != regionId || parent.showOutline != outlineOn {
                let t0 = Date()
                m.removeOverlays(baseOverlays + zoneOverlays)
                baseOverlays = []; zoneOverlays = []
                if parent.showOutline, let d = parent.data { baseOverlays = Self.outlineOverlays(d.outline) }
                if let d = parent.data { zoneOverlays = Self.zoneOverlays(d.zones) }
                if !baseOverlays.isEmpty { m.addOverlays(baseOverlays, level: .aboveRoads) }
                m.addOverlays(zoneOverlays, level: .aboveRoads)
                if parent.showOutline, let d = parent.data, let roads = Self.roadOverlay(d.outline) { m.addOverlay(roads, level: .aboveRoads); baseOverlays.append(roads) }
                if rid != regionId, let d = parent.data, parent.spot == nil {
                    m.setRegion(MKCoordinateRegion(center: d.region.center, latitudinalMeters: 6000, longitudinalMeters: 6000), animated: false)
                }
                log.notice("[Flood] map overlays region=\(rid ?? "none", privacy: .public) outline=\(self.parent.showOutline) zones=\(self.zoneOverlays.count) classes base=\(self.baseOverlays.count) in \(When.ms(since: t0)) ms")
                regionId = rid; outlineOn = parent.showOutline
            }
            m.showsUserLocation = !parent.simulated
            let key = "\(parent.gauges.map(\.lid).joined()),\(parent.gauges.map { "\($0.worst)" }.joined()),\(parent.shelters.count),\(parent.spot?.latitude ?? 0),\(parent.spot?.longitude ?? 0),\(parent.simulated)"
            if key != annotationKey {
                m.removeAnnotations(m.annotations.filter { !($0 is MKUserLocation) })
                var anns: [MKAnnotation] = []
                for g in parent.gauges {
                    let a = GaugeAnnotation(); a.coordinate = g.coord; a.title = g.name; a.gauge = g; a.category = g.worst
                    a.subtitle = g.latest.map { String(format: "%.1f ft · ", $0.v) + g.worst.label }
                    anns.append(a)
                }
                for s in parent.shelters {
                    let a = ShelterAnnotation(); a.coordinate = s.coord; a.title = s.title; a.shelter = s
                    a.subtitle = s.open ? "OPEN (FEMA)" : "Designated shelter · not reported open"
                    anns.append(a)
                }
                if parent.simulated, let sp = parent.spot {
                    let a = SpotAnnotation(); a.coordinate = sp; a.title = "Checking here"; anns.append(a)
                }
                m.addAnnotations(anns)
                annotationKey = key
            }
            if let sp = parent.spot, lastSpot.map({ Geo.dist($0, sp) > 1 }) ?? true || recenter != parent.recenterToken {
                let span = m.region.span.latitudeDelta < 0.08 && lastSpot != nil ? m.region.span : MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03)
                m.setRegion(MKCoordinateRegion(center: sp, span: span), animated: lastSpot != nil)
                lastSpot = sp
                recenter = parent.recenterToken
            }
        }

        static func polygon(_ rings: [[Pt]]) -> MKPolygon? {
            guard let outer = rings.first, outer.count >= 3 else { return nil }
            let holes = rings.dropFirst().compactMap { r -> MKPolygon? in
                let cs = r.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }
                return cs.count >= 3 ? MKPolygon(coordinates: cs, count: cs.count) : nil
            }
            let cs = outer.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }
            return MKPolygon(coordinates: cs, count: cs.count, interiorPolygons: holes)
        }

        static func zoneOverlays(_ zones: [Zone]) -> [MKOverlay] {
            var by: [Risk: [MKPolygon]] = [:]
            for z in zones where z.risk != .minimal && z.risk != .water {
                if let p = polygon(z.rings) { by[z.risk, default: []].append(p) }
            }
            return Risk.allCases.sorted { $0.order < $1.order }.compactMap { r in
                guard let ps = by[r], !ps.isEmpty else { return nil }
                let m = MKMultiPolygon(ps); m.title = "zone:\(r.rawValue)"; return m
            }
        }

        static func outlineOverlays(_ o: Outline) -> [MKOverlay] {
            var out: [MKOverlay] = []
            let base = SolidTiles.overlay()
            out.append(base)
            let water = o.water.compactMap(polygon)
            if !water.isEmpty { let m = MKMultiPolygon(water); m.title = "water"; out.append(m) }
            let county = o.county.map { l in MKPolyline(coordinates: l.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }, count: l.count) }
            if !county.isEmpty { let m = MKMultiPolyline(county); m.title = "county"; out.append(m) }
            return out
        }

        static func roadOverlay(_ o: Outline) -> MKOverlay? {
            let lines = o.roads.map { r in MKPolyline(coordinates: r.pts.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }, count: r.pts.count) }
            guard !lines.isEmpty else { return nil }
            let m = MKMultiPolyline(lines); m.title = "roads"; return m
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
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
                }
                return r
            }
            if let ml = overlay as? MKMultiPolyline {
                let r = MKMultiPolylineRenderer(multiPolyline: ml)
                if ml.title == "county" { r.strokeColor = UIColor(white: 0.85, alpha: 0.7); r.lineWidth = 1.5; r.lineDashPattern = [6, 4] }
                else { r.strokeColor = UIColor(white: 0.55, alpha: 0.55); r.lineWidth = 0.8 }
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
