import SwiftUI
import MapLibre

/// Step 2b: the flood map on MapLibre over the OSM basemap. Overlays are MapLibre sources/layers added on top
/// of the basemap layers (z-order: basemap < FEMA raster / saved zones < alerts < route < gauges < shelters < spot).
struct MapLibreFloodMap: UIViewRepresentable {
    /// Changes while an area is being saved, so the map redraws the download box (read from AreaManager in sync).
    var areaTick = 0
    let regions: [RegionData]
    let femaTiles: Bool
    let national: NationalFile?
    let spot: CLLocationCoordinate2D?
    let gauges: [Gauge]
    let shelters: [Shelter]
    let route: RouteResult?
    let recenterToken: Int
    var inund: [(rid: String, state: InundState)] = []
    var hiddenLayers: Set<String> = []
    var zoom: Double?
    var onLongPress: (CLLocationCoordinate2D) -> Void
    var onSelectGauge: (Gauge) -> Void
    var onSelectShelter: (Shelter) -> Void
    var onZoom: (Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MLNMapView {
        let m = MLNMapView(frame: .zero, styleURL: Basemap.styleURL())
        m.delegate = context.coordinator
        m.logoView.isHidden = true
        m.attributionButton.isHidden = true
        m.isPitchEnabled = true
        m.maximumPitch = 60
        MapCamera.shared.view = m
        if let s = spot { m.setCenter(s, zoomLevel: zoom ?? 15, animated: false) }
        else { m.setCenter(CLLocationCoordinate2D(latitude: 39.0, longitude: -96.5), zoomLevel: zoom ?? 3, animated: false) }
        m.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:))))
        m.addGestureRecognizer(UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.longPress(_:))))
        context.coordinator.started = Date()
        flog.notice("[Flood] maplibre map open")
        return m
    }

    func updateUIView(_ m: MLNMapView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync(m)
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency MLNMapViewDelegate {
        var parent: MapLibreFloodMap
        var started = Date()
        private var changed = Date()
        private var styleReady = false
        private var keys: [String: String] = [:]
        private var lastSpot: CLLocationCoordinate2D?
        private var recenter = 0
        private var routeId: UUID?

        init(_ p: MapLibreFloodMap) { parent = p }

        // MARK: style + overlays

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            flog.notice("[Flood] basemap style loaded sources=\(style.sources.count) layers=\(style.layers.count) in \(When.ms(since: self.started)) ms")
            styleReady = true
            keys = [:]
            sync(mapView)
            addBuildings(style)
        }

        /// 3D buildings from the offline basemap (Protomaps 'buildings' layer, 'height' in metres, no min_height:
        /// base 0), z15+, low opacity, BELOW the FEMA hatch / forecast water / route so those draw on top.
        private func addBuildings(_ style: MLNStyle) {
            var n = 0
            for src in style.sources where src.identifier.hasPrefix("osm_") {
                let id = "bld-\(src.identifier)"
                guard style.layer(withIdentifier: id) == nil else { continue }
                let l = MLNFillExtrusionStyleLayer(identifier: id, source: src)
                l.sourceLayerIdentifier = "buildings"
                l.predicate = NSPredicate(format: "height > 0")
                l.minimumZoomLevel = 15
                l.fillExtrusionHeight = NSExpression(forKeyPath: "height")
                l.fillExtrusionBase = NSExpression(forConstantValue: 0)
                l.fillExtrusionColor = NSExpression(forConstantValue: UIColor(red: 0.62, green: 0.64, blue: 0.70, alpha: 1))
                l.fillExtrusionOpacity = NSExpression(forConstantValue: 0.7)
                addBelowRoute(style, l)   // anchored below zones-fill / alerts / route
                n += 1
            }
            flog.notice("[Flood] 3D buildings layers=\(n) (offline PMTiles, z15+)")
        }

        func mapViewDidFailLoadingMap(_ mapView: MLNMapView, withError error: any Error) {
            flog.error("[Flood] basemap failed: \((error as NSError).localizedDescription, privacy: .public)")
        }

        private func changedKey(_ name: String, _ key: String) -> Bool {
            if keys[name] == key { return false }
            keys[name] = key
            return true
        }

        private func setShape(_ style: MLNStyle, _ id: String, _ shape: MLNShape?) -> MLNShapeSource {
            if let s = style.source(withIdentifier: id) as? MLNShapeSource { s.shape = shape; return s }
            let s = MLNShapeSource(identifier: id, shape: shape, options: nil)
            style.addSource(s)
            return s
        }

        static func color(_ c: UIColor) -> NSExpression { NSExpression(forConstantValue: c) }

        /// Overlay layers that arrive later (FEMA raster, forecast image) go BELOW the route: addLayer would put them
        /// on top of everything and hide the route line.
        private func addBelowRoute(_ style: MLNStyle, _ layer: MLNStyleLayer) {
            if let anchor = style.layer(withIdentifier: "zones-fill") ?? style.layer(withIdentifier: "alerts-fill") ?? style.layer(withIdentifier: "route-casing") {
                style.insertLayer(layer, below: anchor)
            } else { style.addLayer(layer) }
        }

        /// Zone/alert polygons rebuilt after a route exists must not cover it.
        private func addOverlay(_ style: MLNStyle, _ layer: MLNStyleLayer) {
            if let r = style.layer(withIdentifier: "route-casing") { style.insertLayer(layer, below: r) } else { style.addLayer(layer) }
        }

        /// Route above every overlay, then the spot pin on top.
        /// No remove/re-add: re-adding a removed layer wrapper left the route layer detached on device
        /// (visible=false, 0 source points). Later overlays go below the route via addBelowRoute instead.
        private func raiseRoute(_ style: MLNStyle, visible: Bool) {
            for id in ["route-casing", "route-line", "route-risky", "route-label", "route-plain-line", "route-plain-label"] { style.layer(withIdentifier: id)?.isVisible = visible }
        }

        /// Proof that the route is on the map: layer index, visibility, rendered features and source points.
        func routeProof(_ m: MLNMapView, _ reason: String) {
            guard let style = m.style else { return }
            let ids = style.layers.map(\.identifier)
            let idx = ids.firstIndex(of: "route-line") ?? -1
            let vis = style.layer(withIdentifier: "route-line")?.isVisible ?? false
            let rendered = m.visibleFeatures(in: m.bounds, styleLayerIdentifiers: ["route-line"]).count
            // MLNShapeSource.shape does not read back what was set on device; count the route we gave it
            let pts = self.parent.route?.points.count ?? 0
            flog.notice("[Flood] route proof (\(reason, privacy: .public)): layer index=\(idx)/\(ids.count) visible=\(vis) rendered_features=\(rendered) route_points=\(pts) route_hidden_pref=\(self.parent.hiddenLayers.contains("route")) has_route=\(self.parent.route != nil) zoom=\(m.zoomLevel, format: .fixed(precision: 2))")
        }

        func sync(_ m: MLNMapView) {
            guard styleReady, let style = m.style else { return }
            let p = parent
            let t0 = Date()

            // the area being saved for offline: its box, filling from the west as the download goes on
            let am = AreaManager.shared
            if changedKey("areabox", "\(am.box ?? [])|\(Int(am.progress * 50))") {
                var feats: [MLNPolygonFeature] = []
                if let b = am.box {
                    let e = b[0] + (b[2] - b[0]) * am.progress
                    if let f = Self.polygon([[Pt(x: b[0], y: b[1]), Pt(x: b[2], y: b[1]), Pt(x: b[2], y: b[3]), Pt(x: b[0], y: b[3]), Pt(x: b[0], y: b[1])]]) { f.attributes = ["part": "box"]; feats.append(f) }
                    if let f = Self.polygon([[Pt(x: b[0], y: b[1]), Pt(x: e, y: b[1]), Pt(x: e, y: b[3]), Pt(x: b[0], y: b[3]), Pt(x: b[0], y: b[1])]]) { f.attributes = ["part": "done"]; feats.append(f) }
                }
                let src = setShape(style, "areabox", MLNShapeCollectionFeature(shapes: feats))
                if style.layer(withIdentifier: "areabox-fill") == nil {
                    let fill = MLNFillStyleLayer(identifier: "areabox-fill", source: src)
                    fill.predicate = NSPredicate(format: "part == 'done'")
                    fill.fillColor = Self.color(UIColor(Theme.orange)); fill.fillOpacity = NSExpression(forConstantValue: 0.18)
                    addOverlay(style, fill)
                    let line = MLNLineStyleLayer(identifier: "areabox-line", source: src)
                    line.predicate = NSPredicate(format: "part == 'box'")
                    line.lineColor = Self.color(UIColor(Theme.orange)); line.lineWidth = NSExpression(forConstantValue: 3)
                    line.lineDashPattern = NSExpression(forConstantValue: [2, 2])
                    addOverlay(style, line)
                }
            }

            // FEMA NFHL raster online (zones are drawn by FEMA only at 1:36,112+, so z11-13 ask for bigger images)
            if changedKey("fema", "\(p.femaTiles)") {
                for z in [11, 12, 13, 14] {
                    if let l = style.layer(withIdentifier: "fema\(z)") { style.removeLayer(l) }
                    if let s = style.source(withIdentifier: "fema\(z)") { style.removeSource(s) }
                    guard p.femaTiles else { continue }
                    let px = z >= 14 ? 512 : 256 << (14 - z)
                    let url = "https://hazards.fema.gov/arcgis/rest/services/public/NFHL/MapServer/export?bbox={bbox-epsg-3857}&bboxSR=3857&imageSR=3857&size=\(px),\(px)&format=png32&transparent=true&layers=show:28&f=image"
                    let src = MLNRasterTileSource(identifier: "fema\(z)", tileURLTemplates: [url],
                                                  options: [.tileSize: 256, .minimumZoomLevel: z, .maximumZoomLevel: z >= 14 ? 22 : z])
                    style.addSource(src)
                    let l = MLNRasterStyleLayer(identifier: "fema\(z)", source: src)
                    defer { addBelowRoute(style, l) }
                    l.minimumZoomLevel = Float(z)
                    if z < 14 { l.maximumZoomLevel = Float(z + 1) }
                    l.rasterOpacity = NSExpression(forConstantValue: Appearance.isDark ? 0.7 : 0.4)
                    // FEMA's own raster draws AE in cyan/blue: rotate hues so blue stays reserved for forecast water
                    l.rasterHueRotation = NSExpression(forConstantValue: 180)
                    l.minimumRasterBrightness = NSExpression(forConstantValue: 0.1)
                }
            }

            // saved FEMA zone polygons (offline / pack mode)
            let zkey = "\(!p.femaTiles)|\(p.regions.map(\.region.id).sorted())"
            if changedKey("zones", zkey) {
                var feats: [MLNPolygonFeature] = []
                if !p.femaTiles {
                    for d in p.regions {
                        for z in d.zones where z.risk != .minimal && z.risk != .water {
                            if let f = Self.polygon(z.rings) { f.attributes = ["risk": z.risk.rawValue]; feats.append(f) }
                        }
                    }
                }
                let src = setShape(style, "zones", MLNShapeCollectionFeature(shapes: feats))
                if style.layer(withIdentifier: "zones-fill") == nil {
                    // FEMA long-term risk: patterns, never blue (docs/STYLE.md). One layer per class.
                    style.setImage(Palette.pattern("hatch", Palette.amber), forName: "fm-hatch-amber")
                    style.setImage(Palette.pattern("hatch", Palette.magenta), forName: "fm-hatch-magenta")
                    style.setImage(Palette.pattern("cross", Palette.redOrange), forName: "fm-cross-redorange")
                    style.setImage(Palette.pattern("dots", Palette.tan), forName: "fm-dots-tan")
                    let classes: [(String, String, String, UIColor, Double, [NSNumber]?)] = [
                        ("moderate", "zones-fill", "fm-dots-tan", Palette.tan, 0.5, [3, 2]),
                        ("high", "zones-ae", "fm-hatch-amber", Palette.amber, 0.35, nil),
                        ("high_coastal", "zones-ve", "fm-hatch-magenta", Palette.magenta, 0.35, nil),
                        ("floodway", "zones-fw", "fm-cross-redorange", Palette.redOrange, 0.45, nil)]
                    for (risk, id, img, color, op, dash) in classes {
                        let fill = MLNFillStyleLayer(identifier: id, source: src)
                        fill.predicate = NSPredicate(format: "risk == %@", risk)
                        fill.fillPattern = NSExpression(forConstantValue: img)
                        // close up (tilted fly-in) the hatch fades so the 3D buildings read standing in the zone
                        fill.fillOpacity = NSExpression(format: "mgl_interpolate:withCurveType:parameters:stops:($zoomLevel, 'linear', nil, %@)",
                                                        { let dark = Appearance.isDark; return [14: op * (dark ? 1.0 : 0.9), 16: dark ? min(op, 0.15) : 0.28] as [NSNumber: NSNumber] }())   // lighter on the light map
                        // a flat tint under the hatch, so a saved zone reads as strongly as FEMA's own live picture
                        let tint = MLNFillStyleLayer(identifier: id + "-tint", source: src)
                        tint.predicate = NSPredicate(format: "risk == %@", risk)
                        tint.fillColor = Self.color(color)
                        tint.fillOpacity = NSExpression(forConstantValue: Appearance.isDark ? 0.10 : (risk == "moderate" ? 0.08 : 0.15))
                        addOverlay(style, tint)
                        addOverlay(style, fill)
                        let line = MLNLineStyleLayer(identifier: id + "-line", source: src)
                        line.predicate = NSPredicate(format: "risk == %@", risk)
                        line.lineColor = NSExpression(forConstantValue: color)
                        line.lineWidth = NSExpression(forConstantValue: 1.0)
                        if let dash { line.lineDashPattern = NSExpression(forConstantValue: dash) }
                        line.minimumZoomLevel = 11
                        addOverlay(style, line)
                    }
                }
                flog.notice("[Flood] maplibre zones polygons=\(feats.count)")
            }

            // "Forecast flooding": the inundation map image for the current/forecast level (blue), per library
            let ikey = p.inund.map { "\($0.rid)-\($0.state.source.id)-\($0.state.index)" }.joined(separator: ",")
            if changedKey("inund", ikey) {
                for l in style.layers where l.identifier.hasPrefix("inund-") { style.removeLayer(l) }
                for s in style.sources where s.identifier.hasPrefix("inund-") { style.removeSource(s) }
                var shown = 0
                for (rid, st) in p.inund where st.index >= 0 && st.source.imageBbox.count == 4 {
                    let lvl = st.source.levels[st.index]
                    let key = st.source.kind == "coastal" ? String(Int(lvl)) : String(st.index)
                    guard let file = st.source.images[key], let url = Pack.url(file) else { continue }
                    let b = st.source.imageBbox
                    let quad = MLNCoordinateQuad(topLeft: .init(latitude: b[3], longitude: b[0]), bottomLeft: .init(latitude: b[1], longitude: b[0]),
                                                 bottomRight: .init(latitude: b[1], longitude: b[2]), topRight: .init(latitude: b[3], longitude: b[2]))
                    let id = "inund-\(rid)-\(st.source.id)"
                    let src = MLNImageSource(identifier: id, coordinateQuad: quad, url: url)
                    style.addSource(src)
                    let layer = MLNRasterStyleLayer(identifier: id, source: src)
                    // NOAA forecast water now: the only solid blue on the map (PNG mask, see docs/STYLE.md)
                    layer.rasterOpacity = NSExpression(forConstantValue: 0.8)
                    if let below = style.layer(withIdentifier: "alerts-fill") { style.insertLayer(layer, below: below) } else { addBelowRoute(style, layer) }
                    shown += 1
                }
                flog.notice("[Flood] maplibre forecast flooding layers=\(shown) [\(p.inund.map { "\($0.state.source.id)@\($0.state.levelText)" }.joined(separator: ", "), privacy: .public)]")
            }

            // NWS alert polygons
            if changedKey("alerts", p.national?.fetched ?? "") {
                var feats: [MLNPolygonFeature] = []
                for a in p.national?.alerts ?? [] {
                    for ring in a.rings where ring.count >= 4 {
                        var cs = ring.map { CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0]) }
                        let f = MLNPolygonFeature(coordinates: &cs, count: UInt(cs.count))
                        f.attributes = ["sig": a.sig]
                        feats.append(f)
                    }
                }
                let src = setShape(style, "alerts", MLNShapeCollectionFeature(shapes: feats))
                if style.layer(withIdentifier: "alerts-fill") == nil {
                    let c = NSExpression(format: "MLN_MATCH(sig, 'W', %@, 'Y', %@, %@)", Palette.alert(sig: "W"), Palette.alert(sig: "Y"), Palette.alert(sig: "A"))
                    let fill = MLNFillStyleLayer(identifier: "alerts-fill", source: src)
                    fill.fillColor = c; fill.fillOpacity = NSExpression(forConstantValue: 0.18)
                    fill.maximumZoomLevel = 9   // zoomed in, a red fill over blue AE reads as purple (VE): outline only
                    addOverlay(style, fill)
                    let line = MLNLineStyleLayer(identifier: "alerts-line", source: src)
                    line.lineColor = c; line.lineWidth = NSExpression(forConstantValue: 1.5)
                    addOverlay(style, line)
                }
            }

            // route (cyan), risky parts (orange)
            if p.route?.id != routeId || keys["route"] == nil {
                keys["route"] = "x"
                var shapes: [MLNShape & MLNFeature] = []
                var risky: [MLNShape & MLNFeature] = []
                if let r = p.route {
                    var cs = r.points.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }
                    shapes.append(MLNPolylineFeature(coordinates: &cs, count: UInt(cs.count)))
                    for seg in r.riskySegments where seg.count >= 2 {
                        var c2 = seg.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }
                        risky.append(MLNPolylineFeature(coordinates: &c2, count: UInt(c2.count)))
                    }
                    if p.route?.id != routeId, cs.count >= 2 {
                        let lats = cs.map(\.latitude), lons = cs.map(\.longitude)
                        let b = MLNCoordinateBounds(sw: .init(latitude: lats.min()!, longitude: lons.min()!), ne: .init(latitude: lats.max()!, longitude: lons.max()!))
                        // both ends (start pin + shelter) clear the top buttons and the bottom route card
                        m.setVisibleCoordinateBounds(b, edgePadding: UIEdgeInsets(top: 150, left: 60, bottom: 380, right: 90), animated: true) { [weak self, weak m] in
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { if let m { self?.routeProof(m, "after fit"); self?.offlineCheck(m, reason: "route drawn") } }
                            if let m { flog.notice("[Flood] route fit zoom=\(m.zoomLevel, format: .fixed(precision: 2)) center=\(m.centerCoordinate.latitude, format: .fixed(precision: 4)),\(m.centerCoordinate.longitude, format: .fixed(precision: 4))") }
                        }
                    }
                }
                // the plain shortest path, dashed, for comparison (only when it crosses what the safe route avoids)
                var plainShapes: [MLNShape & MLNFeature] = []
                if let r = p.route, r.showsAlternative {
                    var pc = r.plainPoints.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }
                    let f = MLNPolylineFeature(coordinates: &pc, count: UInt(pc.count))
                    f.attributes = ["label": r.plainUnderwater > 0 ? "Shortest · through flooded streets" : "Shortest · through flood-zone streets"]
                    plainShapes.append(f)
                    if let first = shapes.first as? MLNPolylineFeature {
                        let avoided = max(0, r.plainZone + r.plainUnderwater - r.zoneUsed - r.underwaterUsed)
                        first.attributes = ["label": "Safe route · avoids \(avoided) \(r.plainUnderwater > 0 ? "flooded" : "flood-zone") segment\(avoided == 1 ? "" : "s")"]
                    }
                }
                let ps = setShape(style, "route-plain", MLNShapeCollectionFeature(shapes: plainShapes))
                if style.layer(withIdentifier: "route-plain-line") == nil {
                    let dash = MLNLineStyleLayer(identifier: "route-plain-line", source: ps)
                    dash.lineColor = Self.color(UIColor(red: 1, green: 0.27, blue: 0.27, alpha: 1))
                    dash.lineWidth = NSExpression(forConstantValue: 5.5)
                    dash.lineOpacity = NSExpression(forConstantValue: 1)
                    dash.lineDashPattern = NSExpression(forConstantValue: [1.6, 1.2])
                    // above zones and buildings, below the safe route
                    // just below the cyan line (above its casing, zones, buildings and anything inserted below the route)
                    if let line = style.layer(withIdentifier: "route-line") { style.insertLayer(dash, below: line) } else { style.addLayer(dash) }
                    let pl = MLNSymbolStyleLayer(identifier: "route-plain-label", source: ps)
                    pl.text = NSExpression(forKeyPath: "label"); pl.symbolPlacement = NSExpression(forConstantValue: "line")
                    pl.textFontNames = NSExpression(forConstantValue: ["NotoSans-Medium"]); pl.textFontSize = NSExpression(forConstantValue: 14)
                    pl.textColor = Self.color(UIColor(red: 0.75, green: 0.08, blue: 0.1, alpha: 1)); pl.textHaloColor = Self.color(.white); pl.textHaloWidth = NSExpression(forConstantValue: 2)
                    pl.symbolSpacing = NSExpression(forConstantValue: 300)
                    pl.textAllowsOverlap = NSExpression(forConstantValue: true)
                    style.addLayer(pl)
                }
                let rs = setShape(style, "route", MLNShapeCollectionFeature(shapes: shapes))
                let rk = setShape(style, "route-risky", MLNShapeCollectionFeature(shapes: risky))
                if style.layer(withIdentifier: "route-line") == nil {
                    let casing = MLNLineStyleLayer(identifier: "route-casing", source: rs)
                    casing.lineColor = Self.color(.white); casing.lineWidth = NSExpression(forConstantValue: 13); casing.lineOpacity = NSExpression(forConstantValue: 1)
                    casing.lineCap = NSExpression(forConstantValue: "round"); casing.lineJoin = NSExpression(forConstantValue: "round")
                    style.addLayer(casing)
                    let line = MLNLineStyleLayer(identifier: "route-line", source: rs)
                    line.lineColor = Self.color(UIColor(red: 1, green: 0.353, blue: 0.122, alpha: 1)); line.lineWidth = NSExpression(forConstantValue: 8)
                    line.lineCap = NSExpression(forConstantValue: "round"); line.lineJoin = NSExpression(forConstantValue: "round")
                    style.addLayer(line)
                    let sl = MLNSymbolStyleLayer(identifier: "route-label", source: rs)
                    sl.text = NSExpression(forKeyPath: "label"); sl.symbolPlacement = NSExpression(forConstantValue: "line")
                    sl.textFontNames = NSExpression(forConstantValue: ["NotoSans-Medium"]); sl.textFontSize = NSExpression(forConstantValue: 15)
                    sl.textColor = Self.color(UIColor(red: 0.08, green: 0.13, blue: 0.24, alpha: 1)); sl.textHaloColor = Self.color(.white); sl.textHaloWidth = NSExpression(forConstantValue: 2)
                    sl.symbolSpacing = NSExpression(forConstantValue: 300)
                    sl.textAllowsOverlap = NSExpression(forConstantValue: true)
                    style.addLayer(sl)
                    let rl = MLNLineStyleLayer(identifier: "route-risky", source: rk)
                    rl.lineColor = Self.color(UIColor(red: 1, green: 0.84, blue: 0.04, alpha: 1)); rl.lineWidth = NSExpression(forConstantValue: 8)
                    rl.lineCap = NSExpression(forConstantValue: "round")
                    style.addLayer(rl)
                }
                let isNewRoute = p.route != nil && p.route?.id != routeId
                routeId = p.route?.id
                // a NEW route is always shown, even if the user hid the route layer earlier
                raiseRoute(style, visible: isNewRoute || !p.hiddenLayers.contains("route"))
                if isNewRoute && p.hiddenLayers.contains("route") {
                    DispatchQueue.main.async { LayerPrefs.shared.set("route", visible: true) }
                }
                if let r = p.route { flog.notice("[Flood] maplibre route points=\(r.points.count) risky=\(r.riskySegments.count)") }
            }

            // gauges (pack gauges + national gauges at action+), coloured by flood category
            let gkey = "\(p.gauges.map { $0.lid + "\($0.worst)" }.joined())|\(p.national?.gauges.count ?? 0)"
            if changedKey("gauges", gkey) {
                var feats: [MLNPointFeature] = []
                let local = Set(p.gauges.map(\.lid))
                for g in p.gauges {
                    let f = MLNPointFeature(); f.coordinate = g.coord; f.attributes = ["lid": g.lid, "cat": g.worst.rawValue]; feats.append(f)
                }
                for g in p.national?.gauges ?? [] where !local.contains(g.lid) {
                    let f = MLNPointFeature(); f.coordinate = .init(latitude: g.lat, longitude: g.lon); f.attributes = ["lid": g.lid, "cat": g.category.rawValue]; feats.append(f)
                }
                let src = setShape(style, "gauges", MLNShapeCollectionFeature(shapes: feats))
                if style.layer(withIdentifier: "gauges") == nil {
                    let c = MLNCircleStyleLayer(identifier: "gauges", source: src)
                    c.circleColor = NSExpression(format: "MLN_MATCH(cat, 'major', %@, 'moderate', %@, 'minor', %@, 'action', %@, 'no_flooding', %@, %@)",
                                                 Palette.category(.major), Palette.category(.moderate), Palette.category(.minor), Palette.category(.action), Palette.category(.none), Palette.category(.unknown))
                    c.circleRadius = NSExpression(forConstantValue: 7)
                    c.circleStrokeColor = Self.color(.white); c.circleStrokeWidth = NSExpression(forConstantValue: 1.5)
                    style.addLayer(c)
                }
            }

            // shelters: green open, grey designated, orange ring when in a flood zone
            let skey = "\(p.shelters.count)|\(p.shelters.filter(\.open).count)|\(p.shelters.filter(\.inFloodZone).count)"
            if changedKey("shelters", skey) {
                let feats: [MLNPointFeature] = p.shelters.map { s in
                    let f = MLNPointFeature(); f.coordinate = s.coord
                    f.attributes = ["sid": s.id, "open": s.open ? 1 : 0, "zone": s.inFloodZone ? 1 : 0]
                    return f
                }
                let src = setShape(style, "shelters", MLNShapeCollectionFeature(shapes: feats))
                if style.layer(withIdentifier: "shelters") == nil {
                    let open = MLNCircleStyleLayer(identifier: "shelters-open", source: src)
                    open.predicate = NSPredicate(format: "open == 1")
                    open.circleColor = Self.color(UIColor(red: 0.1, green: 0.75, blue: 0.35, alpha: 1))
                    open.circleRadius = NSExpression(forConstantValue: 8)
                    open.circleStrokeColor = NSExpression(format: "MLN_MATCH(zone, 1, %@, %@)", UIColor.orange, UIColor.white)
                    open.circleStrokeWidth = NSExpression(forConstantValue: 2)
                    style.addLayer(open)
                    let c = MLNCircleStyleLayer(identifier: "shelters", source: src)
                    c.predicate = NSPredicate(format: "open == 0")
                    c.circleColor = NSExpression(format: "MLN_MATCH(open, 1, %@, %@)", UIColor(red: 0.1, green: 0.75, blue: 0.35, alpha: 1), UIColor(white: 0.55, alpha: 1))
                    c.circleRadius = NSExpression(forConstantValue: 6)
                    c.circleStrokeColor = NSExpression(format: "MLN_MATCH(zone, 1, %@, %@)", UIColor.orange, UIColor.white)
                    c.circleStrokeWidth = NSExpression(format: "MLN_MATCH(zone, 1, 3, 1)")
                    c.minimumZoomLevel = 13   // designated (not open) sites only when zoomed in: no clutter at z11
                    style.addLayer(c)
                }
            }

            // the spot (person pin)
            let dest = p.route.map { CLLocationCoordinate2D(latitude: $0.to.y, longitude: $0.to.x) }
            if let s = p.spot, changedKey("spot", "\(s.latitude),\(s.longitude)|\(dest?.latitude ?? 0),\(dest?.longitude ?? 0)") {
                let f = MLNPointFeature(); f.coordinate = s
                var pins: [MLNShape & MLNFeature] = [f]
                if let d = dest { let e = MLNPointFeature(); e.coordinate = d; pins.append(e) }   // route destination pin
                let src = setShape(style, "spot", MLNShapeCollectionFeature(shapes: pins))
                if style.layer(withIdentifier: "spot") == nil {
                    let c = MLNCircleStyleLayer(identifier: "spot", source: src)
                    c.circleColor = Self.color(.white); c.circleRadius = NSExpression(forConstantValue: 9)
                    c.circleStrokeColor = Self.color(.black); c.circleStrokeWidth = NSExpression(forConstantValue: 3)
                    style.addLayer(c)
                }
            }

            // camera: follow spot changes and the scope button
            if let s = p.spot {
                let moved = lastSpot.map { Geo.dist($0, s) > 1 } ?? false
                if (moved || recenter != p.recenterToken) && p.route == nil {
                    m.setCenter(s, zoomLevel: max(m.zoomLevel, 14), animated: true)
                }
                lastSpot = s; recenter = p.recenterToken
            }
            // layer toggles (display only)
            let vkey = "\(p.hiddenLayers.sorted())|\(style.layers.count)"
            if changedKey("vis", vkey) {
                let h = p.hiddenLayers
                func show(_ id: String, _ on: Bool) { style.layer(withIdentifier: id)?.isVisible = on }
                for l in style.layers where l.identifier.hasPrefix("inund-") { l.isVisible = !h.contains("forecast") }
                let sigs = [("W", "alerts.warning"), ("Y", "alerts.advisory"), ("A", "alerts.watch")].filter { !h.contains($0.1) }.map(\.0)
                for id in ["alerts-fill", "alerts-line"] {
                    if let l = style.layer(withIdentifier: id) as? MLNVectorStyleLayer {
                        l.isVisible = !h.contains("alerts") && !sigs.isEmpty
                        l.predicate = NSPredicate(format: "sig IN %@", sigs)
                    }
                }
                show("gauges", !h.contains("gauges"))
                for (key, ids) in [("fema.ae", ["zones-ae", "zones-ae-line"]), ("fema.ve", ["zones-ve", "zones-ve-line"]),
                                   ("fema.floodway", ["zones-fw", "zones-fw-line"]), ("fema.x02", ["zones-fill", "zones-fill-line"])] {
                    for id in ids { show(id, !h.contains(key)) }
                }
                let anyFema = ["fema.ae", "fema.ve", "fema.floodway", "fema.x02"].contains { !h.contains($0) }
                for z in [11, 12, 13, 14] { show("fema\(z)", anyFema) }
                for id in ["shelters", "shelters-open"] { show(id, !h.contains("shelters")) }
                for id in ["route-casing", "route-line", "route-risky", "route-label", "route-plain-line", "route-plain-label"] { show(id, !h.contains("route")) }
            }
            if When.ms(since: t0) > 30 { flog.notice("[Flood] maplibre overlays synced in \(When.ms(since: t0)) ms") }
            changed = Date()
        }

        static func polygon(_ rings: [[Pt]]) -> MLNPolygonFeature? {
            guard let outer = rings.first, outer.count >= 3 else { return nil }
            let holes: [MLNPolygon] = rings.dropFirst().compactMap { r in
                var cs = r.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }
                return cs.count >= 3 ? MLNPolygon(coordinates: &cs, count: UInt(cs.count)) : nil
            }
            var cs = outer.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) }
            return MLNPolygonFeature(coordinates: &cs, count: UInt(cs.count), interiorPolygons: holes)
        }

        // MARK: logs, zoom, gestures

        /// A pan or pinch by the user dismisses the search keyboard (MLNMapViewDelegate regionWillChangeWithReason).
        func mapView(_ mapView: MLNMapView, regionWillChangeWith reason: MLNCameraChangeReason, animated: Bool) {
            guard reason.contains(.gesturePan) || reason.contains(.gesturePinch) else { return }
            DispatchQueue.main.async { MapUI.shared.dismissKeyboard += 1 }
        }

        func mapView(_ mapView: MLNMapView, regionDidChangeAnimated animated: Bool) {
            changed = Date()
            MapCamera.shared.followZoom(mapView)   // pitch follows zoom, also after a manual pinch
            let z = mapView.zoomLevel, cb = parent.onZoom
            DispatchQueue.main.async { cb(z) }
        }

        func mapViewDidFinishRenderingMap(_ mapView: MLNMapView, fullyRendered: Bool) {
            let src = Basemap.sourceLabel(center: mapView.centerCoordinate, zoom: mapView.zoomLevel)
            let overlayIds: Set<String> = ["zones-fill", "alerts-fill", "route-line", "route-risky", "gauges", "shelters", "spot"]
            let drawn = mapView.visibleFeatures(in: mapView.bounds, styleLayerIdentifiers: overlayIds).count
            let base = mapView.visibleFeatures(in: mapView.bounds, styleLayerIdentifiers: Set(mapView.style?.layers.map(\.identifier).filter { $0.contains("roads") || $0.contains("water") } ?? [])).count
            flog.notice("[Flood] basemap source=\(src, privacy: .public) zoom=\(mapView.zoomLevel, format: .fixed(precision: 1)) features=\(base) fully=\(fullyRendered) ms=\(When.ms(since: self.changed))")
            _ = drawn
            offlineCheck(mapView, reason: "render")
        }

        func offlineCheck(_ mapView: MLNMapView, reason: String) {
            let overlayIds: Set<String> = ["zones-fill", "zones-ae", "zones-ve", "zones-fw", "alerts-fill", "alerts-line", "route-line", "route-risky", "gauges", "shelters", "shelters-open", "spot"]
            let drawn = mapView.visibleFeatures(in: mapView.bounds, styleLayerIdentifiers: overlayIds).count
            // the route polyline can span the whole view: query the layer itself plus its source shape
            let routeDrawn = mapView.visibleFeatures(in: mapView.bounds, styleLayerIdentifiers: ["route-line", "route-casing", "route-risky"]).count
            let routeVisible = mapView.style?.layer(withIdentifier: "route-line")?.isVisible ?? false
            flog.notice("[Flood] offline map check (\(reason, privacy: .public)): overlays drawn=\(drawn) route_features=\(routeDrawn) route_layer_visible=\(routeVisible) route_points=\(self.parent.route?.points.count ?? 0) online=\(Store.shared.online)")
        }

        @objc func tap(_ g: UITapGestureRecognizer) {
            // Only a real tap on a drawn shelter/gauge opens a sheet: ended state, map loaded, after launch settles.
            // a map tap also closes the legend pane (no full-screen overlay, so panning is never blocked)
            if g.state == .ended { DispatchQueue.main.async { MapUI.shared.setLegend(false, why: "map tap") } }
            guard g.state == .ended, styleReady, Date().timeIntervalSince(started) > 2, let m = g.view as? MLNMapView else { return }
            let pt = g.location(in: m)
            let box = CGRect(x: pt.x - 12, y: pt.y - 12, width: 24, height: 24)
            let feats = m.visibleFeatures(in: box, styleLayerIdentifiers: ["shelters", "shelters-open", "gauges"])
            for f in feats {
                if let sid = (f.attribute(forKey: "sid") as? NSNumber)?.intValue, let s = parent.shelters.first(where: { $0.id == sid }) {
                    flog.notice("[Flood] shelter sheet open reason=tap shelter=\(s.title, privacy: .public) zoom=\(m.zoomLevel, format: .fixed(precision: 1))")
                    parent.onSelectShelter(s); return
                }
                if let lid = f.attribute(forKey: "lid") as? String, let gg = parent.gauges.first(where: { $0.lid == lid }) {
                    flog.notice("[Flood] gauge sheet open reason=tap gauge=\(lid, privacy: .public)")
                    parent.onSelectGauge(gg); return
                }
            }
        }

        @objc func longPress(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began, let m = g.view as? MLNMapView else { return }
            let c = m.convert(g.location(in: m), toCoordinateFrom: m)
            flog.notice("[Flood] map long-press pin \(c.latitude, format: .fixed(precision: 5)),\(c.longitude, format: .fixed(precision: 5))")
            parent.onLongPress(c)
        }
    }
}


/// Map layer visibility (display only: routing and shelter ranking never read this). docs/STYLE.md layer ids.
@MainActor
@Observable
final class LayerPrefs {
    static let shared = LayerPrefs()
    static let all: [(id: String, label: String)] = [
        ("forecast", "NOAA forecast water"), ("alerts", "NWS alerts"), ("alerts.warning", "Warnings"), ("alerts.advisory", "Advisories"),
        ("alerts.watch", "Watches"), ("gauges", "Gauges"), ("fema.ae", "FEMA 1% (A/AE)"), ("fema.ve", "FEMA VE coastal"),
        ("fema.floodway", "FEMA floodway"), ("fema.x02", "FEMA 0.2% (500-yr)"), ("shelters", "Shelters"), ("route", "Route")]
    private(set) var hidden: Set<String>

    init() {
        let env = ProcessInfo.processInfo.environment
        // demo/test runs start with every layer on unless a flag says otherwise (no leftovers from earlier runs)
        let demo = env.keys.contains(where: { $0.hasPrefix("FLOOD_DEMO_") })
        var h = demo ? Set<String>() : Set(UserDefaults.standard.stringArray(forKey: "hiddenLayers") ?? [])
        if let flag = ProcessInfo.processInfo.environment["FLOOD_DEMO_HIDE"], !flag.isEmpty {
            h = Set(flag.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            flog.notice("[Flood] layers hidden by FLOOD_DEMO_HIDE: \(h.sorted().joined(separator: ","), privacy: .public)")
        }
        hidden = h
        // FLOOD_DEMO_TOGGLE="gauges=off,fema.ae=off": set and persist as if tapped (Mac test A8)
        if let flag = ProcessInfo.processInfo.environment["FLOOD_DEMO_TOGGLE"], !flag.isEmpty {
            for part in flag.split(separator: ",") {
                let kv = part.split(separator: "=").map { $0.trimmingCharacters(in: .whitespaces) }
                guard kv.count == 2 else { continue }
                set(kv[0], visible: kv[1].lowercased() == "on" || kv[1] == "1" || kv[1].lowercased() == "true")
            }
        }
    }

    func isOn(_ id: String) -> Bool { !hidden.contains(id) }

    func toggle(_ id: String) { set(id, visible: hidden.contains(id)) }

    func set(_ id: String, visible: Bool) {
        if visible { hidden.remove(id) } else { hidden.insert(id) }
        UserDefaults.standard.set(Array(hidden), forKey: "hiddenLayers")
        flog.notice("[Flood] layer \(id, privacy: .public) visible=\(visible)")
    }

    /// Hide layers for one demo scene without saving (display only).
    func setTemporarily(_ id: String, visible: Bool) {
        if visible { hidden.remove(id) } else { hidden.insert(id) }
        flog.notice("[Flood] layer \(id, privacy: .public) visible=\(visible) (temporary, not saved)")
    }

    func showAll() {
        for id in hidden { flog.notice("[Flood] layer \(id, privacy: .public) visible=true") }
        hidden = []
        UserDefaults.standard.set([String](), forKey: "hiddenLayers")
    }
}
