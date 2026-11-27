import Foundation
import UIKit
import CryptoKit
import BackgroundTasks
import FirebaseCore
import FirebaseAuth
import FirebaseFirestore
import FirebaseRemoteConfig
import FirebaseStorage

// MARK: - Counties (pack list; Remote Config "pack_list" can replace it)

struct CountyInfo: Codable, Sendable, Hashable, Identifiable {
    let fips: String
    let name: String
    let bbox: [Double]
    var id: String { fips }
    func contains(_ p: Pt) -> Bool { p.x >= bbox[0] && p.x <= bbox[2] && p.y >= bbox[1] && p.y <= bbox[3] }
    /// NWS county UGC code, e.g. NJC017.
    var ugc: String { (fips.hasPrefix("34") ? "NJC" : fips.hasPrefix("42") ? "PAC" : "??C") + fips.suffix(3) }
}

enum Counties {
    nonisolated(unsafe) static var list: [CountyInfo] = [
        CountyInfo(fips: "34017", name: "Hudson County, NJ", bbox: [-74.166, 40.643, -73.984, 40.823]),
        CountyInfo(fips: "42101", name: "Philadelphia County, PA", bbox: [-75.2803, 39.867, -74.9558, 40.1379]),
        CountyInfo(fips: "34009", name: "Cape May County, NJ", bbox: [-75.06, 38.85, -74.54, 39.33]),
        CountyInfo(fips: "34035", name: "Somerset County, NJ", bbox: [-74.80, 40.40, -74.46, 40.78]),
    ]
    static func at(_ p: Pt) -> CountyInfo? { list.first { $0.contains(p) } }
    static func named(_ fips: String) -> CountyInfo? { list.first { $0.fips == fips } }
    /// Bundled demo region -> county.
    static let regionFips = ["philadelphia": "42101", "hoboken": "34017", "oceancity": "34009", "manville": "34035"]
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
                log.notice("[Flood] remote config \(st == .successFetchedFromRemote ? "fetched" : "cached", privacy: .public) in \(When.ms(since: t0)) ms")
                apply(rc, from: "remote")
            } catch { log.error("[Flood] remote config failed: \((error as NSError).localizedDescription, privacy: .public)") }
        }
    }

    @MainActor private static func apply(_ rc: RemoteConfig, from: String) {
        let m = rc["model_cloud"].stringValue
        if !m.isEmpty { Cloud.modelName = m }
        if let d = rc["depth_bands"].stringValue.data(using: .utf8), let a = try? JSONSerialization.jsonObject(with: d) as? [[Any]] {
            let marks = a.compactMap { x -> (name: String, ft: Double)? in
                guard x.count == 2, let n = x[0] as? String, let f = (x[1] as? NSNumber)?.doubleValue else { return nil }
                return (n, f)
            }
            if marks.count >= 3 { Depth.marks = marks }
        }
        if let d = rc["pack_list"].stringValue.data(using: .utf8), !d.isEmpty, let l = try? JSONDecoder().decode([CountyInfo].self, from: d), !l.isEmpty { Counties.list = l }
        if let d = rc["routing_penalties"].stringValue.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: NSNumber] {
            for (k, v) in o { routing[k] = v.doubleValue }
        }
        log.notice("[Flood] settings from \(from, privacy: .public): model=\(Cloud.modelName, privacy: .public) bands=\(Depth.marks.count) counties=\(Counties.list.count) routing=\(routing.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ","), privacy: .public)")
    }
}

// MARK: - Live summaries written by the liveFetch Cloud Function (regions/{fips}/live/summary)

struct CloudLive: Sendable {
    let fips: String
    let updated: Date?
    let alerts: [NWSAlert]
    let gauges: [String: (obs: TV?, crest: TV?, series: [TV])]
    let openShelters: [Int]
    let fromCache: Bool
}

@MainActor
@Observable
final class CloudStore {
    static let shared = CloudStore()
    private(set) var live: [String: CloudLive] = [:]
    private(set) var places: [SavedPlace] = []
    @ObservationIgnored private var listeners: [String: ListenerRegistration] = [:]
    @ObservationIgnored private var placesListener: ListenerRegistration?

    init() {
        if let d = UserDefaults.standard.data(forKey: "places.v1"), let p = try? JSONDecoder().decode([SavedPlace].self, from: d) { places = p }
    }

    var uid: String? { Cloud.enabled ? Auth.auth().currentUser?.uid : nil }

    /// Listen to the live summary of each county we care about. Firestore's offline cache keeps the last one.
    func watch(_ fips: Set<String>) {
        guard Cloud.enabled else { return }
        for f in fips where listeners[f] == nil {
            let t0 = Date()
            listeners[f] = Firestore.firestore().document("regions/\(f)/live/summary").addSnapshotListener { snap, err in
                if let err { log.error("[Flood] cloud live \(f, privacy: .public) listen failed: \((err as NSError).localizedDescription, privacy: .public)"); return }
                guard let snap, let x = snap.data() else { log.notice("[Flood] cloud live \(f, privacy: .public): no document (function not deployed yet?)"); return }
                let parsed = Self.parse(f, x, cache: snap.metadata.isFromCache)
                Task { @MainActor in
                    CloudStore.shared.live[f] = parsed
                    log.notice("[Flood] cloud live \(f, privacy: .public) alerts=\(parsed.alerts.count) gauges=\(parsed.gauges.count) open_shelters=\(parsed.openShelters.count) updated=\(parsed.updated.map { When.age($0) } ?? "?", privacy: .public) cache=\(parsed.fromCache) after \(When.ms(since: t0)) ms")
                    Store.shared.mergeCloud(parsed)
                }
            }
        }
    }

    nonisolated static func parse(_ fips: String, _ x: [String: Any], cache: Bool) -> CloudLive {
        func tv(_ a: Any?) -> TV? { guard let a = a as? [Any], a.count == 2, let t = a[0] as? String, let v = (a[1] as? NSNumber)?.doubleValue else { return nil }; return TV(t: t, v: v) }
        let alerts: [NWSAlert] = (x["alerts"] as? [[String: Any]] ?? []).map { a in
            func s(_ k: String) -> String? { a[k] as? String }
            return NWSAlert(id: s("id") ?? UUID().uuidString, event: s("event") ?? "", severity: s("severity"), urgency: nil, headline: s("headline") ?? "",
                            area: s("area") ?? "", ugc: a["ugc"] as? [String] ?? [], sent: s("sent"), effective: nil, onset: s("onset"),
                            expires: s("expires"), ends: s("ends"), sender: s("sender") ?? "", description: s("description") ?? "", instruction: s("instruction") ?? "")
        }
        var gauges: [String: (obs: TV?, crest: TV?, series: [TV])] = [:]
        for (lid, v) in x["gauges"] as? [String: [String: Any]] ?? [:] {
            gauges[lid] = (tv(v["obs"]), tv(v["crest"]), (v["obs_series"] as? [Any] ?? []).compactMap(tv))
        }
        let open = (x["shelters_open"] as? [[String: Any]] ?? []).compactMap { ($0["id"] as? NSNumber)?.intValue }
        return CloudLive(fips: fips, updated: When.parse(x["updated_at"] as? String), alerts: alerts, gauges: gauges, openShelters: open, fromCache: cache)
    }

    // MARK: saved places (users/{uid}/places), kept on the phone too

    func save(name: String, at p: Pt) {
        let fips = Counties.at(p)?.fips
        let place = SavedPlace(id: UUID().uuidString, name: name, lat: p.y, lon: p.x, fips: fips, created: Date())
        places.append(place)
        persist()
        log.notice("[Flood] place saved \(name, privacy: .public) county=\(fips ?? "none", privacy: .public)")
        if let uid {
            Firestore.firestore().document("users/\(uid)/places/\(place.id)").setData([
                "name": name, "lat": p.y, "lon": p.x, "fips": fips ?? "", "created_at": FieldValue.serverTimestamp()]) { err in
                if let err { log.error("[Flood] place write failed: \((err as NSError).localizedDescription, privacy: .public)") }
            }
        }
        PackManager.shared.refresh(reason: "place saved")
    }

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
                                  created: (x["created_at"] as? Timestamp)?.dateValue() ?? Date())
            }
            Task { @MainActor in
                let s = CloudStore.shared
                var byId = Dictionary(uniqueKeysWithValues: s.places.map { ($0.id, $0) })
                for r in remote { byId[r.id] = r }
                s.places = byId.values.sorted { $0.created < $1.created }
                s.persist()
                log.notice("[Flood] places synced n=\(s.places.count)")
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
    var point: Pt { Pt(x: lon, y: lat) }
}

// MARK: - County packs (Cloud Storage packs/<fips>/v<n>/..., manifest mirrored in Firestore packs/{fips})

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
}

@MainActor
@Observable
final class PackManager {
    static let shared = PackManager()
    private(set) var installed: [String: PackManifest] = [:]
    private(set) var downloading: Set<String> = []
    private(set) var lastNote = ""
    @ObservationIgnored private var lastCheck: [String: Date] = [:]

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
        if !installed.isEmpty { log.notice("[Flood] packs on phone: \(self.installed.values.map { "\($0.fips) v\($0.version) \($0.total_bytes / 1024) KB" }.joined(separator: ", "), privacy: .public)") }
    }

    var regions: [Region] { installed.values.sorted { $0.fips < $1.fips }.map { Region(id: $0.rid, name: $0.name, bbox: $0.bbox, state: String($0.name.suffix(2))) } }

    /// Counties to keep on the phone: home (GPS), saved places, and any county under an active flood warning.
    func wanted() -> [String: String] {
        var w: [String: String] = [:]
        if let g = Store.shared.gpsPoint, let c = Counties.at(g) { w[c.fips] = "home" }
        for p in CloudStore.shared.places { if let f = p.fips { w[f] = w[f] ?? "saved place" } }
        for c in Counties.list where Store.shared.warningCounties.contains(c.fips) { w[c.fips] = "flood warning" }
        return w
    }

    /// Weekly check, or immediately for a warning / new saved place.
    func refresh(reason: String, force: Bool = false) {
        guard Cloud.enabled else { return }
        let days = RemoteConfig.remoteConfig()["pack_refresh_days"].numberValue.doubleValue
        for (fips, why) in wanted() {
            let stale = Date().timeIntervalSince(lastCheck[fips] ?? .distantPast) > max(1, days) * 86_400
            if force || installed[fips] == nil || stale || why == "flood warning" && lastCheck[fips] == nil {
                Task { await ensure(fips, reason: "\(reason): \(why)") }
            }
        }
    }

    /// Download (or update) one county pack: Firestore manifest -> Storage files -> sha256 check -> install.
    @discardableResult
    func ensure(_ fips: String, reason: String) async -> Bool {
        guard Cloud.enabled, !downloading.contains(fips) else { return false }
        downloading.insert(fips)
        defer { downloading.remove(fips) }
        lastCheck[fips] = Date()
        let t0 = Date()
        do {
            let snap = try await Firestore.firestore().document("packs/\(fips)").getDocument()
            guard let x = snap.data(), let v = (x["version"] as? NSNumber)?.intValue, let prefix = x["prefix"] as? String else {
                lastNote = "No pack published for \(fips) yet"
                log.notice("[Flood] pack \(fips, privacy: .public): no manifest in Firestore (\(reason, privacy: .public))")
                return false
            }
            if let cur = installed[fips], cur.version >= v { log.notice("[Flood] pack \(fips, privacy: .public) v\(v) already on phone"); return true }
            let filesAny = x["files"] as? [String: [String: Any]] ?? [:]
            let dir = Self.root.appendingPathComponent("\(fips)/v\(v)", isDirectory: true)
            let tmp = Self.root.appendingPathComponent("\(fips)/.v\(v)-tmp", isDirectory: true)
            try? FileManager.default.removeItem(at: tmp)
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            log.notice("[Flood] pack \(fips, privacy: .public) v\(v) download start: \(filesAny.count) files (\(reason, privacy: .public))")
            var bytes = 0
            for name in filesAny.keys.sorted() + ["manifest.json"] {
                let dest = tmp.appendingPathComponent(name)
                _ = try await Storage.storage().reference(withPath: prefix + name).writeAsync(toFile: dest)
                let data = try Data(contentsOf: dest)
                bytes += data.count
                if let want = filesAny[name]?["sha256"] as? String {
                    let got = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    guard got == want else { throw NSError(domain: "pack", code: 1, userInfo: [NSLocalizedDescriptionKey: "sha256 mismatch for \(name)"]) }
                }
            }
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.moveItem(at: tmp, to: dir)
            let m = try JSONDecoder().decode(PackManifest.self, from: Data(contentsOf: dir.appendingPathComponent("manifest.json")))
            installed[fips] = m
            Pack.extraDirs = installed.values.map { Self.root.appendingPathComponent("\($0.fips)/v\($0.version)") }
            lastNote = "\(m.name) pack v\(v) saved on this phone"
            log.notice("[Flood] pack \(fips, privacy: .public) v\(v) installed \(m.files.count) files \(bytes / 1024) KB in \(When.ms(since: t0)) ms")
            Store.shared.packInstalled(m)
            return true
        } catch {
            lastNote = "Pack \(fips) download failed"
            log.error("[Flood] pack \(fips, privacy: .public) failed after \(When.ms(since: t0)) ms: \((error as NSError).localizedDescription, privacy: .public)")
            return false
        }
    }
}

// MARK: - Silent check-and-refresh (no push, no notifications: user decision)

/// On app open / foreground, in a silent BGAppRefreshTask, and with FLOOD_DEMO_BGREFRESH=1: read the live
/// summaries for the saved places' counties (Firestore, else NWS directly), and when a new flood warning or
/// watch covers one, refresh that county's pack. The result shows as an in-app banner, never a notification.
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
                t.expirationHandler = { log.notice("[Flood] bg refresh expired") }
                let ok = await Watcher.shared.check(reason: "background")
                t.setTaskCompleted(success: ok)
            }
        }
        log.notice("[Flood] bg refresh registered=\(ok)")
    }

    nonisolated static func schedule() {
        let r = BGAppRefreshTaskRequest(identifier: taskId)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 20 * 60)
        do { try BGTaskScheduler.shared.submit(r); log.notice("[Flood] bg refresh scheduled (earliest 20 min)") }
        catch { log.error("[Flood] bg refresh schedule failed: \((error as NSError).localizedDescription, privacy: .public)") }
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
        var source = "nws"
        if Cloud.enabled {
            for f in Set(places.map(\.fips)) {
                if let snap = try? await Firestore.firestore().document("regions/\(f)/live/summary").getDocument(), let x = snap.data() {
                    let live = CloudStore.parse(f, x, cache: snap.metadata.isFromCache)
                    byCounty[f] = live.alerts
                    Store.shared.mergeCloud(live)
                    source = "firestore"
                }
            }
        }
        if byCounty.isEmpty, let a = await Live.fetchAlerts() {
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
        log.notice("[Flood] bg refresh reason=\(reason, privacy: .public) source=\(source, privacy: .public) counties=\(byCounty.keys.sorted().joined(separator: ","), privacy: .public) warnings=\(warnings) new=\(lines.count) packs refreshed=[\(refreshed.joined(separator: ","), privacy: .public)] ms=\(When.ms(since: t0))")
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
