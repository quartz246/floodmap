import SwiftUI
import os

let flog = Logger(subsystem: "com.viabox.floodmap", category: "Flood")

@main
struct FloodMapApp: App {
    init() {
        flog.notice("[Flood] launch version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?", privacy: .public) build \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?", privacy: .public)")
        Cloud.configure()
    }
    /// "system" | "light" | "dark" (Settings > Appearance; FLOOD_DEMO_APPEARANCE overrides it at launch)
    @AppStorage(Appearance.key) private var appearance = { () -> String in
        if let v = ProcessInfo.processInfo.environment["FLOOD_DEMO_APPEARANCE"]?.lowercased(), Appearance(rawValue: v) != nil {
            UserDefaults.standard.set(v, forKey: Appearance.key); return v
        }
        return Appearance.current.rawValue
    }()
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    var body: some Scene {
        WindowGroup { ContentView().preferredColorScheme(Appearance(rawValue: appearance)?.scheme).tint(Theme.orange) }
    }
}

enum When {
    static func ms(since t: Date) -> Int { Int(Date().timeIntervalSince(t) * 1000) }

    /// "2:14 AM" today, "Tue 2:14 AM" otherwise.
    static func short(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = Calendar.current.isDateInToday(d) ? "h:mm a" : "EEE h:mm a"
        return f.string(from: d)
    }

    /// "12 min ago", "3 h ago", "2 days ago".
    static func age(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(d))
        if s < 90 { return "just now" }
        if s < 3600 { return "\(Int(s / 60)) min ago" }
        if s < 86_400 * 2 { return "\(Int(s / 3600)) h ago" }
        return "\(Int(s / 86_400)) days ago"
    }

    static func parse(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let f = ISO8601DateFormatter()
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        // CO-OPS "2026-11-27 06:24" in GMT
        let g = DateFormatter()
        g.locale = Locale(identifier: "en_US_POSIX")
        g.timeZone = TimeZone(identifier: "UTC")
        g.dateFormat = "yyyy-MM-dd HH:mm"
        return g.date(from: s)
    }
}

// MARK: - Launch flags for hands-free demos and tests (devicectl --environment-variables)

enum Demo {
    static let env = ProcessInfo.processInfo.environment
    static var tab: Int? { ["map": 0, "depth": 1, "here": 1, "ask": 2, "live": 3][(env["FLOOD_DEMO_TAB"] ?? "").lowercased()] }
    static var place: String? { env["FLOOD_DEMO_PLACE"].flatMap { $0.isEmpty ? nil : $0.lowercased() } }
    static var asks: [String] {
        if let many = env["FLOOD_DEMO_ASKS"], !many.isEmpty { return many.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        if let one = env["FLOOD_DEMO_ASK"], !one.isEmpty { return [one] }
        return []
    }
    static var refresh: Bool { env["FLOOD_DEMO_REFRESH"] == "1" }
    static var scenario: ScenarioKind? {
        ["100yr": .base, "100-yr": .base, "base": .base, "forecast": .forecast, "now": .now, "record": .record][(env["FLOOD_DEMO_SCENARIO"] ?? "").lowercased()]
    }
    static var scrollPerson: Bool { env["FLOOD_DEMO_SCROLL"]?.lowercased() == "person" }
    /// Owner: no talking agents. Answers are text and cards only; FLOOD_DEMO_SPEAK is ignored.
    static var speak: Bool { false }
    static var zoom: Double? { env["FLOOD_DEMO_ZOOM"].flatMap(Double.init) }
    /// FLOOD_DEMO_MAP=osm opens the Map tab on the MapLibre / OSM basemap preview.
    static var osmMap: Bool { env["FLOOD_DEMO_MAP"]?.lowercased() == "osm" }
    /// FLOOD_DEMO_SAFETY_PAIR="cobbs" (built in) or "lat,lon>destination text": the safety scene's route.
    /// cobbs: the junction Beverly Blvd & Garrett Rd (Upper Darby side of Cobbs Creek) -> East Lansdowne Elementary.
    /// Measured 2026-11-27 with the bundled graph: shortest 1.49 mi crosses 20 FEMA-zone + 10 floodway segments;
    /// safe 2.04 mi, 2 zone, 0 floodway (+0.55 mi). A named junction, so Google geocodes the origin text to it.
    /// toPt: the destination's own coordinates (shelters.json), so the name search can't pick a namesake.
    typealias Pair = (from: Pt, to: String, name: String, originText: String?, destText: String?, toPt: Pt?)
    static func pair(named n: String) -> Pair? {
        switch n.lowercased() {
        case "cobbs":
            return (Pt(x: -75.273712, y: 39.955389), "East Lansdowne Elementary", "Beverly Blvd & Garrett Rd (Cobbs Creek)", "Beverly Blvd & Garrett Rd, Upper Darby, PA 19082", "East Lansdowne Elementary School, 401 Emerson Avenue, East Lansdowne, PA 19050", nil)
        // tools/find_safety_pair.py --min-mi 5 --max-mi 15 (2026-11-27, live gauges + alerts, Hudson graph):
        // shortest 5.69 mi / 10.5 min crosses 84 FEMA-zone segments; safe 6.61 mi / 12.5 min, 1 zone, 0 floodway,
        // 0 forecast-underwater (+0.92 mi). Google: 2 waypoints, 0 detours left. Destination FEMA zone X (NFHL
        // point query), ground 246.7 ft (USGS 1 m EPQS): on the Palisades. Origin municipality: TIGERweb (Hoboken city).
        case "hoboken-long":
            return (Pt(x: -74.029629, y: 40.753911), "Cliffside Park High School", "14th St & Willow Ave (Hoboken)", "14th Street & Willow Avenue, Hoboken, NJ 07030", "Cliffside Park High School, 64 Riverview Ave, Cliffside Park, NJ 07010", Pt(x: -73.983372, y: 40.820256))
        // Same search near the Schuylkill: shortest 8.63 mi / 11.8 min crosses 31 zone + 3 floodway segments;
        // safe 8.28 mi / 13.2 min (fewer miles, more minutes), 0 zone, 0 floodway. Google: 2 waypoints, 0 left.
        case "schuylkill":
            return (Pt(x: -75.20626, y: 40.014531), "Cheltenham Elementary School", "Lincoln Dr & Kelly Dr (East Falls)", "Lincoln Drive & Kelly Drive, Philadelphia, PA", "Cheltenham Elementary School, 7853 Front Street, Cheltenham, PA 19012", Pt(x: -75.108469, y: 40.059408))
        default: return nil
        }
    }
    static var safetyPair: Pair? {
        guard let v = env["FLOOD_DEMO_SAFETY_PAIR"], !v.isEmpty else { return nil }
        if let p = pair(named: v) { return p }
        let parts = v.split(separator: ">", maxSplits: 1).map(String.init)
        let ll = parts.first?.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? []
        guard parts.count == 2, ll.count == 2 else { return nil }
        return (Pt(x: ll[1], y: ll[0]), parts[1], "Start", nil, nil, nil)
    }
    static var bgRefresh: Bool { env["FLOOD_DEMO_BGREFRESH"] == "1" }
    static var routeShelter: Bool { env["FLOOD_DEMO_ROUTE"] == "1" }
    static var routeFrom: String? { env["FLOOD_DEMO_ROUTE_FROM"].flatMap { $0.isEmpty ? nil : $0 } }
    static var routeTo: String? { env["FLOOD_DEMO_ROUTE_TO"].flatMap { $0.isEmpty ? nil : $0 } }

    @MainActor static func run(store: Store, tab setTab: @escaping (Int) -> Void) async {
        let keys = env.keys.filter { $0.hasPrefix("FLOOD_DEMO_") }.sorted()
        guard !keys.isEmpty else { return }
        flog.notice("[Flood] demo flags \(keys.map { $0.contains("PASSWORD") || $0.contains("EMAIL") ? "\($0)=(set)" : "\($0)=\(env[$0] ?? "")" }.joined(separator: " "), privacy: .public)")
        await FirebaseCheck.run()                              // FLOOD_DEMO_FIREBASE_CHECK=1
        Task { await AreaDemo.run() }                          // FLOOD_DEMO_AREA=1
        await SettingsDemo.run(store: store, tab: setTab)      // Settings checks first (inert without their flags)
        if env["FLOOD_DEMO_SCRIPT"] == "1" {
            // run outside the view's task so nothing (tab switches, Airplane Mode, scene phase) can cancel it
            nonisolated(unsafe) let tabSetter = setTab
            Task { @MainActor in await script(store: store, tab: { tabSetter($0) }) }
            return
        }
        if zonesShot || flyoverName != nil || offlineStory || routeShot || layersShot != nil {
            nonisolated(unsafe) let tabSetter = setTab
            Task { @MainActor in _ = await shots(store: store, tab: { tabSetter($0) }) }
            return
        }
        if let l = env["FLOOD_DEMO_LEGEND"]?.lowercased(), !l.isEmpty {
            // open|forecast|fema|live: opens the legend pane (and that one group) for a screenshot
            setTab(0)
            try? await Task.sleep(for: .seconds(2))
            MapUI.shared.setLegend(true, why: "demo flag")
            MapUI.shared.legendGroup = ["forecast": "FORECAST", "fema": "FEMA", "live": "LIVE"][l]
            flog.notice("[Flood] demo legend=\(l, privacy: .public) group=\(MapUI.shared.legendGroup ?? "none", privacy: .public)")
            if (env["FLOOD_DEMO_SEARCH"] ?? "").isEmpty { return }
        }
        // Neighbor mesh demo: FLOOD_DEMO_MESH=1 joins; MESH_OFFERS="inhaler,drinking water" sets what this phone can help with;
        // MESH_ASK="My son needs an asthma inhaler" sends a request after peers connect (max 20 s); MESH_SOS=1 sends an SOS;
        // MESH_AUTO=1 answers "I can help" / accepts the first offer without a tap (one-person demo only).
        if env["FLOOD_DEMO_MESH"] == "1" {
            if let pr = store.presets.first(where: { $0.id == (place ?? "hoboken") }) { store.spot = .preset(pr) }
            let mesh = Mesh.shared
            if let o = env["FLOOD_DEMO_MESH_OFFERS"] { mesh.offers = Set(o.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }) }
            mesh.auto = env["FLOOD_DEMO_MESH_AUTO"] == "1"
            mesh.pace = env["FLOOD_DEMO_MESH_PACE"].flatMap(Double.init) ?? 0
            mesh.showRoute = env["FLOOD_DEMO_MESH_ROUTE"] == "1"
            mesh.on = true
            setTab(4)
            // MESH_POST="Water over the curb on 5th St": a neighborhood chat post once a peer is in reach
            if let post = env["FLOOD_DEMO_MESH_POST"], !post.isEmpty {
                let t0 = Date()
                while mesh.peers.isEmpty && Date().timeIntervalSince(t0) < 20 { try? await Task.sleep(for: .milliseconds(300)) }
                try? await Task.sleep(for: .seconds(2))
                await mesh.post(post, store: store)
                try? await Task.sleep(for: .seconds(4))
            }
            let ask = env["FLOOD_DEMO_MESH_ASK"] ?? "", sos = env["FLOOD_DEMO_MESH_SOS"] == "1"
            if !ask.isEmpty || sos {
                let t0 = Date()
                while mesh.peers.isEmpty && Date().timeIntervalSince(t0) < 20 { try? await Task.sleep(for: .milliseconds(300)) }
                try? await Task.sleep(for: .seconds(2))
                // MESH_ASK_AFTER_POST=1: hold the question until another phone's report has arrived (at most 3 minutes),
                // so one launch covers "the other phone reports, then this phone asks".
                if env["FLOOD_DEMO_MESH_ASK_AFTER_POST"] == "1" {
                    let t1 = Date()
                    while mesh.heardReports.isEmpty && Date().timeIntervalSince(t1) < 180 { try? await Task.sleep(for: .milliseconds(300)) }
                    try? await Task.sleep(for: .seconds(6))
                }
                await mesh.ask(ask.isEmpty ? "I am stuck in my car and the water is rising." : ask, sos: sos, store: store)
            }
            return
        }
        if let q = env["FLOOD_DEMO_DEPTH_SEARCH"], !q.isEmpty {
            // Depth tab -> Change -> the address typed letter by letter -> top result (text given at launch only)
            setTab(1)
            try? await Task.sleep(for: .seconds(3))
            MapUI.shared.demoDepthSearch = q
            return
        }
        if env["FLOOD_DEMO_OFFLINE_TAKE"] == "1" {
            // Real Airplane Mode take: Map online, cue strip until the phone is offline, then Map, Depth, Ask, plan, advice on device.
            if let pr = store.presets.first(where: { $0.id == "hoboken" }) { store.spot = .preset(pr) }
            let hold = env["FLOOD_DEMO_ASK_GAP"].flatMap(Double.init) ?? 5
            setTab(0)
            try? await Task.sleep(for: .seconds(3))
            let off = await waitOffline()
            flog.notice("[Flood] offline take: offline=\(off)")
            setTab(0); try? await Task.sleep(for: .seconds(5))
            setTab(1); try? await Task.sleep(for: .seconds(6))
            setTab(2); try? await Task.sleep(for: .seconds(1))
            for q in ["How deep could it get here?", "@plan", "@advise"] {
                await AskModel.shared.ask(q, store: store, mode: .auto, speak: false)
                try? await Task.sleep(for: .seconds(hold))
            }
            DemoPrompt.shared.offlineTag = false
            flog.notice("[Flood] offline take done")
            return
        }
        if let q = env["FLOOD_DEMO_SEARCH"], !q.isEmpty {
            // types the text into the Map search bar letter by letter, then picks the top result (the text is
            // given at launch only: never written to the repo)
            setTab(0)
            try? await Task.sleep(for: .seconds(2))
            MapUI.shared.demoSearch = q
            return
        }
        if let p = place {
            if let pr = store.presets.first(where: { $0.id == p }) { store.spot = .preset(pr) }
            else { flog.error("[Flood] demo place \(p, privacy: .public) unknown; presets: \(store.presets.map(\.id).joined(separator: ","), privacy: .public)") }
        }
        if let sc = scenario { store.scenario = sc }
        if let t = tab {
            setTab(t)
            // set it again once the first layout (and an appearance change at launch) has settled, and say so in the log
            try? await Task.sleep(for: .seconds(1.5)); setTab(t)
            flog.notice("[Flood] demo tab set to \(t) appearance=\(Appearance.current.rawValue, privacy: .public)")
        } else if !asks.isEmpty { setTab(2) }
        if refresh { Live.refreshAll(store, reason: "demo flag") }
        if bgRefresh { Task { await Watcher.shared.check(reason: "demo flag") } }
        if routeShelter || routeTo != nil {
            if tab == nil { setTab(0) }
            try? await Task.sleep(for: .seconds(1.5))
            let mode = env["FLOOD_DEMO_ROUTE_MODE"].flatMap { RouteMode(rawValue: $0.lowercased()) } ?? RouteMode.preferred
            var start: SearchItem? = store.point.map { SearchItem(name: store.spotLabel, kind: "spot", p: $0) }
            if let f = routeFrom { start = await Router.shared.resolve(f) }
            if let s = start {
                if let t = routeTo, let dest = await Router.shared.resolve(t) {
                    await Router.shared.route(from: s.p, fromName: s.name, to: dest.p, toName: dest.name, mode: mode)
                } else if routeShelter {
                    await Router.shared.routeToNearestShelter(from: s.p, fromName: s.name, mode: mode)
                } else { flog.error("[Flood] demo route: destination '\(routeTo ?? "", privacy: .public)' not found") }
            } else { flog.error("[Flood] demo route: no start point") }
        }
        guard !asks.isEmpty else { return }
        try? await Task.sleep(for: .seconds(2))
        // FLOOD_DEMO_MODE=device: the on-device model answers even with a network (the same path the app takes offline)
        let mode = env["FLOOD_DEMO_MODE"].flatMap { AskMode(rawValue: $0.lowercased()) } ?? .auto
        UserDefaults.standard.set(mode.rawValue, forKey: "askMode")
        flog.notice("[Flood] demo ask mode=\(mode.rawValue, privacy: .public)")
        // FLOOD_DEMO_ASK_GAP=4: seconds to hold each answer before the next question (readable at real speed)
        let gap = env["FLOOD_DEMO_ASK_GAP"].flatMap(Double.init) ?? 0
        for q in asks {
            await AskModel.shared.ask(q, store: store, mode: mode, speak: speak)
            if gap > 0, !q.hasPrefix("@map"), !q.hasPrefix("@ask") { try? await Task.sleep(for: .seconds(gap)) }
        }
        flog.notice("[Flood] demo asks done n=\(asks.count)")
    }

    // MARK: Devpost video script (FLOOD_DEMO_SCRIPT=1)

    /// Scene durations in seconds; override with FLOOD_DEMO_SCENES="here=8,map=8,safety=12,airplane=15,offline=12,ask=15".
    static var sceneSeconds: [String: Double] {
        var d: [String: Double] = ["here": 8, "map": 8, "safety": 12, "airplane": 15, "offline": 12, "ask": 15, "google": 12]
        for part in (env["FLOOD_DEMO_SCENES"] ?? "").split(separator: ",") {
            let kv = part.split(separator: "=")
            if kv.count == 2, let v = Double(kv[1]) { d[String(kv[0]).trimmingCharacters(in: .whitespaces)] = v }
        }
        return d
    }

    @MainActor static func scene(_ n: Int, _ name: String) {
        flog.notice("[Flood] scene \(n) start \(name, privacy: .public) epoch=\(Date().timeIntervalSince1970, format: .fixed(precision: 2)) online=\(Store.shared.online)")
    }

    @MainActor static func script(store: Store, tab setTab: (Int) -> Void) async {
        let t = sceneSeconds
        let start = Date()
        defer { flog.notice("[Flood] scene end epoch=\(Date().timeIntervalSince1970, format: .fixed(precision: 2)) total=\(Date().timeIntervalSince(start), format: .fixed(precision: 1)) s") }
        func wait(_ k: String) async { try? await Task.sleep(for: .seconds(t[k] ?? 8)) }
        UserDefaults.standard.set("osm", forKey: "mapEngine")      // the OSM map shows forecast vs FEMA
        if place == nil, let p = store.presets.first(where: { $0.id == "hoboken" }) { store.spot = .preset(p) }
        store.scenario = .base
        Router.shared.clear()
        if store.online { Live.refreshAll(store, reason: "script start") }   // online scenes show fresh data
        try? await Task.sleep(for: .seconds(4))                    // let the region, pack and live refresh land
        // 1. Here: depth + person
        scene(1, "here"); setTab(1); await wait("here")
        // 2. Map: NOAA forecast water (blue) vs FEMA risk zones (hatched)
        scene(2, "map"); setTab(0)
        try? await Task.sleep(for: .seconds(1))
        if let c = store.report?.coord { MapCamera.shared.flyIn(to: c) }      // top-down -> z16.5, pitch 58, bearing 25
        await wait("map")
        // 3. The same Hoboken spot, asked ONLINE: Gemini through Firebase AI Logic (4.5 ft, voice)
        scene(3, "ask-cloud"); setTab(2)
        flog.notice("[Flood] script device model: \(Assistant.modelStatus(), privacy: .public)")
        await AskModel.shared.ask("How deep could it get here?", store: store, mode: .auto, speak: speak)
        await wait("ask")
        // 4. Safety: another neighbourhood where the shortest way crosses flood-zone streets
        scene(4, "safety"); setTab(0)
        if let pair = safetyPair {
            DemoPrompt.shared.caption = pair.name
            // long pairs (over 3 mi): the camera rides the safe route first, then both lines
            if let r = await routePair(store), r.meters > 4800 { DemoPrompt.shared.caption = nil; await Tour.followRoute(r, seconds: t["follow"] ?? 14) }
        } else {
            await Safety.go(store)
            try? await Task.sleep(for: .seconds(1.5))
        }
        if let r = Router.shared.current { MapCamera.shared.tiltRoute(r) }      // both lines, tilted, above the card
        if let r = Router.shared.current { flog.notice("[Flood] scene 4 route \(r.toName, privacy: .public) mi=\(r.meters / 1609.344, format: .fixed(precision: 2)) shortest_mi=\(r.plainMeters / 1609.344, format: .fixed(precision: 2)) google_button=\(store.online)") }
        try? await Task.sleep(for: .seconds(3)); DemoPrompt.shared.caption = nil
        await wait("safety")
        // FLOOD_DEMO_ONLINE_ONLY=1: end with the Google Maps hand-off (same URL as the button) instead of the offline half
        if env["FLOOD_DEMO_ONLINE_ONLY"] == "1" {
            setTab(0); try? await Task.sleep(for: .seconds(3))      // the route card with its Google Maps button
            let url = Router.shared.current?.googleURL
            var opened = false
            if let url { opened = await UIApplication.shared.open(url) }
            flog.notice("[Flood] scene 5 google url=\(url?.absoluteString ?? "none", privacy: .public) opened=\(opened)")
            scene(5, "google"); try? await Task.sleep(for: .seconds(t["google"] ?? 12))
            return
        }
        // 5. Airplane Mode: a small strip at the top while the app keeps running (route on the map), then the
        //    offline scenes back to back with no pause: zone close-ups, what is saved, route, depth, on-device Ask.
        scene(5, "airplane"); setTab(0)
        _ = await waitOffline()
        await offlineHalf(store: store, tab: setTab, savedFirst: false, firstScene: 6)
    }
}

/// On-screen cue for the person holding the phone during a recorded take (FLOOD_DEMO_SCRIPT only).
@MainActor @Observable final class DemoPrompt {
    static let shared = DemoPrompt()
    var text: String?          // big yellow cue (rare)
    var strip: String?         // small, non-blocking top strip (Airplane Mode cue)
    var caption: String?       // dark caption card: zone close-ups, flyover, scene titles
    var offlineTag = false     // "Airplane Mode · no network" under the OFFLINE banner
    var showSaved = false      // the "Saved for offline" sheet
}
