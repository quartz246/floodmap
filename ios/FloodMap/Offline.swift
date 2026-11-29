import SwiftUI
import FirebaseFirestore

/// What is saved on this phone for a power, network or Wi-Fi outage, read from disk each time the screen opens:
/// files built into the app, county packs downloaded from Firebase Hosting, the offline street map, the last
/// live feeds, and the Firestore offline cache of saved places.
struct SavedRow: Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String
    let bytes: Int64
    let files: Int
}

enum SavedInventory {
    static func size(_ u: URL) -> Int64 { Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }

    /// All regular files under a folder (recursive).
    static func files(_ dir: URL?) -> [URL] {
        guard let dir, let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return [] }
        return e.compactMap { $0 as? URL }.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    }

    /// The data date written inside a file ("fetched" or "built_at" near the top), never the file's copy time.
    static func asOf(_ u: URL) -> Date? {
        guard let h = try? FileHandle(forReadingFrom: u) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 16_384) else { return nil }
        let s = String(decoding: d, as: UTF8.self)
        for key in ["fetched", "built_at"] {
            guard let re = try? NSRegularExpression(pattern: "\"\(key)\"\\s*:\\s*\"([^\"]+)\""),
                  let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let r = Range(m.range(at: 1), in: s) else { continue }
            if let d = When.parse(String(s[r])) { return d }
        }
        return nil
    }

    static func mb(_ b: Int64) -> String { b >= 1_000_000 ? String(format: "%.1f MB", Double(b) / 1_000_000) : String(format: "%.0f KB", Double(b) / 1000) }

    static let groups: [(id: String, title: String, prefixes: [String])] = [
        ("zones", "FEMA flood zones + base flood elevations", ["zones_", "bfe_"]),
        ("elev", "Ground elevation (USGS 3DEP)", ["elev_"]),
        ("roads", "Road graphs + street search (OpenStreetMap)", ["roads_", "search_"]),
        ("inund", "Forecast-water maps (NOAA coastal, NWS river)", ["inund_"]),
        ("shelters", "Shelters (FEMA) with flood check", ["shelters"]),
        ("gauges", "River + tide gauges (last saved copy)", ["gauges", "tides"]),
        ("alerts", "NWS flood alerts (last saved copy)", ["alerts", "national"]),
        ("other", "Outlines, places, states, guidance", [""]),
    ]

    /// Group a folder's files; as-of = the oldest data date among the group's dated files.
    static func grouped(_ urls: [URL], idPrefix: String) -> [SavedRow] {
        var left = urls
        var out: [SavedRow] = []
        for g in groups {
            let mine = left.filter { u in g.prefixes.contains { u.lastPathComponent.hasPrefix($0) } }
            left.removeAll { mine.contains($0) }
            guard !mine.isEmpty else { continue }
            let dated = mine.filter { $0.pathExtension == "json" }.compactMap(asOf)
            let asOf = dated.min().map { "as of \(When.short($0)) (\(When.age($0)))" } ?? "date not stored in these files"
            out.append(SavedRow(id: "\(idPrefix)-\(g.id)", title: g.title, detail: asOf, bytes: mine.map(size).reduce(0, +), files: mine.count))
        }
        return out
    }

    static let basemapNames = ["us": "USA overview (z0-7)", "c42101": "Philadelphia County", "c34017": "Hudson County (Hoboken)",
                               "c34009": "Cape May County (Ocean City)", "c34035": "Somerset County (Manville)",
                               "c36061": "New York County (Manhattan)"]

    static func basemap() -> [SavedRow] {
        let all = files(Basemap.dir)
        var out: [SavedRow] = all.filter { $0.pathExtension == "pmtiles" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { u in
            let key = u.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "basemap_", with: "")
            return SavedRow(id: "map-\(key)", title: "Street map: \(basemapNames[key] ?? key)", detail: "PMTiles, OpenStreetMap via Protomaps", bytes: size(u), files: 1)
        }
        let rest = all.filter { $0.pathExtension != "pmtiles" }
        if !rest.isEmpty { out.append(SavedRow(id: "map-style", title: "Map style, fonts, icons", detail: "", bytes: rest.map(size).reduce(0, +), files: rest.count)) }
        return out
    }

    @MainActor static func downloaded() -> [SavedRow] {
        PackManager.shared.installed.values.sorted { $0.fips < $1.fips }.map { m in
            let dir = PackManager.root.appendingPathComponent("\(m.fips)/v\(m.version)")
            let fs = files(dir)
            let got = (try? dir.appendingPathComponent("manifest.json").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            let when = got.map { "downloaded \(When.short($0))" } ?? "download time unknown"
            return SavedRow(id: "pack-\(m.fips)", title: "\(m.name) · pack v\(m.version)", detail: "\(when) · sha256 checked",
                            bytes: fs.map(size).reduce(0, +), files: fs.count)
        }
    }
}

struct SavedOfflineView: View {
    let store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var builtIn: [SavedRow] = []
    @State private var maps: [SavedRow] = []
    @State private var cacheCount: Int?
    @State private var cacheNote = ""

    var body: some View {
        let pm = PackManager.shared
        let packs = SavedInventory.downloaded()
        let total = (builtIn + maps + packs).map(\.bytes).reduce(0, +)
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(SavedInventory.mb(total)) saved on this phone").font(.title2.weight(.heavy))
                        Text("Saved while online. Works with no network.")
                            .font(.subheadline)
                        Label(store.online ? "Online" : "Offline · all of this still works", systemImage: store.online ? "wifi" : "wifi.slash")
                            .font(.subheadline.weight(.bold)).foregroundStyle(store.online ? Color.primary : Color.warn)
                    }
                }
                Section("County packs downloaded (Firebase Hosting)") {
                    if packs.isEmpty { Text("None yet. Built-in areas work offline.").font(.subheadline) }
                    ForEach(packs) { row($0) }
                    if !pm.downloading.isEmpty { ProgressView("Downloading \(pm.downloading.sorted().joined(separator: ", "))… checking sha256") }
                    if !pm.lastNote.isEmpty { Text(pm.lastNote).font(.subheadline.weight(.semibold)).foregroundStyle(.green) }
                    Button("Update packs now") {
                        let f = store.point.flatMap { Counties.at($0)?.fips }
                        let all = Set(pm.wanted().keys).union(f.map { [$0] } ?? [])
                        for fips in all.sorted() { Task { await pm.ensure(fips, reason: "saved screen", reinstall: true) } }
                    }
                    .disabled(!store.online || !pm.downloading.isEmpty)
                }
                Section("Areas you downloaded (FEMA flood zones)") {
                    let am = AreaManager.shared
                    if am.areas.isEmpty { Text("None yet. Search any US address, then tap Download this area.").font(.subheadline) }
                    ForEach(am.areas) { a in
                        row(SavedRow(id: a.id, title: a.name, detail: "\(a.zones) zones · saved \(When.parse(a.fetched).map(When.short) ?? "?")" + (a.complete ? "" : " · partial"), bytes: Int64(a.bytes), files: 2))
                            .swipeActions { Button("Remove", role: .destructive) { am.remove(a.id) } }
                    }
                    if let p = store.point, store.region(for: p) == nil { AreaDownloadButton(store: store) }
                    else if !am.note.isEmpty { Text(am.note).font(.footnote.weight(.semibold)).foregroundStyle(.secondary) }
                }
                Section("Built into the app") { ForEach(builtIn) { row($0) } }
                Section("Offline street map") { ForEach(maps) { row($0) } }
                Section("Live feeds (stop updating offline)") {
                    feed("NWS flood alerts", store.alerts?.fetched, store.alerts?.origin.rawValue)
                    feed("River + tide gauges", store.gauges?.fetched, store.gauges?.origin.rawValue)
                    Text("Offline: last saved copy, with its age.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Firestore offline cache") {
                    Text("Saved places: \(CloudStore.shared.places.count)").font(.subheadline)
                    if let c = cacheCount { Text("In Firestore cache: \(c)").font(.subheadline) }
                    if !cacheNote.isEmpty { Text(cacheNote).font(.caption).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Saved for offline")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task { await load() }
        .onChange(of: pm.installed.count) { _, _ in Task { await load() } }
    }

    func row(_ r: SavedRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(r.title).font(.subheadline.weight(.semibold))
                Spacer()
                Text(SavedInventory.mb(r.bytes)).font(.subheadline.monospacedDigit().weight(.bold))
            }
            Text("\(r.files) file\(r.files == 1 ? "" : "s")\(r.detail.isEmpty ? "" : " · \(r.detail)")").font(.caption).foregroundStyle(.secondary)
        }
    }

    func feed(_ name: String, _ at: Date?, _ origin: String?) -> some View {
        HStack {
            Text(name).font(.subheadline.weight(.semibold))
            Spacer()
            Text(at.map { "\(origin ?? "") · as of \(When.short($0)) (\(When.age($0)))" } ?? "none yet").font(.caption).foregroundStyle(.secondary)
        }
    }

    func load() async {
        let t0 = Date()
        let packDir = Bundle.main.resourceURL?.appendingPathComponent("pack", isDirectory: true)
        let b = await Task.detached { SavedInventory.grouped(SavedInventory.files(packDir), idPrefix: "app") }.value
        let m = await Task.detached { SavedInventory.basemap() }.value
        builtIn = b; maps = m
        if Cloud.enabled, let uid = CloudStore.shared.uid {
            do {
                let snap = try await Firestore.firestore().collection("users/\(uid)/places").getDocuments(source: .cache)
                cacheCount = snap.documents.count; cacheNote = "Cache up to 100 MB"
            } catch { cacheCount = nil; cacheNote = "Cache read failed: \((error as NSError).localizedDescription)" }
        } else { cacheNote = Cloud.enabled ? "Not signed in yet · kept on phone" : "Cloud off · kept on phone" }
        let packs = SavedInventory.downloaded()
        flog.notice("[Flood] saved-for-offline online=\(store.online) app=\(SavedInventory.mb(b.map(\.bytes).reduce(0, +)), privacy: .public) (\(b.map(\.files).reduce(0, +)) files) map=\(SavedInventory.mb(m.map(\.bytes).reduce(0, +)), privacy: .public) packs=[\(packs.map { "\($0.title) \(SavedInventory.mb($0.bytes)) \($0.files) files" }.joined(separator: "; "), privacy: .public)] places=\(CloudStore.shared.places.count) cache=\(cacheCount ?? -1) ms=\(When.ms(since: t0))")
        for r in b + m { flog.notice("[Flood] saved \(r.title, privacy: .public): \(SavedInventory.mb(r.bytes), privacy: .public), \(r.files) files, \(r.detail, privacy: .public)") }
    }
}
