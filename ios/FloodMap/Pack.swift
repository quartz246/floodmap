import Foundation
import CoreLocation

// MARK: - Offline data pack (bundled under Resources/pack, built by tools/*.py)

struct Region: Codable, Sendable, Identifiable, Hashable {
    let id: String
    let name: String
    let bbox: [Double]   // west, south, east, north
    let state: String
    func contains(lon: Double, lat: Double, pad: Double = 0) -> Bool {
        lon >= bbox[0] - pad && lon <= bbox[2] + pad && lat >= bbox[1] - pad && lat <= bbox[3] + pad
    }
    var center: CLLocationCoordinate2D { .init(latitude: (bbox[1] + bbox[3]) / 2, longitude: (bbox[0] + bbox[2]) / 2) }
}

struct Preset: Codable, Sendable, Identifiable, Hashable {
    let id, name, region: String
    let lon, lat: Double
    let zone: String?
    let county: String?
    /// USGS EPQS 1 m lidar ground pinned when the place was picked: the same value online and offline.
    let ground_1m: Double?
    let ground_at: String?
    let address: String?
    var coord: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}

struct FileInfo: Codable, Sendable { let fetched: String?; let source: String?; let bytes: Int }
struct Manifest: Codable, Sendable {
    let version: Int
    let regions: [Region]
    let presets: [Preset]
    let files: [String: FileInfo]
    let total_mb: Double
}

/// Plain lon/lat point (x = lon, y = lat).
struct Pt: Sendable, Hashable { let x, y: Double }

enum Risk: String, Sendable, CaseIterable {
    case floodway, high, high_coastal, moderate, minimal, undetermined, water

    var title: String {
        switch self {
        case .floodway: "HIGH RISK · FLOODWAY"
        case .high: "HIGH RISK"
        case .high_coastal: "HIGH RISK · COASTAL WAVES"
        case .moderate: "MODERATE RISK"
        case .minimal: "MINIMAL RISK"
        case .undetermined: "RISK NOT DETERMINED"
        case .water: "OPEN WATER"
        }
    }
    /// Draw order on the map: lower risk first, so high risk sits on top.
    var order: Int {
        switch self {
        case .water: 0
        case .minimal: 1
        case .undetermined: 2
        case .moderate: 3
        case .high: 4
        case .floodway: 5
        case .high_coastal: 6
        }
    }
}

struct Zone: Sendable {
    let zone: String        // FEMA FLD_ZONE: AE, VE, A, AO, X ...
    let subtype: String     // ZONE_SUBTY
    let risk: Risk
    let bfe: Double?        // STATIC_BFE, feet
    let depth: Double?      // DEPTH (AO zones), feet
    let datum: String       // V_DATUM, NAVD88 for these maps
    let rings: [[Pt]]       // first = outer, rest = holes
    let minX, minY, maxX, maxY: Double

    func contains(_ p: Pt) -> Bool {
        guard p.x >= minX, p.x <= maxX, p.y >= minY, p.y <= maxY, let outer = rings.first else { return false }
        guard Geo.inRing(p, outer) else { return false }
        for hole in rings.dropFirst() where Geo.inRing(p, hole) { return false }
        return true
    }
}

struct BFELine: Sendable { let elev: Double; let datum: String; let pts: [Pt] }

struct ElevGrid: Sendable {
    let w, h: Int
    let bbox: [Double]
    let scale: Double
    let resM: Int
    let fetched: Date?
    let source: String
    let data: [Int16]

    /// Bilinear sample in feet NAVD88; nil outside the grid or on no-data.
    func sample(lon: Double, lat: Double) -> Double? {
        let fx = (lon - bbox[0]) / (bbox[2] - bbox[0]) * Double(w) - 0.5
        let fy = (bbox[3] - lat) / (bbox[3] - bbox[1]) * Double(h) - 0.5
        guard fx >= -0.5, fy >= -0.5, fx <= Double(w) - 0.5, fy <= Double(h) - 0.5 else { return nil }
        let x0 = max(0, min(w - 2, Int(fx.rounded(.down)))), y0 = max(0, min(h - 2, Int(fy.rounded(.down))))
        let tx = min(1, max(0, fx - Double(x0))), ty = min(1, max(0, fy - Double(y0)))
        let v00 = data[y0 * w + x0], v01 = data[y0 * w + x0 + 1], v10 = data[(y0 + 1) * w + x0], v11 = data[(y0 + 1) * w + x0 + 1]
        if [v00, v01, v10, v11].contains(Int16.min) { return nil }
        let a = Double(v00) * (1 - tx) * (1 - ty) + Double(v01) * tx * (1 - ty)
        let b = Double(v10) * (1 - tx) * ty + Double(v11) * tx * ty
        return (a + b) * scale
    }
}

struct Outline: Sendable {
    var water: [[[Pt]]] = []
    var roads: [(kind: String, pts: [Pt])] = []
    var county: [[Pt]] = []
}

/// Everything the app knows about one demo region, loaded from the pack.
struct RegionData: Sendable {
    let region: Region
    let zones: [Zone]
    let bfe: [BFELine]
    let elev: ElevGrid?
    let outline: Outline
    let zonesFetched: Date?
    let zonesSource: String
    let elevCheck: ElevCheck?

    func zone(at p: Pt) -> Zone? {
        // Several polygons can overlap at edges; the highest-risk one wins.
        zones.filter { $0.contains(p) }.max { $0.risk.order < $1.risk.order }
    }
}

struct ElevCheck: Codable, Sendable { let n: Int; let median_abs_ft: Double; let p90_abs_ft: Double }

// MARK: - Snapshot feeds (also refreshed live by Live.swift)

/// [time, value] pairs as written by the pack builder.
struct TV: Codable, Sendable, Hashable {
    let t: String
    let v: Double
    init(t: String, v: Double) { self.t = t; self.v = v }
    init(from d: Decoder) throws {
        var c = try d.unkeyedContainer()
        t = try c.decode(String.self)
        v = try c.decode(Double.self)
    }
    func encode(to e: Encoder) throws { var c = e.unkeyedContainer(); try c.encode(t); try c.encode(v) }
    var date: Date? { When.parse(t) }
}

struct HiLo: Codable, Sendable, Hashable {
    let t: String; let v: Double; let type: String
    init(t: String, v: Double, type: String) { self.t = t; self.v = v; self.type = type }
    init(from d: Decoder) throws {
        var c = try d.unkeyedContainer()
        t = try c.decode(String.self); v = try c.decode(Double.self); type = (try? c.decode(String.self)) ?? ""
    }
    func encode(to e: Encoder) throws { var c = e.unkeyedContainer(); try c.encode(t); try c.encode(v); try c.encode(type) }
    var date: Date? { When.parse(t) }
}

struct Categories: Codable, Sendable, Hashable { var action, minor, moderate, major: Double? }
struct Impact: Codable, Sendable, Hashable { let stage: Double; let text: String }
struct Crest: Codable, Sendable, Hashable { let time: String; let stage: Double; var date: Date? { When.parse(time) } }
struct Series: Codable, Sendable, Hashable { var issued: String?; var data: [TV] }

enum FloodCategory: String, Sendable, Comparable {
    case none = "no_flooding", action, minor, moderate, major, unknown
    var label: String {
        switch self {
        case .none: "No flooding"
        case .action: "Action stage"
        case .minor: "Minor flooding"
        case .moderate: "Moderate flooding"
        case .major: "Major flooding"
        case .unknown: "No flood stages set"
        }
    }
    private var rank: Int {
        let m: [FloodCategory: Int] = [.unknown: -1, .none: 0, .action: 1, .minor: 2, .moderate: 3, .major: 4]
        return m[self] ?? -1
    }
    static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
}

struct Gauge: Codable, Sendable, Identifiable, Hashable {
    let lid: String
    let name: String
    let lat, lon: Double
    let wfo: String?
    let unit: String
    let categories: Categories
    let navd88_offset: Double?
    let datum_method: String
    let tidal: Bool
    let impacts: [Impact]
    let crests: [Crest]
    var observed: Series
    var forecast: Series
    let obs_category: String?
    let fcst_category: String?
    var id: String { lid }
    var coord: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }

    var latest: TV? { observed.data.last }
    /// Highest forecast point from now on (past forecast points are ignored).
    func crest(after now: Date = Date()) -> TV? {
        forecast.data.filter { ($0.date ?? .distantPast) >= now.addingTimeInterval(-1800) }.max { $0.v < $1.v }
    }
    func category(of stage: Double?) -> FloodCategory {
        guard let s = stage else { return .unknown }
        let c = categories
        if c.action == nil && c.minor == nil { return .unknown }
        if let m = c.major, s >= m { return .major }
        if let m = c.moderate, s >= m { return .moderate }
        if let m = c.minor, s >= m { return .minor }
        if let m = c.action, s >= m { return .action }
        return .none
    }
    var worst: FloodCategory { max(category(of: latest?.v), category(of: crest()?.v)) }
    /// Water surface in feet NAVD88 for a stage, when the gauge datum is known.
    func navd88(_ stage: Double) -> Double? { navd88_offset.map { stage + $0 } }
}

struct GaugeFile: Codable, Sendable {
    var fetched: String
    var source: String
    var regions: [String: [String]]
    var gauges: [String: Gauge]
}

struct TideStation: Codable, Sendable, Identifiable, Hashable {
    let id, name: String
    let regions: [String]
    let lat, lon: Double
    let datum: String
    let thresholds_navd88: [String: Double]
    let mhhw_navd88: Double?
    var observed: [TV]
    var hilo: [HiLo]
    let error: String?
    var coord: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
    var nextHigh: HiLo? { hilo.first { $0.type == "H" && ($0.date ?? .distantPast) > Date() } }
    func category(_ v: Double) -> FloodCategory {
        let t = thresholds_navd88
        if let m = t["nws_major"], v >= m { return .major }
        if let m = t["nws_moderate"], v >= m { return .moderate }
        if let m = t["nws_minor"], v >= m { return .minor }
        return t.isEmpty ? .unknown : .none
    }
}

struct TideFile: Codable, Sendable { var fetched: String; var source: String; var stations: [TideStation] }

struct NWSAlert: Codable, Sendable, Identifiable, Hashable {
    let id, event: String
    let severity, urgency: String?
    let headline, area: String
    let ugc: [String]
    let sent, effective, onset, expires, ends: String?
    let sender, description, instruction: String
    var endDate: Date? { When.parse(ends) ?? When.parse(expires) }
    var isFlood: Bool { event.localizedCaseInsensitiveContains("flood") }
    var active: Bool { (endDate ?? .distantFuture) > Date() }
}

struct AlertFile: Codable, Sendable { var fetched: String; var source: String; var alerts: [NWSAlert] }

struct Shelter: Codable, Sendable, Identifiable, Hashable {
    let id: Int
    let name, address, city: String
    let state, zip: String?
    let lat, lon: Double
    var open: Bool
    let status: String?
    let capacity: Int?
    let ada, wheelchair, pets, generator, fp100, fp500, surge: String?
    let org: String
    let region: String
    /// Flood check from tools/annotate_shelters.py (docs/PACK_FORMAT.md §8); nil = not checked.
    var fld_zone: String? = nil
    var zone_sub: String? = nil
    var zone_risk: String? = nil
    var ground_1m: Double? = nil
    var bfe: Double? = nil
    var depth100: Double? = nil
    var coord: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
    /// In a FEMA high-risk zone (A/AE/AO/VE/floodway), or FEMA's own shelter record says floodplain/surge.
    var inFloodZone: Bool { ["high", "floodway", "high_coastal"].contains(zone_risk ?? "") }
    var inFloodplain: Bool { inFloodZone || fp100 == "YES" || surge == "YES" }
    /// "⚠ in flood zone AE" or nil.
    var zoneWarning: String? {
        guard inFloodZone, let z = fld_zone else { return fp100 == "YES" || surge == "YES" ? "⚠ FEMA lists this site in a flood or surge area" : nil }
        let d = depth100.map { $0 > 0.05 ? String(format: ", about %.1f ft deep in a 100-year flood", $0) : "" } ?? ""
        return "⚠ in flood zone \(z)\((zone_sub ?? "").uppercased().contains("FLOODWAY") ? " (floodway)" : "")\(d)"
    }
    var orgName: String? { org.trimmingCharacters(in: .whitespaces).isEmpty ? nil : org.capitalized }
    var title: String { name.capitalized }
    var addressLine: String { [address.capitalized, city.capitalized, state ?? ""].filter { !$0.isEmpty }.joined(separator: ", ") }
}

struct ShelterFile: Codable, Sendable { var fetched: String; var source: String; var shelters: [Shelter]; var open_now: Int }

struct Guidance: Codable, Sendable {
    let source: String
    let now, facts, driving, trapped, water: [String]
    var all: [String] {
        var out: [String] = now
        out.append(contentsOf: facts); out.append(contentsOf: driving); out.append(contentsOf: trapped); out.append(contentsOf: water)
        return out
    }
}

// MARK: - Loading

enum Pack {
    /// Downloaded county pack folders (searched before the bundle).
    nonisolated(unsafe) static var extraDirs: [URL] = []
    /// Areas the user downloaded on the phone (Area.swift): searched after the county packs.
    nonisolated(unsafe) static var areaDirs: [URL] = []

    static func url(_ name: String) -> URL? {
        for d in extraDirs + areaDirs {
            let u = d.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        return Bundle.main.url(forResource: base, withExtension: ext, subdirectory: "pack")
    }

    static func decode<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        guard let u = url(name) else { flog.error("[Flood] pack file missing: \(name, privacy: .public)"); return nil }
        do { return try JSONDecoder().decode(T.self, from: Data(contentsOf: u)) }
        catch { flog.error("[Flood] pack decode \(name, privacy: .public) failed: \(String(reflecting: error), privacy: .public)"); return nil }
    }

    static func manifest() -> Manifest? { decode(Manifest.self, "manifest.json") }

    private struct RawZone: Decodable { let z: String?; let s: String?; let k: String; let b: Double?; let d: Double?; let v: String?; let r: [[[Double]]] }
    private struct RawZones: Decodable { let fetched: String?; let source: String?; let zones: [RawZone] }
    private struct RawLine: Decodable { let e: Double; let v: String?; let c: [[Double]] }
    private struct RawLines: Decodable { let lines: [RawLine] }
    private struct RawRoad: Decodable { let k: String; let c: [[Double]] }
    private struct RawOutline: Decodable { let water: [[[[Double]]]]; let roads: [RawRoad]; let county: [[[Double]]] }
    private struct ElevHeader: Decodable { let w: Int; let h: Int; let bbox: [Double]; let scale: Double; let res_m: Int; let fetched: String?; let source: String }
    private struct ElevChecks: Decodable { let regions: [String: ElevCheck] }

    private static func pts(_ a: [[Double]]) -> [Pt] { a.compactMap { $0.count >= 2 ? Pt(x: $0[0], y: $0[1]) : nil } }

    /// Heavy (Philadelphia is ~3,500 polygons): call off the main thread.
    static func loadRegion(_ r: Region) -> RegionData {
        let t0 = Date()
        let rz = decode(RawZones.self, "zones_\(r.id).json")
        let zones: [Zone] = (rz?.zones ?? []).compactMap { z in
            let rings = z.r.map(pts)
            guard let outer = rings.first, outer.count >= 3 else { return nil }
            let xs = outer.map(\.x), ys = outer.map(\.y)
            return Zone(zone: z.z ?? "?", subtype: z.s ?? "", risk: Risk(rawValue: z.k) ?? .undetermined, bfe: z.b, depth: z.d,
                        datum: z.v ?? "", rings: rings, minX: xs.min()!, minY: ys.min()!, maxX: xs.max()!, maxY: ys.max()!)
        }
        let lines = (decode(RawLines.self, "bfe_\(r.id).json")?.lines ?? []).map { BFELine(elev: $0.e, datum: $0.v ?? "", pts: pts($0.c)) }
        var elev: ElevGrid?
        if let h = decode(ElevHeader.self, "elev_\(r.id).json"), let u = url("elev_\(r.id).bin"), let d = try? Data(contentsOf: u), d.count == h.w * h.h * 2 {
            let arr: [Int16] = d.withUnsafeBytes { raw in (0..<(h.w * h.h)).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) } }
            elev = ElevGrid(w: h.w, h: h.h, bbox: h.bbox, scale: h.scale, resM: h.res_m, fetched: When.parse(h.fetched), source: h.source, data: arr)
        }
        var outline = Outline()
        if let o = decode(RawOutline.self, "outline_\(r.id).json") {
            outline.water = o.water.map { $0.map(pts) }
            outline.roads = o.roads.map { ($0.k, pts($0.c)) }
            outline.county = o.county.map(pts)
        }
        let check = decode(ElevChecks.self, "elev_check.json")?.regions[r.id]
        flog.notice("[Flood] pack region \(r.id, privacy: .public) loaded: \(zones.count) zones, \(lines.count) BFE lines, elev \(elev.map { "\($0.w)x\($0.h)@\($0.resM)m" } ?? "none", privacy: .public), outline \(outline.roads.count) roads/\(outline.water.count) water in \(When.ms(since: t0)) ms")
        return RegionData(region: r, zones: zones, bfe: lines, elev: elev, outline: outline, zonesFetched: When.parse(rz?.fetched),
                          zonesSource: rz?.source ?? "FEMA NFHL", elevCheck: check)
    }
}

// MARK: - Geometry (small areas: equirectangular metres are accurate to well under 1%)

enum Geo {
    static func inRing(_ p: Pt, _ ring: [Pt]) -> Bool {
        var inside = false
        var j = ring.count - 1
        for i in 0..<ring.count {
            let a = ring[i], b = ring[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }

    /// Metres between two lon/lat points.
    static func dist(_ a: Pt, _ b: Pt) -> Double {
        let k = cos((a.y + b.y) / 2 * .pi / 180)
        let dx = (a.x - b.x) * 111_320 * k, dy = (a.y - b.y) * 110_540
        return (dx * dx + dy * dy).squareRoot()
    }

    static func dist(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        dist(Pt(x: a.longitude, y: a.latitude), Pt(x: b.longitude, y: b.latitude))
    }

    /// Metres from a point to a polyline.
    static func dist(_ p: Pt, toLine line: [Pt]) -> Double {
        guard line.count >= 2 else { return line.first.map { dist(p, $0) } ?? .infinity }
        let k = cos(p.y * .pi / 180)
        func m(_ q: Pt) -> (Double, Double) { ((q.x - p.x) * 111_320 * k, (q.y - p.y) * 110_540) }
        var best = Double.infinity
        for i in 0..<(line.count - 1) {
            let (ax, ay) = m(line[i]), (bx, by) = m(line[i + 1])
            let dx = bx - ax, dy = by - ay
            let l2 = dx * dx + dy * dy
            let t = l2 > 0 ? max(0, min(1, -(ax * dx + ay * dy) / l2)) : 0
            let cx = ax + t * dx, cy = ay + t * dy
            best = min(best, (cx * cx + cy * cy).squareRoot())
        }
        return best
    }

    static func miles(_ m: Double) -> String {
        let mi = m / 1609.344
        return mi < 0.1 ? "\(Int(m * 3.28084 / 10) * 10) ft" : String(format: mi < 10 ? "%.1f mi" : "%.0f mi", mi)
    }

    static func bearing(from a: Pt, to b: Pt) -> String {
        let k = cos(a.y * .pi / 180)
        let ang = atan2((b.x - a.x) * k, b.y - a.y) * 180 / .pi
        let dirs = ["north", "northeast", "east", "southeast", "south", "southwest", "west", "northwest"]
        return dirs[Int(((ang + 360).truncatingRemainder(dividingBy: 360) + 22.5) / 45) % 8]
    }
}

// MARK: - National layers (whole-USA map)

struct NatAlert: Codable, Sendable, Hashable {
    let event: String
    let sig: String          // W warning, Y advisory, A watch
    let wfo: String?
    let ends: String?
    let issued: String?
    let rings: [[[Double]]]
}

struct NatGauge: Codable, Sendable, Identifiable, Hashable {
    let lid, status, name: String
    let state, obstime: String?
    let observed: Double?
    let units: String?
    let flood, moderate, major: Double?
    let lat, lon: Double
    var id: String { lid }
    var category: FloodCategory { FloodCategory(rawValue: status) ?? .unknown }
}

struct NationalFile: Codable, Sendable {
    var fetched: String
    var source: String
    var alerts: [NatAlert]
    var gauges: [NatGauge]
}

struct StatesFile: Decodable { let rings: [[[Double]]] }
