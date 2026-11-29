import Foundation
import UIKit
import CryptoKit
import BackgroundTasks
import FirebaseCore
import FirebaseAuth
import FirebaseFirestore
import FirebaseRemoteConfig

// MARK: - Counties (pack list; Remote Config "pack_list" can replace it)

struct CountyInfo: Codable, Sendable, Hashable, Identifiable {
    let fips: String
    let name: String
    let bbox: [Double]
    var id: String { fips }
    func contains(_ p: Pt) -> Bool { p.x >= bbox[0] && p.x <= bbox[2] && p.y >= bbox[1] && p.y <= bbox[3] }
    /// NWS county UGC code, e.g. NJC017.
    var ugc: String { (["34": "NJC", "42": "PAC", "36": "NYC"][String(fips.prefix(2))] ?? "??C") + fips.suffix(3) }
}

/// County polygons bundled as county_c<fips>.json (GeoJSON geometry, Census TIGERweb, simplified ~100 m):
/// used only where two county boxes overlap (Hudson County NJ and Manhattan across the Hudson).
enum CountyShapes {
    nonisolated(unsafe) private static var cache: [String: [[Pt]]] = [:]
    static func rings(_ fips: String) -> [[Pt]]? {
        if let r = cache[fips] { return r.isEmpty ? nil : r }
        var out: [[Pt]] = []
        if let u = Pack.url("county_c\(fips).json"), let d = try? Data(contentsOf: u),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let g = j["geometry"] as? [String: Any] {
            func ring(_ a: Any) -> [Pt] { (a as? [[Double]] ?? []).compactMap { $0.count >= 2 ? Pt(x: $0[0], y: $0[1]) : nil } }
            if g["type"] as? String == "Polygon", let c = g["coordinates"] as? [Any], let outer = c.first { out = [ring(outer)] }
            if g["type"] as? String == "MultiPolygon", let c = g["coordinates"] as? [[Any]] { out = c.compactMap { $0.first }.map(ring) }
        }
        cache[fips] = out
        return out.isEmpty ? nil : out
    }
    static func contains(_ fips: String, _ p: Pt) -> Bool? { rings(fips).map { $0.contains { Geo.inRing(p, $0) } } }
}

enum Counties {
    nonisolated(unsafe) static var list: [CountyInfo] = [
        CountyInfo(fips: "34017", name: "Hudson County, NJ", bbox: [-74.166, 40.643, -73.984, 40.823]),
        CountyInfo(fips: "42101", name: "Philadelphia County, PA", bbox: [-75.2803, 39.867, -74.9558, 40.1379]),
        CountyInfo(fips: "34009", name: "Cape May County, NJ", bbox: [-75.06, 38.85, -74.54, 39.33]),
        CountyInfo(fips: "34035", name: "Somerset County, NJ", bbox: [-74.80, 40.40, -74.46, 40.78]),
        CountyInfo(fips: "36061", name: "New York County, NY", bbox: [-74.0472, 40.6795, -73.9071, 40.8822]),
    ]
    /// Box first; where boxes overlap, the county polygon decides.
    static func at(_ p: Pt) -> CountyInfo? {
        let hits = list.filter { $0.contains(p) }
        if hits.count <= 1 { return hits.first }
        return hits.first { CountyShapes.contains($0.fips, p) == true } ?? hits.first
    }
    static func named(_ fips: String) -> CountyInfo? { list.first { $0.fips == fips } }
    /// Bundled demo region -> county.
    static let regionFips = ["philadelphia": "42101", "hoboken": "34017", "oceancity": "34009", "manville": "34035", "manhattan": "36061"]
}

// MARK: - Remote Config

enum RemoteSettings {
    nonisolated(unsafe) static let defaults: [String: NSObject] = [
        "model_cloud": "gemini-3.5-flash-lite" as NSString,
        "depth_bands": #"[["ankle",0.4],["knee",1.6],["waist",3.3],["chest",4.2],["shoulder",4.7],["neck",5.0],["head",5.75]]"# as NSString,
        "pack_list": "" as NSString,
        "routing_penalties": #"{"sfha":6,"floodway":20,"below_water":50,"warning_sfha_blocked":1,"gauge_radius_m":2000}"# as NSString,
        "pack_refresh_days": 7 as NSNumber,
    ]
    nonisolated(unsafe) static var routing: [String: Double] = ["sfha": 6, "floodway": 20, "below_water": 50, "warning_sfha_blocked": 1, "gauge_radius_m": 2000]

    @MainActor static func start() {
        guard Cloud.enabled else { return }
        let rc = RemoteConfig.remoteConfig()
        rc.setDefaults(defaults)
        apply(rc, from: "defaults")
        Task {
            let t0 = Date()
            do {
                let st = try await rc.fetchAndActivate()
                flog.notice("[Flood] remote config \(st == .successFetchedFromRemote ? "fetched" : "cached", privacy: .public) in \(When.ms(since: t0)) ms")
                apply(rc, from: "remote")
            } catch { flog.error("[Flood] remote config failed: \((error as NSError).localizedDescription, privacy: .public)") }
        }
        // Realtime: a model_cloud change in the console reaches the open app in seconds, no restart, no app update.
        _ = rc.addOnConfigUpdateListener { update, error in
            if let error { flog.error("[Flood] remote config realtime error: \((error as NSError).localizedDescription, privacy: .public)"); return }
            let keys = update?.updatedKeys.sorted().joined(separator: ",") ?? ""
            rc.activate { _, _ in Task { @MainActor in
                flog.notice("[Flood] remote config realtime update keys=\(keys, privacy: .public)")
                apply(RemoteConfig.remoteConfig(), from: "realtime")
            } }
        }
    }

    @MainActor private static func apply(_ rc: RemoteConfig, from: String) {
        let mv = rc["model_cloud"], m = mv.stringValue
        if !m.isEmpty { Cloud.modelName = m }
        let src = mv.source == .remote ? "remote" : mv.source == .default ? "default" : "static"
        flog.notice("[Flood] rc model_cloud=\(m, privacy: .public) source=\(src, privacy: .public)")
        if let d = rc["depth_bands"].stringValue.data(using: .utf8), let a = try? JSONSerialization.jsonObject(with: d) as? [[Any]] {
            let marks = a.compactMap { x -> (name: String, ft: Double)? in
                guard x.count == 2, let n = x[0] as? String, let f = (x[1] as? NSNumber)?.doubleValue else { return nil }
                return (n, f)
            }
            if marks.count >= 3 { Depth.marks = marks }
        }
        // a remote list adds or updates counties; built-in ones it does not name stay (their data ships in the app)
        if let d = rc["pack_list"].stringValue.data(using: .utf8), !d.isEmpty, let l = try? JSONDecoder().decode([CountyInfo].self, from: d), !l.isEmpty {
            Counties.list = l + Counties.list.filter { c in !l.contains { $0.fips == c.fips } }
        }
        if let d = rc["routing_penalties"].stringValue.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: NSNumber] {
            for (k, v) in o { routing[k] = v.doubleValue }
        }
        flog.notice("[Flood] settings from \(from, privacy: .public): model=\(Cloud.modelName, privacy: .public) bands=\(Depth.marks.count) counties=\(Counties.list.count) routing=\(routing.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ","), privacy: .public)")
    }
}

@MainActor
@Observable
final class CloudStore {
    static let shared = CloudStore()
    private(set) var places: [SavedPlace] = []
    @ObservationIgnored private var placesListener: ListenerRegistration?

    init() {
        if let d = UserDefaults.standard.data(forKey: "places.v1"), let p = try? JSONDecoder().decode([SavedPlace].self, from: d) { places = p }
    }

    var uid: String? { Cloud.enabled ? Auth.auth().currentUser?.uid : nil }

    // MARK: saved places (users/{uid}/places), kept on the phone too

    func save(name: String, at p: Pt) {
        let fips = Counties.at(p)?.fips
        var place = SavedPlace(id: UUID().uuidString, name: name, lat: p.y, lon: p.x, fips: fips, created: Date())
        if let g = Store.shared.liveGround[Live.groundKey(p)], g.live { place.ground1m = g.ft; place.groundAt = g.fetched ?? Date() }
        else if case .preset(let pr) = Store.shared.spot, let g = pr.ground_1m, Geo.dist(p, Pt(x: pr.lon, y: pr.lat)) < 5 { place.ground1m = g; place.groundAt = When.parse(pr.ground_at) }
        places.append(place)
        persist()
        flog.notice("[Flood] place saved \(name, privacy: .public) county=\(fips ?? "none", privacy: .public)")
        if let uid {
            Firestore.firestore().document("users/\(uid)/places/\(place.id)").setData([
                "name": name, "lat": p.y, "lon": p.x, "fips": fips ?? "", "ground_1m": place.ground1m.map { $0 as Any } ?? NSNull(), "created_at": FieldValue.serverTimestamp()]) { err in
                if let err { flog.error("[Flood] place write failed: \((err as NSError).localizedDescription, privacy: .public)") }
            }
        }
        PackManager.shared.refresh(reason: "place saved")
        if place.ground1m == nil, Store.shared.online { Live.fetchGround(Store.shared, p) }
    }

    /// Pin a 1 m lidar ground value on a saved place that had none (first online lookup).
    func pinGround(near p: Pt, ft: Double) {
        guard let i = places.firstIndex(where: { Geo.dist($0.point, p) < 5 && $0.ground1m == nil }) else { return }
        places[i].ground1m = ft; places[i].groundAt = Date()
        persist()
        if let uid { Firestore.firestore().document("users/\(uid)/places/\(places[i].id)").setData(["ground_1m": ft], merge: true) }
        flog.notice("[Flood] place \(Priv.q(self.places[i].name), privacy: .public) ground pinned \(ft, format: .fixed(precision: 1)) ft (1 m lidar)")
    }

    func place(at p: Pt) -> SavedPlace? { places.first { Geo.dist($0.point, p) < 5 } }

    func remove(_ p: SavedPlace) {
        places.removeAll { $0.id == p.id }
        persist()
        if let uid { Firestore.firestore().document("users/\(uid)/places/\(p.id)").delete() }
    }

    func listenPlaces() {
        guard let uid, placesListener == nil else { return }
        placesListener = Firestore.firestore().collection("users/\(uid)/places").addSnapshotListener { snap, err in
            guard let docs = snap?.documents else { return }
            let remote: [SavedPlace] = docs.compactMap { d in
                let x = d.data()
                guard let n = x["name"] as? String, let lat = (x["lat"] as? NSNumber)?.doubleValue, let lon = (x["lon"] as? NSNumber)?.doubleValue else { return nil }
                return SavedPlace(id: d.documentID, name: n, lat: lat, lon: lon, fips: (x["fips"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                  created: (x["created_at"] as? Timestamp)?.dateValue() ?? Date(), ground1m: (x["ground_1m"] as? NSNumber)?.doubleValue)
            }
            Task { @MainActor in
                let s = CloudStore.shared
                var byId = Dictionary(uniqueKeysWithValues: s.places.map { ($0.id, $0) })
                for r in remote { byId[r.id] = r }
                s.places = byId.values.sorted { $0.created < $1.created }
                s.persist()
                flog.notice("[Flood] places synced n=\(s.places.count)")
            }
        }
    }

    private func persist() { if let d = try? JSONEncoder().encode(places) { UserDefaults.standard.set(d, forKey: "places.v1") } }
}

struct SavedPlace: Codable, Sendable, Identifiable, Hashable {
    let id: String
    let name: String
    let lat, lon: Double
    let fips: String?
    let created: Date
    /// 1 m lidar ground pinned for this place (EPQS), so its answer never changes between online and offline.
    var ground1m: Double? = nil
    var groundAt: Date? = nil
    var point: Pt { Pt(x: lon, y: lat) }
}

// MARK: - County packs (Firebase Hosting, free plan: https://floodmap-ig67b1.web.app/packs/manifest.json)

struct PackManifest: Codable, Sendable {
    struct F: Codable, Sendable { let bytes: Int; let sha256: String }
    let fips: String
    let rid: String
    let name: String
    let bbox: [Double]
    let version: Int
    let built_at: String
    let files: [String: F]
    let total_bytes: Int
    var base: String?
}

struct HostedIndex: Codable, Sendable { let updated: String; let packs: [String: PackManifest] }

@MainActor
@Observable
final class PackManager {
    static let shared = PackManager()
    nonisolated static let host = "https://floodmap-ig67b1.web.app/"
    private(set) var installed: [String: PackManifest] = [:]
    private(set) var downloading: Set<String> = []
    private(set) var lastNote = ""
    @ObservationIgnored private var lastCheck: [String: Date] = [:]
    @ObservationIgnored private var index: (HostedIndex, Date)?

    static var root: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("packs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    init() {
        let fm = FileManager.default
        for fips in (try? fm.contentsOfDirectory(atPath: Self.root.path)) ?? [] {
            let dir = Self.root.appendingPathComponent(fips)
            let versions = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).compactMap { $0.hasPrefix("v") ? Int($0.dropFirst()) : nil }.sorted()
            guard let v = versions.last, let d = try? Data(contentsOf: dir.appendingPathComponent("v\(v)/manifest.json")),
                  let m = try? JSONDecoder().decode(PackManifest.self, from: d) else { continue }
            installed[fips] = m
        }
        Pack.extraDirs = installed.values.map { Self.root.appendingPathComponent("\($0.fips)/v\($0.version)") }
        if !installed.isEmpty { flog.notice("[Flood] packs on phone: \(self.installed.values.map { "\($0.fips) v\($0.version) \($0.total_bytes / 1024) KB" }.joined(separator: ", "), privacy: .public)") }
    }

    var regions: [Region] { installed.values.sorted { $0.fips < $1.fips }.map { Region(id: $0.rid, name: $0.name, bbox: $0.bbox, state: String($0.name.suffix(2))) } }

    /// Counties to keep fresh: home (GPS), saved places, and any county under an active flood warning.
    func wanted() -> [String: String] {
        var w: [String: String] = [:]
        if let g = Store.shared.gpsPoint, let c = Counties.at(g) { w[c.fips] = "home" }
        if Store.shared.isSimulated, let p = Store.shared.point, let c = Counties.at(p) { w[c.fips] = w[c.fips] ?? "demo spot" }
        for p in CloudStore.shared.places { if let f = p.fips { w[f] = w[f] ?? "saved place" } }
        for c in Counties.list where Store.shared.warningCounties.contains(c.fips) { w[c.fips] = "flood warning" }
        return w
    }

    /// Weekly check, or immediately for a warning / new saved place. Plain HTTPS: no Firebase account needed.
    func refresh(reason: String, force: Bool = false) {
        guard Store.shared.online else { return }
        let w = wanted()
        flog.notice("[Flood] packs wanted (\(reason, privacy: .public)): \(w.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", "), privacy: .public) installed: \(self.installed.keys.sorted().joined(separator: ","), privacy: .public)")
        let days = Cloud.enabled ? RemoteConfig.remoteConfig()["pack_refresh_days"].numberValue.doubleValue : 7
        for (fips, why) in w {
            let stale = Date().timeIntervalSince(lastCheck[fips] ?? .distantPast) > max(1, days) * 86_400
            if force || stale || why == "flood warning" && lastCheck[fips] == nil {
                Task { await ensure(fips, reason: "\(reason): \(why)") }
            }
        }
    }

    private func hostedIndex() async -> HostedIndex? {
        if let c = index, Date().timeIntervalSince(c.1) < 300 { return c.0 }
        let t0 = Date()
        guard let d = await Live.get(Self.host + "packs/manifest.json", timeout: 15), let i = try? JSONDecoder().decode(HostedIndex.self, from: d) else {
            flog.error("[Flood] pack index unavailable from hosting"); return nil
        }
        index = (i, Date())
        flog.notice("[Flood] pack index from hosting: \(i.packs.count) packs, updated \(i.updated, privacy: .public), \(When.ms(since: t0)) ms")
        return i
    }

    /// Download (or update) one county pack: hosted manifest -> files -> sha256 check -> install.
    @discardableResult
    func ensure(_ fips: String, reason: String, reinstall: Bool = false) async -> Bool {
        guard !downloading.contains(fips) else { return false }
        downloading.insert(fips)
        defer { downloading.remove(fips) }
        lastCheck[fips] = Date()
        let t0 = Date()
        do {
            guard let idx = await hostedIndex(), let m = idx.packs[fips], let base = m.base else {
                lastNote = "No hosted pack for \(fips)"
                flog.notice("[Flood] pack \(fips, privacy: .public): not in hosted index (\(reason, privacy: .public))")
                return false
            }
            if !reinstall, let cur = installed[fips], cur.version >= m.version { lastNote = "\(m.name) pack v\(m.version) already on this phone"; flog.notice("[Flood] pack \(fips, privacy: .public) v\(m.version) already on phone"); return true }
            let dir = Self.root.appendingPathComponent("\(fips)/v\(m.version)", isDirectory: true)
            let tmp = Self.root.appendingPathComponent("\(fips)/.v\(m.version)-tmp", isDirectory: true)
            try? FileManager.default.removeItem(at: tmp)
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            flog.notice("[Flood] pack \(fips, privacy: .public) v\(m.version) download start: \(m.files.count) files \(m.total_bytes / 1024) KB (\(reason, privacy: .public))")
            for (name, f) in m.files.sorted(by: { $0.key < $1.key }) {
                guard let data = await Live.get(Self.host + base + name, timeout: 60) else { throw NSError(domain: "pack", code: 2, userInfo: [NSLocalizedDescriptionKey: "download failed: \(name)"]) }
                let got = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard got == f.sha256 else { throw NSError(domain: "pack", code: 1, userInfo: [NSLocalizedDescriptionKey: "sha256 mismatch for \(name)"]) }
                try data.write(to: tmp.appendingPathComponent(name))
            }
            try JSONEncoder().encode(m).write(to: tmp.appendingPathComponent("manifest.json"))
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.moveItem(at: tmp, to: dir)
            installed[fips] = m
            Pack.extraDirs = installed.values.map { Self.root.appendingPathComponent("\($0.fips)/v\($0.version)") }
            lastNote = String(format: "%@ pack v%d installed: %d files, %.1f MB in %d ms. Saved on this phone.", m.name, m.version, m.files.count, Double(m.total_bytes) / 1_000_000, When.ms(since: t0))
            flog.notice("[Flood] pack \(fips, privacy: .public) v\(m.version) installed \(m.files.count) files \(m.total_bytes / 1024) KB (\(Double(m.total_bytes) / 1_000_000, format: .fixed(precision: 1)) MB) in \(When.ms(since: t0)) ms reinstall=\(reinstall)")
            Store.shared.packInstalled(m)
            return true
        } catch {
            lastNote = "Pack \(fips) download failed"
            flog.error("[Flood] pack \(fips, privacy: .public) failed after \(When.ms(since: t0)) ms: \((error as NSError).localizedDescription, privacy: .public)")
            return false
        }
    }
}

// MARK: - Silent check-and-refresh (no push, no notifications: user decision)

/// On app open / foreground, in a silent BGAppRefreshTask, and with FLOOD_DEMO_BGREFRESH=1: fetch NWS alerts
/// directly (the free-plan design has no server), and when a new flood warning or watch covers a saved
/// place's county, refresh that county's pack from Firebase Hosting. The result shows as an in-app banner, never a notification.
@MainActor
@Observable
final class Watcher {
    static let shared = Watcher()
    nonisolated static let taskId = "com.viabox.floodmap.ig67b1.refresh"
    private(set) var banner: String?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var seen: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "seenAlerts") ?? [])

    nonisolated static func register() {
        let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskId, using: nil) { task in
            nonisolated(unsafe) let t = task
            Task { @MainActor in
                schedule()
                t.expirationHandler = { flog.notice("[Flood] bg refresh expired") }
                let ok = await Watcher.shared.check(reason: "background")
                t.setTaskCompleted(success: ok)
            }
        }
        flog.notice("[Flood] bg refresh registered=\(ok)")
    }

    nonisolated static func schedule() {
        let r = BGAppRefreshTaskRequest(identifier: taskId)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 20 * 60)
        do { try BGTaskScheduler.shared.submit(r); flog.notice("[Flood] bg refresh scheduled (earliest 20 min)") }
        catch { flog.error("[Flood] bg refresh schedule failed: \((error as NSError).localizedDescription, privacy: .public)") }
    }

    func dismissBanner() { banner = nil }

    @discardableResult
    func check(reason: String) async -> Bool {
        guard !running else { return false }
        running = true
        defer { running = false }
        let t0 = Date()
        // Counties to watch: saved places, else the spot's county.
        var places: [(name: String, fips: String)] = CloudStore.shared.places.compactMap { p in p.fips.map { (p.name, $0) } }
        if places.isEmpty, let p = Store.shared.point, let c = Counties.at(p) { places = [(Store.shared.spotLabel, c.fips)] }
        var byCounty: [String: [NWSAlert]] = [:]
        let source = "nws"
        if let a = await Live.fetchAlerts() {
            for f in Set(places.map(\.fips)) {
                guard let c = Counties.named(f) else { continue }
                let word = c.name.components(separatedBy: " County").first ?? c.name
                byCounty[f] = a.alerts.filter { $0.ugc.contains(c.ugc) || $0.area.localizedCaseInsensitiveContains(word) }
            }
            Store.shared.alerts = Fed(value: a, fetched: Date(), origin: .live)
        }
        var warnings = 0, refreshed: [String] = [], lines: [String] = []
        for (f, alerts) in byCounty {
            let flood = alerts.filter { $0.active && $0.isFlood && ($0.event.localizedCaseInsensitiveContains("warning") || $0.event.localizedCaseInsensitiveContains("watch")) }
            warnings += flood.count
            let fresh = flood.filter { !seen.contains($0.id) }
            guard let first = fresh.first else { continue }
            fresh.forEach { seen.insert($0.id) }
            let ok = await PackManager.shared.ensure(f, reason: "new \(first.event)")
            if ok { refreshed.append(f) }
            let who = places.first { $0.fips == f }?.name ?? Counties.named(f)?.name ?? f
            lines.append("\(first.event) for \(who).\(ok ? " Offline map updated." : "")")
        }
        UserDefaults.standard.set(Array(seen.suffix(200)), forKey: "seenAlerts")
        if !lines.isEmpty { banner = lines.joined(separator: " ") }
        flog.notice("[Flood] bg refresh reason=\(reason, privacy: .public) source=\(source, privacy: .public) counties=\(byCounty.keys.sorted().joined(separator: ","), privacy: .public) warnings=\(warnings) new=\(lines.count) packs refreshed=[\(refreshed.joined(separator: ","), privacy: .public)] ms=\(When.ms(since: t0))")
        return true
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Watcher.register()
        Watcher.schedule()
        return true
    }
}
