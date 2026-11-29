import SwiftUI
import CoreLocation

// "Download this area": for a place outside the county packs, the phone itself fetches the FEMA flood zones and base
// flood elevation lines for a box around it, while online, from FEMA's public National Flood Hazard Layer service, and
// writes them in the pack's own file format (zones_<id>.json, bfe_<id>.json). Everything that reads a county pack
// (the Depth tab, Ask, the zone polygons on the map) then reads it with no network.
// It also saves a ground elevation grid for the box (USGS 3DEP), so depth = flood elevation - ground works anywhere in it.
// What an area does NOT have: the offline street map and the road graph for routes.

struct AreaInfo: Codable, Sendable, Identifiable, Hashable {
    let id: String
    var name: String
    let bbox: [Double]          // west, south, east, north
    let fetched: String
    let zones: Int
    let lines: Int
    let bytes: Int
    /// false when FEMA had more polygons in the box than the page limit: the area is saved but not whole.
    let complete: Bool
    /// true when the area carries a ground grid. Areas saved by the first build have none and are replaced on the next save.
    var grid: Bool? = nil
    var region: Region { Region(id: id, name: name, bbox: bbox, state: "") }
}

@MainActor
@Observable
final class AreaManager {
    static let shared = AreaManager()
    private(set) var areas: [AreaInfo] = []
    /// Progress line while a download runs.
    private(set) var busy: String?
    private(set) var note = ""
    /// While a download runs: the box being fetched (west, south, east, north), how far along it is (0...1), and the stages.
    private(set) var box: [Double]?
    private(set) var progress = 0.0
    private(set) var zonesSoFar = 0
    private(set) var stage = 0              // 1 flood zones, 2 flood elevations, 3 ground heights, 4 saving, 5 done
    /// The area that was just saved (the card shows its done state until the spot changes).
    private(set) var lastSaved: AreaInfo?
    /// A flyover of a saved area is running (the card steps aside).
    var flying = false
    func area(at p: Pt) -> AreaInfo? { areas.first { $0.region.contains(lon: p.x, lat: p.y) } }
    @ObservationIgnored private var stageAt = Date.distantPast
    /// Each stage stays on screen for at least 1.2 s, so a fast download can still be read.
    func step(_ stage: Int, _ progress: Double, zones: Int? = nil) async {
        if stage != self.stage {
            let wait = 1.2 - Date().timeIntervalSince(stageAt)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            stageAt = Date()
        }
        self.stage = stage; self.progress = max(self.progress, progress); if let zones { zonesSoFar = zones }
    }

    nonisolated static let service = "https://hazards.fema.gov/arcgis/rest/services/public/NFHL/MapServer"
    /// Half-height of the box in degrees of latitude: about 3.3 km each way.
    nonisolated static let half = 0.03
    nonisolated static let page = 200
    nonisolated static let maxPages = 25

    static var root: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("areas", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    init() {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: Self.root.path)) ?? [] where !name.hasPrefix(".") {
            guard let d = try? Data(contentsOf: Self.root.appendingPathComponent(name).appendingPathComponent("area.json")),
                  let a = try? JSONDecoder().decode(AreaInfo.self, from: d) else { continue }
            areas.append(a)
        }
        areas.sort { $0.fetched < $1.fetched }
        publish()
        if !areas.isEmpty { flog.notice("[Flood] areas on phone: \(self.areas.map { "\(Priv.q($0.name)) \($0.zones) zones \($0.bytes / 1024) KB" }.joined(separator: ", "), privacy: .public)") }
    }

    var regions: [Region] { areas.map(\.region) }
    func covers(_ p: Pt) -> Bool { areas.contains { $0.region.contains(lon: p.x, lat: p.y) } }
    /// The spot is inside a saved area that has no ground grid (older format): depth cannot be worked out there until it is saved again.
    func needsUpdate(_ p: Pt) -> Bool { areas.contains { $0.region.contains(lon: p.x, lat: p.y) && $0.grid != true } }
    func removeAll() { for a in areas { remove(a.id) } }
    private func publish() { Pack.areaDirs = areas.map { Self.root.appendingPathComponent($0.id) } }

    static func id(for p: Pt) -> String {
        // two decimals (about 1 km): the folder name and the log do not pin down an address
        String(format: "area_%.2f_%.2f", p.y, p.x).replacingOccurrences(of: "-", with: "m").replacingOccurrences(of: ".", with: "p")
    }

    /// Fetch and save the area around a point. Returns true when it is on the phone.
    @discardableResult
    func download(around p: Pt, name: String, reason: String) async -> Bool {
        guard busy == nil else { return false }
        guard Store.shared.online else { note = "Offline. Connect once to download this area."; return false }
        let id = Self.id(for: p)
        let k = max(0.2, cos(p.y * .pi / 180))
        let bbox = [p.x - Self.half / k, p.y - Self.half, p.x + Self.half / k, p.y + Self.half]
        let short = name.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? name
        busy = "Downloading FEMA flood zones for this area…"
        note = ""
        box = bbox; progress = 0.03; zonesSoFar = 0; stage = 1; lastSaved = nil; stageAt = Date()
        defer { busy = nil; box = nil }
        // pull back to the whole box, north up, so the area being saved is what the map shows while it fills
        await MapCamera.shared.keyframe(.init(latitude: p.y, longitude: p.x), zoom: 12.3, pitch: 0, heading: 0, seconds: 1.2, label: "area box")
        let t0 = Date()
        flog.notice("[Flood] area \(id, privacy: .public) download start (\(reason, privacy: .public)) box=\(Priv.open ? bbox.map { String(format: "%.4f", $0) }.joined(separator: ",") : "(not logged)", privacy: .public)")
        let dir = Self.root.appendingPathComponent(id, isDirectory: true)
        let tmp = Self.root.appendingPathComponent(".\(id)-tmp", isDirectory: true)
        guard let got = await Self.fetch(bbox: bbox, id: id, into: tmp) else {
            note = "Download failed. FEMA's map service did not answer; try again."
            flog.error("[Flood] area \(id, privacy: .public) failed after \(When.ms(since: t0)) ms")
            return false
        }
        let info = AreaInfo(id: id, name: short.isEmpty ? "Downloaded area" : short, bbox: bbox, fetched: ISO8601DateFormatter().string(from: Date()),
                            zones: got.zones, lines: got.lines, bytes: got.bytes, complete: got.complete, grid: got.grid)
        do {
            try JSONEncoder().encode(info).write(to: tmp.appendingPathComponent("area.json"))
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.moveItem(at: tmp, to: dir)
        } catch {
            note = "Could not save the area on this phone."
            flog.error("[Flood] area \(id, privacy: .public) save failed: \((error as NSError).localizedDescription, privacy: .public)")
            return false
        }
        // an older area without a ground grid that covers this spot is replaced by the new one
        for old in areas where old.id != id && old.grid != true && old.region.contains(lon: p.x, lat: p.y) {
            try? FileManager.default.removeItem(at: Self.root.appendingPathComponent(old.id))
            flog.notice("[Flood] area \(old.id, privacy: .public) replaced (it had no ground grid)")
        }
        areas.removeAll { $0.id == id || ($0.grid != true && $0.region.contains(lon: p.x, lat: p.y)) }
        areas.append(info)
        publish()
        await step(5, 1)
        lastSaved = info
        note = "\(info.name): \(got.zones) flood zones saved on this phone (\(SavedInventory.mb(Int64(got.bytes))))." + (got.complete ? "" : " FEMA had more than the limit for one download: the area is partial.")
        flog.notice("[Flood] area \(id, privacy: .public) saved: \(got.zones) zones, \(got.lines) BFE lines, \(got.bytes / 1024) KB, complete=\(got.complete), ground_grid=\(got.grid), \(When.ms(since: t0)) ms")
        Store.shared.areaChanged(id)
        return true
    }

    func remove(_ id: String) {
        try? FileManager.default.removeItem(at: Self.root.appendingPathComponent(id))
        areas.removeAll { $0.id == id }
        publish()
        flog.notice("[Flood] area \(id, privacy: .public) removed")
        Store.shared.areaChanged(id)
    }

    // MARK: FEMA query (off the main actor)

    private struct GJ: Decodable {
        struct Props: Decodable { let FLD_ZONE: String?; let ZONE_SUBTY: String?; let STATIC_BFE: Double?; let DEPTH: Double?; let V_DATUM: String?; let ELEV: Double? }
        struct Geom: Decodable {
            var polys: [[[[Double]]]] = []      // polygons -> rings -> points
            var lines: [[[Double]]] = []
            enum K: String, CodingKey { case type, coordinates }
            init(from d: Decoder) throws {
                let c = try d.container(keyedBy: K.self)
                switch try c.decode(String.self, forKey: .type) {
                case "Polygon": polys = [try c.decode([[[Double]]].self, forKey: .coordinates)]
                case "MultiPolygon": polys = try c.decode([[[[Double]]]].self, forKey: .coordinates)
                case "LineString": lines = [try c.decode([[Double]].self, forKey: .coordinates)]
                case "MultiLineString": lines = try c.decode([[[Double]]].self, forKey: .coordinates)
                default: break
                }
            }
        }
        struct Feature: Decodable { let properties: Props?; let geometry: Geom? }
        struct Top: Decodable { let exceededTransferLimit: Bool? }
        let features: [Feature]
        let exceededTransferLimit: Bool?
        let properties: Top?
        var more: Bool { exceededTransferLimit == true || properties?.exceededTransferLimit == true }
    }
    private struct OutZone: Encodable { let z: String; let s: String; let k: String; let b: Double?; let d: Double?; let v: String; let r: [[[Double]]] }
    private struct OutZones: Encodable { let fetched: String; let source: String; let zones: [OutZone] }
    private struct OutLine: Encodable { let e: Double; let v: String; let c: [[Double]] }
    private struct OutLines: Encodable { let fetched: String; let source: String; let lines: [OutLine] }

    /// The same rule as tools/fetch_fema.py.
    nonisolated static func risk(_ zone: String, _ sub: String) -> String {
        let z = zone.uppercased(), s = sub.uppercased()
        if z.hasPrefix("V") { return "high_coastal" }
        if z.hasPrefix("A") { return s.contains("FLOODWAY") ? "floodway" : "high" }
        if z == "X" && s.contains("0.2") { return "moderate" }
        if z == "D" { return "undetermined" }
        if z == "OPEN WATER" { return "water" }
        return "minimal"
    }

    private nonisolated static func pages(layer: Int, fields: String, bbox: [Double], onPage: @Sendable (Int, Int) async -> Void = { _, _ in }) async -> (features: [GJ.Feature], complete: Bool)? {
        var out: [GJ.Feature] = []
        var offset = 0
        for n in 0 ..< maxPages {
            let q: [String: String] = [
                "where": "1=1", "geometry": bbox.map { String(format: "%.5f", $0) }.joined(separator: ","), "geometryType": "esriGeometryEnvelope",
                "inSR": "4326", "outSR": "4326", "spatialRel": "esriSpatialRelIntersects", "outFields": fields, "returnGeometry": "true",
                "geometryPrecision": "6", "maxAllowableOffset": "0.00002", "f": "geojson",
                "resultOffset": "\(offset)", "resultRecordCount": "\(page)",
            ]
            var data = await Live.get("\(service)/\(layer)/query", q, timeout: 90)
            if data == nil { try? await Task.sleep(for: .seconds(2)); data = await Live.get("\(service)/\(layer)/query", q, timeout: 90) }
            guard let data, let g = try? JSONDecoder().decode(GJ.self, from: data) else {
                flog.error("[Flood] area query layer \(layer) page \(n) failed")
                return nil
            }
            out += g.features
            flog.notice("[Flood] area query layer \(layer) page \(n): +\(g.features.count) (\(data.count / 1024) KB)")
            await onPage(n + 1, out.count)
            if !g.more || g.features.isEmpty { return (out, true) }
            offset += g.features.count
        }
        return (out, false)
    }

    private nonisolated static func fetch(bbox: [Double], id: String, into tmp: URL) async -> (zones: Int, lines: Int, bytes: Int, complete: Bool, grid: Bool)? {
        guard let zf = await pages(layer: 28, fields: "FLD_ZONE,ZONE_SUBTY,STATIC_BFE,DEPTH,V_DATUM", bbox: bbox, onPage: { page, count in
            await AreaManager.shared.step(1, min(0.6, 0.12 + 0.12 * Double(page)), zones: count)
        }) else { return nil }
        await AreaManager.shared.step(2, 0.65, zones: zf.features.count)
        // Base flood elevation lines are a help, not a need: a failure here leaves the list empty.
        let lf = await pages(layer: 16, fields: "ELEV,V_DATUM", bbox: bbox)
        func real(_ v: Double?) -> Double? { v.flatMap { $0 > -9000 ? $0 : nil } }
        var zones: [OutZone] = []
        for f in zf.features {
            guard let g = f.geometry, let p = f.properties else { continue }
            let zone = p.FLD_ZONE ?? "?", sub = p.ZONE_SUBTY ?? ""
            for rings in g.polys where (rings.first?.count ?? 0) >= 3 {
                zones.append(OutZone(z: zone, s: sub, k: risk(zone, sub), b: real(p.STATIC_BFE), d: real(p.DEPTH), v: p.V_DATUM ?? "", r: rings))
            }
        }
        var lines: [OutLine] = []
        for f in lf?.features ?? [] {
            guard let g = f.geometry, let e = real(f.properties?.ELEV) else { continue }
            for c in g.lines where c.count >= 2 { lines.append(OutLine(e: e, v: f.properties?.V_DATUM ?? "", c: c)) }
        }
        await AreaManager.shared.step(3, 0.72)
        // Ground for the whole box: one raw grid from the USGS 3DEP elevation service (metres NAVD88, 32-bit floats),
        // kept as the pack's own format (16-bit, 0.1 ft). Without it only the searched spot would have a ground level.
        let side = 440
        var grid: Data?
        let eq: [String: String] = ["bbox": bbox.map { String(format: "%.5f", $0) }.joined(separator: ","), "bboxSR": "4326", "imageSR": "4326",
                                    "size": "\(side),\(side)", "format": "bsq", "pixelType": "F32", "interpolation": "RSP_BilinearInterpolation", "f": "image"]
        if let raw = await Live.get("https://elevation.nationalmap.gov/arcgis/rest/services/3DEPElevation/ImageServer/exportImage", eq, timeout: 90), raw.count >= side * side * 4 {
            var out = Data(capacity: side * side * 2)
            var good = 0
            raw.withUnsafeBytes { p in
                for i in 0 ..< side * side {
                    let m = Float(bitPattern: UInt32(littleEndian: p.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)))
                    var v = Int16.min
                    if m.isFinite, m > -500, m < 9000 { v = Int16(max(-32000, min(32000, (Double(m) * 3.28084 * 10).rounded()))); good += 1 }
                    withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) }
                }
            }
            if good > side * side / 10 { grid = out }
            flog.notice("[Flood] area ground grid \(side)x\(side): \(raw.count / 1024) KB, \(good) cells with a value")
        } else { flog.error("[Flood] area ground grid not available") }
        await AreaManager.shared.step(4, 0.92)
        let now = ISO8601DateFormatter().string(from: Date())
        let source = "FEMA National Flood Hazard Layer, \(service) layers 28 + 16, downloaded on this phone"
        do {
            try? FileManager.default.removeItem(at: tmp)
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            let zd = try JSONEncoder().encode(OutZones(fetched: now, source: source, zones: zones))
            let ld = try JSONEncoder().encode(OutLines(fetched: now, source: source, lines: lines))
            try zd.write(to: tmp.appendingPathComponent("zones_\(id).json"))
            try ld.write(to: tmp.appendingPathComponent("bfe_\(id).json"))
            var extra = 0
            if let grid {
                let resM = Int(((bbox[3] - bbox[1]) * 110_540 / Double(side)).rounded())
                let head: [String: Any] = ["w": side, "h": side, "bbox": bbox, "scale": 0.1, "res_m": resM, "fetched": now, "source": "USGS 3DEP elevation service, downloaded on this phone"]
                try JSONSerialization.data(withJSONObject: head).write(to: tmp.appendingPathComponent("elev_\(id).json"))
                try grid.write(to: tmp.appendingPathComponent("elev_\(id).bin"))
                extra = grid.count
            }
            return (zones.count, lines.count, zd.count + ld.count + extra, zf.complete && (lf?.complete ?? true), grid != nil)
        } catch {
            flog.error("[Flood] area write failed: \((error as NSError).localizedDescription, privacy: .public)")
            return nil
        }
    }
}

/// The button shown wherever a place has no offline data: on the search chip, on the Depth card, in Saved for offline.
struct AreaDownloadButton: View {
    let store: Store
    var compact = false
    var body: some View {
        let am = AreaManager.shared
        VStack(alignment: .leading, spacing: 6) {
            if let b = am.busy {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(b).font(.subheadline.weight(.semibold)) }
            } else if let p = store.point {
                Button {
                    Task { await am.download(around: p, name: store.spotLabel, reason: "button") }
                } label: {
                    Label(am.needsUpdate(p) ? "Update this area" : compact ? "Save for offline" : "Download this area for offline", systemImage: "arrow.down.circle.fill")
                        .font(compact ? .subheadline.weight(.semibold) : .headline)
                        .padding(.horizontal, compact ? 12 : 16).frame(height: compact ? 34 : 48).frame(maxWidth: compact ? nil : .infinity)
                        .foregroundStyle(.white).background(Theme.orange, in: .capsule)
                }
                .buttonStyle(.plain)
                .disabled(!store.online)
                .opacity(store.online ? 1 : 0.5)
                if !store.online { Text("Offline now. Connect once and the flood zones for this area are saved on the phone.").font(.footnote).foregroundStyle(.secondary) }
            }
            if !am.note.isEmpty && !compact { Text(am.note).font(.footnote.weight(.semibold)).foregroundStyle(.secondary) }
        }
    }
}

/// The card at the bottom of the map for a place that is not saved yet: what you get, one large button, the download
/// as it happens (ring, stages, the box filling on the map), and the done state with a flyover of what was saved.
struct AreaSaveCard: View {
    let store: Store
    var body: some View {
        let am = AreaManager.shared
        if let p = store.point {
            let saved = am.lastSaved.flatMap { $0.region.contains(lon: p.x, lat: p.y) ? $0 : nil }
            let needs = store.report?.region == nil || am.needsUpdate(p)
            if am.busy != nil { downloading(am) }
            else if let a = saved { done(a) }
            else if needs, MapUI.shared.searchPicked != nil || store.report?.region == nil { offer(am, p) }
        }
    }

    func shell<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 12) { content() }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: .rect(cornerRadius: 26))
            .shadow(color: .black.opacity(0.12), radius: 18, y: 6)
    }

    func offer(_ am: AreaManager, _ p: Pt) -> some View {
        shell {
            Text(am.needsUpdate(p) ? "Update this area" : "Save this area for offline").font(.title2.weight(.bold))
            Text(Priv.open ? store.spotLabel : (MapUI.shared.searchPicked ?? "This place")).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            HStack(spacing: 14) {
                Label("Flood zones", systemImage: "square.3.layers.3d")
                Label("Ground heights", systemImage: "mountain.2")
                Label("about 3 MB", systemImage: "internaldrive")
            }.font(.caption.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            Button { Task { await am.download(around: p, name: MapUI.shared.searchPicked ?? store.spotLabel, reason: "card") } } label: {
                Label("Save for offline", systemImage: "arrow.down.circle.fill").font(.headline).frame(maxWidth: .infinity, minHeight: 52)
                    .foregroundStyle(.white).background(Theme.orange, in: .rect(cornerRadius: 16))
            }.buttonStyle(.plain).disabled(!store.online).opacity(store.online ? 1 : 0.5)
            if !store.online { Text("No connection now. Connect once and it is saved on the phone.").font(.footnote).foregroundStyle(.secondary) }
            else if !am.note.isEmpty { Text(am.note).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    func stageRow(_ n: Int, _ title: String, _ detail: String, _ am: AreaManager) -> some View {
        HStack(spacing: 10) {
            Group {
                if am.stage > n { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                else if am.stage == n { ProgressView().controlSize(.small) }
                else { Image(systemName: "circle").foregroundStyle(.tertiary) }
            }.frame(width: 22)
            Text(title).font(.subheadline.weight(am.stage >= n ? .semibold : .regular)).foregroundStyle(am.stage >= n ? Color.primary : Color.secondary)
            Spacer()
            Text(detail).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    func downloading(_ am: AreaManager) -> some View {
        shell {
            HStack(spacing: 16) {
                ZStack {
                    Circle().stroke(Color.primary.opacity(0.1), lineWidth: 7)
                    Circle().trim(from: 0, to: am.progress).stroke(Theme.orange, style: StrokeStyle(lineWidth: 7, lineCap: .round)).rotationEffect(.degrees(-90))
                        .animation(.easeInOut(duration: 0.5), value: am.progress)
                    Text("\(Int(am.progress * 100))%").font(.subheadline.weight(.bold).monospacedDigit())
                }.frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Saving this area").font(.title3.weight(.bold))
                    Text("Straight from FEMA and USGS to this phone").font(.footnote).foregroundStyle(.secondary)
                }
            }
            stageRow(1, "Flood zones", am.zonesSoFar > 0 ? "\(am.zonesSoFar)" : "", am)
            stageRow(2, "Flood elevations", "", am)
            stageRow(3, "Ground heights", "", am)
            stageRow(4, "Saving on the phone", "", am)
        }
    }

    func done(_ a: AreaInfo) -> some View {
        shell {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 40)).foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Saved on this phone").font(.title3.weight(.bold))
                    Text("\(a.zones) flood zones · ground heights · \(SavedInventory.mb(Int64(a.bytes))) · works with no signal").font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                Button { Task { await AreaFlyover.run(a, store: store) } } label: {
                    Label("Fly over it", systemImage: "airplane").font(.headline).frame(maxWidth: .infinity, minHeight: 48)
                        .foregroundStyle(.white).background(Theme.orange, in: .rect(cornerRadius: 14))
                }.buttonStyle(.plain)
                Button { MapUI.shared.goTab = 1 } label: {
                    Label("Depth here", systemImage: "water.waves").font(.headline).frame(maxWidth: .infinity, minHeight: 48)
                        .background(Color.primary.opacity(0.08), in: .rect(cornerRadius: 14))
                }.buttonStyle(.plain)
            }
        }
    }
}

/// A flight across a saved area: out to the whole box, a tilted pass along it, then down to the spot, then the Depth tab.
enum AreaFlyover {
    @MainActor static func run(_ a: AreaInfo, store: Store, thenDepth: Bool = true) async {
        guard !AreaManager.shared.flying else { return }
        AreaManager.shared.flying = true
        defer { AreaManager.shared.flying = false }
        let b = a.bbox, cam = MapCamera.shared
        let mid = CLLocationCoordinate2D(latitude: (b[1] + b[3]) / 2, longitude: (b[0] + b[2]) / 2)
        func at(_ fx: Double, _ fy: Double) -> CLLocationCoordinate2D { .init(latitude: b[1] + (b[3] - b[1]) * fy, longitude: b[0] + (b[2] - b[0]) * fx) }
        flog.notice("[Flood] area flyover start \(a.id, privacy: .public) zones=\(a.zones) online=\(store.online)")
        await cam.keyframe(mid, zoom: 12.6, pitch: 0, heading: 0, seconds: 2.2, fly: true, label: "area overview")
        try? await Task.sleep(for: .seconds(0.8))
        // headings stay within 45 degrees of north: the street labels are part of the map picture and would turn upside down
        await cam.keyframe(at(0.30, 0.30), zoom: 14.2, pitch: 55, heading: -25, seconds: 3.0, label: "area pass 1")
        await cam.keyframe(at(0.68, 0.60), zoom: 14.4, pitch: 58, heading: 35, seconds: 4.5, timing: .linear, label: "area pass 2")
        let spot = store.point.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) } ?? mid
        await cam.keyframe(spot, zoom: 16.2, pitch: 50, heading: 0, seconds: 3.5, label: "area spot")
        try? await Task.sleep(for: .seconds(1.5))
        flog.notice("[Flood] area flyover done")
        if thenDepth { MapUI.shared.goTab = 1 }
    }
}

// FLOOD_DEMO_AREA=1: once the spot is set (FLOOD_DEMO_SEARCH or the saved spot), download its area with no tap and log it.
enum AreaDemo {
    @MainActor static func run() async {
        // FLOOD_DEMO_AREA_FRESH=1: forget every saved area first (a clean run for a recording)
        if ProcessInfo.processInfo.environment["FLOOD_DEMO_AREA_FRESH"] == "1" {
            flog.notice("[Flood] FLOOD_DEMO_AREA_FRESH: removing \(AreaManager.shared.areas.count) saved areas")
            AreaManager.shared.removeAll()
        }
        guard ProcessInfo.processInfo.environment["FLOOD_DEMO_AREA"] == "1" else {
            // FLOOD_DEMO_AREA_FLYOVER=1 alone (for the offline take): fly over the saved area that covers the remembered spot
            if ProcessInfo.processInfo.environment["FLOOD_DEMO_AREA_FLYOVER"] == "1" {
                try? await Task.sleep(for: .seconds(6))
                if let p = Store.shared.point, let a = AreaManager.shared.area(at: p) { await AreaFlyover.run(a, store: Store.shared) }
                else { flog.error("[Flood] FLOOD_DEMO_AREA_FLYOVER: no saved area at the remembered spot") }
            }
            return
        }
        let wait = Double(ProcessInfo.processInfo.environment["FLOOD_DEMO_AREA_WAIT"] ?? "") ?? 12
        try? await Task.sleep(for: .seconds(wait))
        let s = Store.shared
        guard let p = s.point else { flog.error("[Flood] FLOOD_DEMO_AREA: no spot set"); return }
        if s.region(for: p) != nil, !AreaManager.shared.needsUpdate(p) { flog.notice("[Flood] FLOOD_DEMO_AREA: this spot already has offline data (\(s.region(for: p)?.id ?? "", privacy: .public))"); return }
        let ok = await AreaManager.shared.download(around: p, name: s.spotLabel, reason: "demo flag")
        try? await Task.sleep(for: .seconds(3))
        let r = s.report
        if ok, ProcessInfo.processInfo.environment["FLOOD_DEMO_AREA_FLYOVER"] == "1", let a = AreaManager.shared.lastSaved {
            try? await Task.sleep(for: .seconds(3.5))      // the done card, on screen
            await AreaFlyover.run(a, store: s)
        }
        flog.notice("[Flood] FLOOD_DEMO_AREA result ok=\(ok) online=\(s.online) region=\(r?.region?.id ?? "none", privacy: .public) zone=\(r?.zone?.zone ?? "none", privacy: .public) ground=\(r?.ground.map { String(format: "%.1f ft", $0.ft) } ?? "none", privacy: .public) note=\(Priv.q(AreaManager.shared.note), privacy: .public)")
    }
}
