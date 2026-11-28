import Foundation
import CoreLocation
import UIKit

/// Recorded-shot camera tours (MapLibre map only): flood zone close-ups, city flyovers, a fly-along of the safe
/// route. Every caption is built at run time from the pack data under the camera, never typed in.
@MainActor
enum Tour {
    struct Stop: Sendable {
        let id: String
        let place: String
        let p: Pt
        let heading: Double
        let forecastRid: String?    // this stop shows NOAA forecast water for that county library
    }

    /// Stops chosen from the pack data (tools: zones_*.json polygons, inund_c34017 edges), 2026-11-27:
    /// Hoboken AE (BFE 9), Hudson waterfront (streets under at 1 ft above MHHW, 92 edges), Ocean City VE (BFE 11),
    /// Eastwick X 0.2% shaded, Cobbs Creek AE FLOODWAY. The zone at each centre is re-checked on the phone and logged.
    static let zoneStops: [Stop] = [
        Stop(id: "hoboken-ae", place: "Hoboken, NJ", p: Pt(x: -74.03597, y: 40.744985), heading: 20, forecastRid: nil),
        Stop(id: "hudson-forecast", place: "Hoboken waterfront, Hudson River", p: Pt(x: -74.025839, y: 40.740048), heading: 70, forecastRid: "c34017"),
        Stop(id: "oceancity-ve", place: "Ocean City, NJ", p: Pt(x: -74.616958, y: 39.27667), heading: 120, forecastRid: nil),
        Stop(id: "eastwick-x02", place: "Eastwick, Philadelphia", p: Pt(x: -75.234979, y: 39.91004), heading: 200, forecastRid: nil),
        Stop(id: "cobbs-floodway", place: "Cobbs Creek, Philadelphia", p: Pt(x: -75.249961, y: 39.947105), heading: 330, forecastRid: nil),
    ]

    static func coord(_ p: Pt) -> CLLocationCoordinate2D { .init(latitude: p.y, longitude: p.x) }

    /// Wait until the MapLibre map exists and every bundled region's zones are loaded (max ~6 s).
    static func ready(_ store: Store) async {
        store.loadAllRegions()
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 6 {
            if MapCamera.shared.view != nil, store.regions.allSatisfy({ store.regionData[$0.id] != nil }) { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        try? await Task.sleep(for: .seconds(1))   // style + overlays
    }

    /// "FEMA zone AE · 1% chance a year · base flood elevation 9 ft" from the zone polygon under the point.
    static func zoneCaption(_ p: Pt, store: Store) -> String {
        guard let z = store.zoneAt(p) else { return "No zone data here" }
        let lines = store.regions.first { $0.contains(lon: p.x, lat: p.y) }.flatMap { store.regionData[$0.id]?.bfe } ?? []
        var parts: [String]
        switch z.risk {
        case .floodway: parts = ["Floodway", "1% a year"]
        case .high_coastal: parts = ["Zone \(z.zone)", "coastal waves"]
        case .high: parts = ["Zone \(z.zone)", "1% a year"]
        case .moderate: parts = ["Zone X", "0.2% a year"]
        case .minimal: parts = ["Zone X", "minimal"]
        case .undetermined: parts = ["Zone D", "not studied"]
        case .water: parts = ["Open water"]
        }
        if let b = Flood.bfe(at: p, zone: z, lines: lines) { parts.append(String(format: "BFE %.0f ft", b.ft)) }
        return parts.joined(separator: " · ")
    }

    // MARK: FLOOD_DEMO_ZONES=1

    static func zones(_ store: Store, only: [String] = [], hold: Double = 3.5, flySeconds: Double = 2.5) async {
        await ready(store)
        let stops = only.isEmpty ? zoneStops : zoneStops.filter { only.contains($0.id) }
        flog.notice("[Flood] zone tour start stops=\(stops.map(\.id).joined(separator: ","), privacy: .public) hold=\(hold, format: .fixed(precision: 1)) s")
        for (i, s) in stops.enumerated() {
            let c = coord(s.p)
            let far = MapCamera.shared.center.map { MapCamera.meters($0, c) > 8000 } ?? true
            DemoPrompt.shared.caption = nil
            await MapCamera.shared.keyframe(c, zoom: 15.5, pitch: 50, heading: s.heading, seconds: far ? flySeconds + 1.5 : flySeconds, fly: far, label: "zone \(s.id)")
            var cap = "\(s.place)\n\(zoneCaption(s.p, store: store))"
            if let rid = s.forecastRid {
                let st = Router.shared.inundStates().first { $0.rid == rid && $0.state.source.kind == "coastal" }?.state
                if let st, st.index >= 0 {
                    cap = "\(s.place)\nNOAA forecast · \(st.levelText)"
                } else if let st, let lvl = st.source.levels.first {
                    Router.shared.inundPreview[rid] = 0
                    cap = "\(s.place)\nWhat-if \(Int(lvl)) ft · not forecast"
                }
            }
            let z = store.zoneAt(s.p)
            flog.notice("[Flood] zone stop \(i + 1)/\(stops.count) \(s.id, privacy: .public) zone=\(z?.zone ?? "none", privacy: .public) sub=\(z?.subtype ?? "", privacy: .public) risk=\(z?.risk.rawValue ?? "none", privacy: .public) bfe=\(z?.bfe ?? -1, format: .fixed(precision: 0)) caption=\(cap.replacingOccurrences(of: "\n", with: " | "), privacy: .public)")
            DemoPrompt.shared.caption = cap
            try? await Task.sleep(for: .seconds(hold))
            if let rid = s.forecastRid { Router.shared.inundPreview[rid] = nil }
        }
        DemoPrompt.shared.caption = nil
        MapCamera.shared.holdPitchUntil = Date().addingTimeInterval(3)
        flog.notice("[Flood] zone tour end")
    }

    // MARK: FLOOD_DEMO_FLYOVER=philly | hoboken

    struct Key { let name: String; let lat, lon, zoom: Double; let pitch: CGFloat; let heading: Double; let seconds: Double }

    /// 12-15 s keyframe paths at pitch 55-60 and z15+ (3D buildings draw from z15). First segment eases in,
    /// the middle ones are linear (no stop at each keyframe), the last eases out.
    static let flyovers: [String: (title: String, rid: String, keys: [Key])] = [
        "philly": ("Philadelphia: Center City, the Schuylkill, Eastwick and Cobbs Creek", "c42101", [
            Key(name: "Center City (City Hall)", lat: 39.9526, lon: -75.1635, zoom: 15.4, pitch: 58, heading: 250, seconds: 0),
            Key(name: "Schuylkill at 30th Street", lat: 39.9540, lon: -75.1815, zoom: 15.4, pitch: 58, heading: 225, seconds: 2.5),
            Key(name: "Schuylkill at Grays Ferry", lat: 39.9425, lon: -75.1985, zoom: 15.3, pitch: 58, heading: 215, seconds: 2.5),
            Key(name: "Bartram's Garden", lat: 39.9318, lon: -75.2120, zoom: 15.3, pitch: 58, heading: 225, seconds: 2.5),
            Key(name: "Eastwick", lat: 39.9150, lon: -75.2350, zoom: 15.2, pitch: 60, heading: 260, seconds: 2.5),
            Key(name: "Cobbs Creek", lat: 39.9240, lon: -75.2490, zoom: 15.5, pitch: 60, heading: 310, seconds: 3.0),
        ]),
        "hoboken": ("Hoboken, Jersey City and the Hudson", "c34017", [
            Key(name: "Hoboken, Washington St", lat: 40.7445, lon: -74.0290, zoom: 15.4, pitch: 58, heading: 195, seconds: 0),
            Key(name: "Hoboken Terminal", lat: 40.7350, lon: -74.0285, zoom: 15.4, pitch: 58, heading: 195, seconds: 2.5),
            Key(name: "Newport, Jersey City", lat: 40.7270, lon: -74.0335, zoom: 15.3, pitch: 58, heading: 185, seconds: 2.5),
            Key(name: "Exchange Place", lat: 40.7160, lon: -74.0330, zoom: 15.3, pitch: 58, heading: 150, seconds: 2.5),
            Key(name: "Liberty State Park", lat: 40.7060, lon: -74.0390, zoom: 15.1, pitch: 60, heading: 70, seconds: 2.5),
            Key(name: "The Hudson, looking north to Hoboken", lat: 40.7230, lon: -74.0200, zoom: 15.0, pitch: 60, heading: 10, seconds: 3.0),
        ]),
    ]

    static func flyover(_ name: String, store: Store) async {
        guard let f = flyovers[name.lowercased()] else { flog.error("[Flood] flyover \(name, privacy: .public) unknown; have \(flyovers.keys.sorted().joined(separator: ","), privacy: .public)"); return }
        await ready(store)
        // Forecast water on: today's NOAA forecast if it draws any, else the 1 ft what-if, labelled as such.
        let st = Router.shared.inundStates().first { $0.rid == f.rid && $0.state.source.kind == "coastal" }?.state
        var water = ""
        if let st, st.index >= 0 { water = "Blue: NOAA forecast" }
        else if let st, let lvl = st.source.levels.first { Router.shared.inundPreview[f.rid] = 0; water = "Blue: what-if \(Int(lvl)) ft, not forecast" }
        let first = f.keys[0]
        await MapCamera.shared.keyframe(.init(latitude: first.lat, longitude: first.lon), zoom: first.zoom, pitch: first.pitch, heading: first.heading,
                                        seconds: 2.5, fly: true, label: "flyover \(name) start")
        let t0 = Date()
        flog.notice("[Flood] flyover \(name, privacy: .public) start keys=\(f.keys.count) seconds=\(f.keys.map(\.seconds).reduce(0, +), format: .fixed(precision: 1)) water=\(water, privacy: .public)")
        for (i, k) in f.keys.enumerated() where i > 0 {
            DemoPrompt.shared.caption = water.isEmpty ? k.name : "\(k.name)\n\(water)"
            let timing: CAMediaTimingFunctionName = i == 1 ? .easeIn : (i == f.keys.count - 1 ? .easeOut : .linear)
            await MapCamera.shared.keyframe(.init(latitude: k.lat, longitude: k.lon), zoom: k.zoom, pitch: k.pitch, heading: k.heading,
                                            seconds: k.seconds, timing: timing, label: "flyover \(name) \(i)/\(f.keys.count - 1) \(k.name)")
        }
        flog.notice("[Flood] flyover \(name, privacy: .public) done in \(When.ms(since: t0)) ms")
        try? await Task.sleep(for: .seconds(1.5))
        DemoPrompt.shared.caption = nil
        Router.shared.inundPreview[f.rid] = nil
        MapCamera.shared.holdPitchUntil = Date().addingTimeInterval(3)
    }

    // MARK: fly-along of the safe route

    /// Points every `n` along a polyline (by distance).
    static func resample(_ pts: [Pt], n: Int) -> [Pt] {
        guard pts.count >= 2, n >= 2 else { return pts }
        var cum: [Double] = [0]
        for i in 1..<pts.count { cum.append(cum[i - 1] + Geo.dist(pts[i - 1], pts[i])) }
        let total = cum.last ?? 0
        guard total > 0 else { return [pts[0], pts[pts.count - 1]] }
        var out: [Pt] = []
        var j = 0
        for s in 0..<n {
            let d = total * Double(s) / Double(n - 1)
            while j < pts.count - 2 && cum[j + 1] < d { j += 1 }
            let seg = cum[j + 1] - cum[j]
            let t = seg > 0 ? (d - cum[j]) / seg : 0
            out.append(Pt(x: pts[j].x + (pts[j + 1].x - pts[j].x) * t, y: pts[j].y + (pts[j + 1].y - pts[j].y) * t))
        }
        return out
    }

    static func heading(_ a: Pt, _ b: Pt) -> Double {
        let k = cos(a.y * .pi / 180)
        return atan2((b.x - a.x) * k, b.y - a.y) * 180 / .pi
    }

    /// The camera rides the safe (cyan) route at pitch 50, looking ahead, then the caller shows the overview.
    static func followRoute(_ r: RouteResult, seconds: Double = 14) async {
        guard r.points.count >= 2 else { return }
        let n = max(8, min(24, Int(seconds)))
        let s = resample(r.points, n: n)
        // look-ahead heading (two samples ahead), smoothed, unwrapped so the camera never spins the long way
        let raw: [Double] = s.indices.map { i in heading(s[min(i, s.count - 2)], s[min(i + 2, s.count - 1)]) }
        var h: [Double] = raw.indices.map { i in
            let w = [raw[max(0, i - 1)], raw[i], raw[min(raw.count - 1, i + 1)]]
            let x = w.map { sin($0 * .pi / 180) }.reduce(0, +), y = w.map { cos($0 * .pi / 180) }.reduce(0, +)
            return atan2(x, y) * 180 / .pi
        }
        for i in 1..<h.count {
            while h[i] - h[i - 1] > 180 { h[i] -= 360 }
            while h[i] - h[i - 1] < -180 { h[i] += 360 }
        }
        let zoom = r.meters > 8000 ? 15.0 : 15.5
        let per = seconds / Double(n - 1)
        let t0 = Date()
        flog.notice("[Flood] follow route start mi=\(r.meters / 1609.344, format: .fixed(precision: 2)) keys=\(n) seconds=\(seconds, format: .fixed(precision: 1)) zoom=\(zoom, format: .fixed(precision: 1))")
        await MapCamera.shared.keyframe(coord(s[0]), zoom: zoom, pitch: 50, heading: h[0], seconds: 2.0, fly: true, label: "follow start")
        for i in 1..<n {
            let timing: CAMediaTimingFunctionName = i == 1 ? .easeIn : (i == n - 1 ? .easeOut : .linear)
            await MapCamera.shared.keyframe(coord(s[i]), zoom: zoom, pitch: 50, heading: h[i], seconds: per, timing: timing, label: "follow \(i)/\(n - 1)")
        }
        flog.notice("[Flood] follow route done in \(When.ms(since: t0)) ms")
    }
}

// MARK: - Demo shots built on the tours

extension Demo {
    static var zonesShot: Bool { env["FLOOD_DEMO_ZONES"] == "1" }
    static var zoneStopIds: [String] { (env["FLOOD_DEMO_ZONE_STOPS"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    static var flyoverName: String? { env["FLOOD_DEMO_FLYOVER"].flatMap { $0.isEmpty ? nil : $0.lowercased() } }
    static var offlineStory: Bool { env["FLOOD_DEMO_OFFLINE_STORY"] == "1" }
    /// FLOOD_DEMO_ROUTE_SHOT=1: just the safety route: fly-along, both lines, Google hand-off (online).
    static var routeShot: Bool { env["FLOOD_DEMO_ROUTE_SHOT"] == "1" }

    /// The non-script shots. Returns true when one ran.
    @MainActor static func shots(store: Store, tab setTab: @escaping (Int) -> Void) async -> Bool {
        guard zonesShot || flyoverName != nil || offlineStory || routeShot || layersShot != nil else { return false }
        UserDefaults.standard.set("osm", forKey: "mapEngine")
        let t = sceneSeconds
        let start = Date()
        defer { flog.notice("[Flood] shot end total=\(Date().timeIntervalSince(start), format: .fixed(precision: 1)) s") }
        if offlineStory { await offlineStoryShot(store: store, tab: setTab); return true }
        if layersShot != nil { await layersNYC(store: store, tab: setTab); return true }
        setTab(0)
        if zonesShot { scene(1, "zones"); await Tour.zones(store, only: zoneStopIds, hold: t["zonehold"] ?? 3.5) }
        if let f = flyoverName { scene(2, "flyover-\(f)"); await Tour.flyover(f, store: store) }
        if routeShot {
            scene(3, "route")
            await Tour.ready(store)
            if let r = await routePair(store) {
                await Tour.followRoute(r, seconds: t["follow"] ?? 14)
                MapCamera.shared.tiltRoute(r)
                try? await Task.sleep(for: .seconds(t["overview"] ?? 6))
                // Google step: always logged (also when offline or when no URL), right after follow + overview
                scene(4, "google")
                let url = Router.shared.current?.googleURL
                var opened = false
                if store.online, let url { opened = await UIApplication.shared.open(url) }
                flog.notice("[Flood] scene google url=\(url?.absoluteString ?? "none", privacy: .public) opened=\(opened) online=\(store.online)")
                try? await Task.sleep(for: .seconds(t["google"] ?? 12))
            } else {
                flog.error("[Flood] scene route: no route, google step skipped")
            }
        }
        return true
    }

    /// The safety pair's route (FLOOD_DEMO_SAFETY_PAIR, default cobbs), computed on the phone.
    @MainActor static func routePair(_ store: Store, pair: Pair? = nil) async -> RouteResult? {
        guard let sp = pair ?? safetyPair ?? Demo.pair(named: "cobbs") else { return nil }
        store.pinName = sp.name
        store.spot = .pinned(.init(latitude: sp.from.y, longitude: sp.from.x))
        LayerPrefs.shared.setTemporarily("alerts", visible: false)
        try? await Task.sleep(for: .seconds(1))
        let t0 = Date()
        var found: SearchItem?
        if let tp = sp.toPt { found = SearchItem(name: sp.to, kind: "shelter", p: tp) } else { found = await Router.shared.resolve(sp.to) }
        guard let dest = found else { flog.error("[Flood] safety pair destination '\(sp.to, privacy: .public)' not found"); return nil }
        let r = await Router.shared.route(from: sp.from, fromName: sp.name, to: dest.p, toName: dest.name, mode: .drive, originText: sp.originText, destText: sp.destText)
        if let r { flog.notice("[Flood] pair route \(r.toName, privacy: .public) online=\(store.online) mi=\(r.meters / 1609.344, format: .fixed(precision: 2)) shortest_mi=\(r.plainMeters / 1609.344, format: .fixed(precision: 2)) zone_shortest=\(r.plainZone) zone_safe=\(r.zoneUsed) ms=\(When.ms(since: t0))") }
        try? await Task.sleep(for: .seconds(1))
        return r
    }

    /// Small non-blocking strip until the phone is really offline (max 60 s). True when offline.
    @MainActor static func waitOffline(max limit: Double = 60) async -> Bool {
        flog.notice("[Flood] scene airplane cue epoch=\(Date().timeIntervalSince1970, format: .fixed(precision: 2)): toggle Airplane Mode now")
        let cue = Date()
        while Store.shared.online && Date().timeIntervalSince(cue) < limit {
            DemoPrompt.shared.strip = "✈️ Turn on Airplane Mode · \(Int(limit) - Int(Date().timeIntervalSince(cue))) s"
            try? await Task.sleep(for: .milliseconds(250))
        }
        if Store.shared.online {
            flog.notice("[Flood] airplane: still online after \(limit, format: .fixed(precision: 0)) s")
            DemoPrompt.shared.strip = "⚠️ Still online"
            return false
        }
        flog.notice("[Flood] airplane: offline detected after \(Date().timeIntervalSince(cue), format: .fixed(precision: 1)) s")
        DemoPrompt.shared.strip = nil
        DemoPrompt.shared.offlineTag = true
        return true
    }

    /// The offline half, back to back with no pauses: zone close-ups, what is saved, the route, the depth, Ask.
    @MainActor static func offlineHalf(store: Store, tab setTab: (Int) -> Void, savedFirst: Bool, firstScene: Int) async {
        let t = sceneSeconds
        var n = firstScene
        func saved() async {
            scene(n, "offline-saved"); n += 1
            DemoPrompt.shared.showSaved = true
            try? await Task.sleep(for: .seconds(t["saved"] ?? 6))
            DemoPrompt.shared.showSaved = false
            try? await Task.sleep(for: .milliseconds(600))
        }
        if savedFirst { await saved() }
        scene(n, "offline-zones"); n += 1; setTab(0)
        let stops = zoneStopIds.isEmpty ? ["hoboken-ae", "hudson-forecast", "cobbs-floodway"] : zoneStopIds
        await Tour.zones(store, only: stops, hold: t["zonehold"] ?? 3.0, flySeconds: 2.0)
        if !savedFirst { await saved() }
        scene(n, "offline-route"); n += 1; setTab(0)
        if let r = await routePair(store) {        // computed again now, on the phone, with no network
            if r.meters > 4800 { await Tour.followRoute(r, seconds: t["follow"] ?? 10) }
            MapCamera.shared.tiltRoute(r)
        }
        try? await Task.sleep(for: .seconds(t["route"] ?? 6))
        LayerPrefs.shared.setTemporarily("alerts", visible: true)
        scene(n, "offline-depth"); n += 1
        if let p = store.presets.first(where: { $0.id == "hoboken" }) { store.spot = .preset(p) }
        setTab(1); try? await Task.sleep(for: .seconds(t["here"] ?? 6))
        scene(n, "ask-device"); setTab(2)
        await AskModel.shared.ask("How deep could it get here?", store: store, mode: .auto, speak: speak)
        try? await Task.sleep(for: .seconds(t["ask"] ?? 15))
        DemoPrompt.shared.offlineTag = false
        if !Store.shared.online { DemoPrompt.shared.strip = "✅ Done" }
    }

    /// FLOOD_DEMO_OFFLINE_STORY=1: what is saved (online, with a real pack install), Airplane Mode, the same
    /// screen offline, then map, zones, route and on-device Ask.
    @MainActor static func offlineStoryShot(store: Store, tab setTab: (Int) -> Void) async {
        let t = sceneSeconds
        if let p = store.presets.first(where: { $0.id == "hoboken" }) { store.spot = .preset(p) }
        try? await Task.sleep(for: .seconds(3))
        scene(1, "saved-online"); setTab(3)
        DemoPrompt.shared.showSaved = true
        try? await Task.sleep(for: .seconds(2.5))
        let fips = store.point.flatMap { Counties.at($0)?.fips } ?? "34017"
        let ok = await PackManager.shared.ensure(fips, reason: "offline story", reinstall: true)
        flog.notice("[Flood] offline story pack \(fips, privacy: .public) ok=\(ok) note=\(PackManager.shared.lastNote, privacy: .public)")
        try? await Task.sleep(for: .seconds(t["saved"] ?? 6))
        DemoPrompt.shared.showSaved = false
        try? await Task.sleep(for: .milliseconds(600))
        scene(2, "airplane"); setTab(0)
        _ = await waitOffline()
        await offlineHalf(store: store, tab: setTab, savedFirst: true, firstScene: 3)
    }
}

// MARK: - FLOOD_DEMO_LAYERS=1 (or nyc): every map layer, one at a time, each where it has data on the phone

extension Demo {
    static var layersShot: String? { env["FLOOD_DEMO_LAYERS"].flatMap { $0.isEmpty ? nil : $0.lowercased() } }

    struct LayerStep {
        let ids: [String]
        let lat, lon, zoom: Double
        let pitch: CGFloat
        let heading: Double
    }

    /// Densest spot of a point set: the point with the most others within `km`, centred on the mean of that group.
    static func densest(_ pts: [Pt], km: Double) -> (c: Pt, n: Int)? {
        guard !pts.isEmpty else { return nil }
        func d(_ a: Pt, _ b: Pt) -> Double {
            let dy = (a.y - b.y) * 111.0, dx = (a.x - b.x) * 111.0 * cos(a.y * .pi / 180)
            return (dx * dx + dy * dy).squareRoot()
        }
        var best: [Pt] = []
        for p in pts { let g = pts.filter { d(p, $0) <= km }; if g.count > best.count { best = g } }
        let c = Pt(x: best.map(\.x).reduce(0, +) / Double(best.count), y: best.map(\.y).reduce(0, +) / Double(best.count))
        return (c, best.count)
    }

    /// Owner, watching the Manhattan version: the layers were shown "where there were none of those layers active".
    /// Now each layer flies to a place where it has visible features in the data on the phone:
    /// forecast water -> Hoboken waterfront (c34017 library), AE -> Hoboken, VE -> Ocean City beachfront,
    /// floodway -> Cobbs Creek, 0.2% -> Eastwick (Tour.zoneStops, checked against the packs 2026-11-27),
    /// alerts -> the active NWS polygon nearest Hoboken, gauges / shelters -> their densest cluster,
    /// route -> the hoboken-long pair. A layer with nothing to show today gets a short caption and is skipped.
    @MainActor static func layersNYC(store: Store, tab setTab: (Int) -> Void) async {
        let t = sceneSeconds
        let hold = t["layerhold"] ?? 2.5
        let all = LayerPrefs.all.map(\.id)
        if let p = store.presets.first(where: { $0.id == "hoboken" }) { store.spot = .preset(p) }
        Router.shared.clear()
        setTab(0)
        await Tour.ready(store)
        MapUI.shared.legendOpen = false            // per step: only the layer's group opens, its row highlighted
        defer { MapUI.shared.activeLayer = nil; MapUI.shared.legendGroup = nil; MapUI.shared.legendOpen = false }
        func only(_ ids: [String]) { for id in all { LayerPrefs.shared.setTemporarily(id, visible: ids.contains(id)) } }
        func open(_ ids: [String]) {
            only(ids)
            MapUI.shared.activeLayer = ids.first
            MapUI.shared.legendGroup = ids.first.flatMap(MapUI.group(of:))
            MapUI.shared.legendOpen = true
        }
        func go(_ s: LayerStep, _ caption: String, _ name: String, fly: Bool = true) async {
            open(s.ids)
            DemoPrompt.shared.caption = caption      // with the layer switch, so it never shows the previous stop's text
            await MapCamera.shared.keyframe(.init(latitude: s.lat, longitude: s.lon), zoom: s.zoom, pitch: s.pitch, heading: s.heading, seconds: fly ? 3.0 : 2.0, fly: fly, label: "layers \(name)")
            flog.notice("[Flood] layer step \(name, privacy: .public) shown=1 caption=\(caption, privacy: .public)")
            try? await Task.sleep(for: .seconds(hold))
        }
        func skip(_ ids: [String], _ caption: String, _ name: String) async {
            open(ids)
            DemoPrompt.shared.caption = caption
            flog.notice("[Flood] layer step \(name, privacy: .public) shown=0 caption=\(caption, privacy: .public)")
            try? await Task.sleep(for: .seconds(1.2))
        }
        func stop(_ id: String) -> Tour.Stop? { Tour.zoneStops.first { $0.id == id } }
        scene(1, "layers")
        only([])
        let hob = stop("hoboken-ae")?.p ?? Pt(x: -74.03597, y: 40.744985)
        await MapCamera.shared.keyframe(.init(latitude: hob.y, longitude: hob.x), zoom: 14.0, pitch: 40, heading: 20, seconds: 3.0, fly: true, label: "layers start")

        // 1. NOAA forecast water on the Hoboken waterfront (today's level, else the 1 ft what-if, labelled)
        if let s = stop("hudson-forecast"), let rid = s.forecastRid {
            let st = Router.shared.inundStates().first { $0.rid == rid && $0.state.source.kind == "coastal" }?.state
            var cap = "NOAA forecast water"
            if let st, st.index >= 0 { cap = "NOAA forecast water · \(st.levelText)" }
            else if st != nil { Router.shared.inundPreview[rid] = 0; cap = "What-if 1 ft · not forecast" }
            if st == nil { await skip(["forecast"], "Forecast water · no library loaded", "forecast") }
            else { await go(LayerStep(ids: ["forecast"], lat: s.p.y, lon: s.p.x, zoom: 15.6, pitch: 55, heading: s.heading), cap, "forecast", fly: false) }
            Router.shared.inundPreview[rid] = nil
        }

        // 2-5. FEMA zones at the checked stops; caption from the polygon under the point, skipped if none there
        for (id, layer, z) in [("hoboken-ae", "fema.ae", 15.5), ("oceancity-ve", "fema.ve", 15.3), ("cobbs-floodway", "fema.floodway", 15.0), ("eastwick-x02", "fema.x02", 14.8)] {
            guard let s = stop(id) else { continue }
            let cap = Tour.zoneCaption(s.p, store: store)
            if cap == "No zone data here" { await skip([layer], "\(layer) · no data on the phone", layer); continue }
            await go(LayerStep(ids: [layer], lat: s.p.y, lon: s.p.x, zoom: z, pitch: 50, heading: s.heading), "\(cap) · \(s.place)", layer)
        }

        // 6. NWS alerts: the active polygon nearest Hoboken, framed to its size
        let alertIds = ["alerts", "alerts.warning", "alerts.advisory", "alerts.watch"]
        let rings: [[Pt]] = (store.national?.value.alerts ?? []).flatMap { a in a.rings.map { r in r.compactMap { $0.count >= 2 ? Pt(x: $0[0], y: $0[1]) : nil } } }.filter { $0.count >= 3 }
        func centre(_ r: [Pt]) -> Pt { Pt(x: (r.map(\.x).min()! + r.map(\.x).max()!) / 2, y: (r.map(\.y).min()! + r.map(\.y).max()!) / 2) }
        func far(_ r: [Pt]) -> Double { let c = centre(r); return abs(c.x - hob.x) + abs(c.y - hob.y) }
        if let r = rings.min(by: { a, b in far(a) < far(b) }) {
            let c = centre(r)
            let xs = r.map(\.x), ys = r.map(\.y)
            let span: Double = max(xs.max()! - xs.min()!, ys.max()! - ys.min()!, 0.05)
            let zoom = min(11.0, max(5.0, log2(360 / span) - 1.2))
            await go(LayerStep(ids: alertIds, lat: c.y, lon: c.x, zoom: zoom, pitch: 0, heading: 0), "NWS alerts · \(rings.count) active area\(rings.count == 1 ? "" : "s") in the US", "alerts")
        } else {
            await skip(alertIds, "NWS alerts · none active now", "alerts")
        }

        // 7. Gauges: their densest cluster (pack + national gauges, as the map draws them)
        let gpts = ((store.gauges?.value.gauges.values).map { $0.map { Pt(x: $0.lon, y: $0.lat) } } ?? []) + (store.national?.value.gauges ?? []).map { Pt(x: $0.lon, y: $0.lat) }
        if let g = densest(gpts, km: 15), g.n >= 2 {
            await go(LayerStep(ids: ["gauges"], lat: g.c.y, lon: g.c.x, zoom: 10.8, pitch: 30, heading: 0), "River & tide gauges · \(g.n) here · green = normal", "gauges")
        } else if let one = gpts.first {
            await go(LayerStep(ids: ["gauges"], lat: one.y, lon: one.x, zoom: 12, pitch: 30, heading: 0), "River & tide gauge", "gauges")
        } else { await skip(["gauges"], "Gauges · none saved", "gauges") }

        // 8. Shelters: their densest cluster
        let spts = (store.shelters?.value.shelters ?? []).map { Pt(x: $0.lon, y: $0.lat) }
        if let g = densest(spts, km: 3) {
            await go(LayerStep(ids: ["shelters"], lat: g.c.y, lon: g.c.x, zoom: 13.2, pitch: 30, heading: 0), "Shelters · \(g.n) here", "shelters")
        } else { await skip(["shelters"], "Shelters · none saved", "shelters") }

        // 9. Route: the hoboken-long pair, computed on the phone
        only(["route"]); MapUI.shared.activeLayer = "route"; MapUI.shared.legendGroup = "LIVE"; MapUI.shared.legendOpen = true
        var rcap = "Route"
        DemoPrompt.shared.caption = "Safe route"
        if let r = await routePair(store, pair: Demo.pair(named: "hoboken-long")) {
            rcap = "Safe route · \(Say.mi(r.meters))"
            let w = MapCamera.shared.view?.bounds.width ?? 390
            MapCamera.shared.tiltRoute(r, seconds: 2.0, hold: 20, left: w * MapUI.paneShare + 24)   // right of the pane
            try? await Task.sleep(for: .seconds(2.0))
        }
        DemoPrompt.shared.caption = rcap
        flog.notice("[Flood] layer step route shown=\(rcap == "Route" ? 0 : 1) caption=\(rcap, privacy: .public)")
        try? await Task.sleep(for: .seconds(hold))

        // 10. All layers
        LayerPrefs.shared.showAll(); MapUI.shared.activeLayer = nil; MapUI.shared.legendOpen = false
        DemoPrompt.shared.caption = "All layers"
        await MapCamera.shared.keyframe(.init(latitude: 40.748, longitude: -74.03), zoom: 13.4, pitch: 45, heading: 20, seconds: 3.0, fly: true, label: "layers all")
        try? await Task.sleep(for: .seconds(hold + 1))
        DemoPrompt.shared.caption = nil
        flog.notice("[Flood] layers shot done")
    }
}
