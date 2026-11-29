import Foundation
import CoreLocation

// MARK: - Road graph (OSM, built per county by tools/build_roads.py; © OpenStreetMap contributors, ODbL)

/// Several county graphs merged into one: nodes shared by two packs (same OSM node, same coordinates) are joined,
/// so a route can cross a county line when both packs are on the phone.
final class RoadGraph: @unchecked Sendable {
    var lat: [Int32] = [], lon: [Int32] = []
    var ea: [Int32] = [], eb: [Int32] = []
    var len: [Float] = []
    var flags: [UInt8] = [], cls: [UInt8] = [], zone: [UInt8] = []
    var ground: [Int16] = []
    var name: [Int32] = []
    var gStart: [Int32] = [], gCount: [UInt16] = []
    var gLat: [Int32] = [], gLon: [Int32] = []
    var names: [String] = []
    var counties: [String] = []
    /// First edge index of each county graph in the merged arrays (inundation libraries index per county).
    var edgeBase: [String: Int] = [:]
    var edgeCountOf: [String: Int] = [:]
    var adjStart: [Int32] = [], adj: [Int32] = []
    private var cell: [Int64: [Int32]] = [:]

    var nodeCount: Int { lat.count }
    var edgeCount: Int { ea.count }

    func pt(_ n: Int32) -> Pt { Pt(x: Double(lon[Int(n)]) / 1e6, y: Double(lat[Int(n)]) / 1e6) }

    static func load(rids: [String]) -> RoadGraph? {
        let t0 = Date()
        let g = RoadGraph()
        var key: [Int64: Int32] = [:]
        for rid in rids {
            guard let u = Pack.url("roads_\(rid).bin"), let d = try? Data(contentsOf: u), d.count > 20, String(data: d.prefix(4), encoding: .ascii) == "FMRG" else { continue }
            let nameBase = Int32(g.names.count)
            if let su = Pack.url("search_\(rid).json"), let sd = try? Data(contentsOf: su),
               let o = try? JSONSerialization.jsonObject(with: sd) as? [String: Any], let n = o["names"] as? [String] { g.names += n } else { g.names.append("") }
            d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                func u32(_ o: Int) -> UInt32 { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self)) }
                func i32(_ o: Int) -> Int32 { Int32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: Int32.self)) }
                let nN = Int(u32(8)), nE = Int(u32(12)), nG = Int(u32(16))
                var o = 20
                var local = [Int32](repeating: 0, count: nN)
                for i in 0..<nN {
                    let la = i32(o), lo = i32(o + 4); o += 8
                    let k = Int64(la) << 32 | Int64(UInt32(bitPattern: lo))
                    if let ex = key[k] { local[i] = ex } else {
                        let id = Int32(g.lat.count); key[k] = id; local[i] = id
                        g.lat.append(la); g.lon.append(lo)
                    }
                }
                let geomBase = Int32(g.gLat.count)
                let eOff = o, gOff = o + nE * 32
                g.edgeBase[rid] = g.ea.count
                g.edgeCountOf[rid] = nE
                for i in 0..<nE {
                    let b = eOff + i * 32
                    g.ea.append(local[Int(u32(b))]); g.eb.append(local[Int(u32(b + 4))])
                    g.len.append(Float(bitPattern: u32(b + 8)))
                    g.flags.append(raw[b + 12]); g.cls.append(raw[b + 13]); g.zone.append(raw[b + 14])
                    g.ground.append(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: b + 16, as: Int16.self)))
                    g.name.append(Int32(u32(b + 20)) + nameBase)
                    g.gStart.append(Int32(u32(b + 24)) + geomBase)
                    g.gCount.append(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: b + 28, as: UInt16.self)))
                }
                for i in 0..<nG { g.gLat.append(i32(gOff + i * 8)); g.gLon.append(i32(gOff + i * 8 + 4)) }
            }
            g.counties.append(rid)
        }
        guard !g.counties.isEmpty else { return nil }
        // adjacency (CSR), both directions
        var deg = [Int32](repeating: 0, count: g.nodeCount + 1)
        for i in 0..<g.edgeCount { deg[Int(g.ea[i])] += 1; deg[Int(g.eb[i])] += 1 }
        g.adjStart = [Int32](repeating: 0, count: g.nodeCount + 1)
        for i in 0..<g.nodeCount { g.adjStart[i + 1] = g.adjStart[i] + deg[i] }
        var fill = g.adjStart
        g.adj = [Int32](repeating: 0, count: Int(g.adjStart[g.nodeCount]))
        for i in 0..<g.edgeCount {
            let a = Int(g.ea[i]), b = Int(g.eb[i])
            g.adj[Int(fill[a])] = Int32(i); fill[a] += 1
            g.adj[Int(fill[b])] = Int32(i); fill[b] += 1
        }
        for i in 0..<g.nodeCount { g.cell[Self.cellKey(Double(g.lat[i]) / 1e6, Double(g.lon[i]) / 1e6), default: []].append(Int32(i)) }
        flog.notice("[Flood] road graph loaded [\(rids.joined(separator: ","), privacy: .public)] \(g.nodeCount) nodes \(g.edgeCount) edges in \(When.ms(since: t0)) ms")
        return g
    }

    static func cellKey(_ la: Double, _ lo: Double) -> Int64 { Int64((la / 0.002).rounded(.down)) << 32 | Int64(UInt32(bitPattern: Int32((lo / 0.002).rounded(.down)))) }

    /// Nearest node that has an edge usable in this mode.
    func nearest(_ p: Pt, mode: RouteMode, maxMeters: Double = 800) -> Int32? {
        var best: (Int32, Double)?
        let cla = Int32((p.y / 0.002).rounded(.down)), clo = Int32((p.x / 0.002).rounded(.down))
        for r in 0...3 {
            for dy in -r...r { for dx in -r...r where abs(dy) == r || abs(dx) == r {
                let k = Int64(cla + Int32(dy)) << 32 | Int64(UInt32(bitPattern: clo + Int32(dx)))
                for n in cell[k] ?? [] {
                    let d = Geo.dist(p, pt(n))
                    if d < (best?.1 ?? .infinity), hasEdge(n, mode) { best = (n, d) }
                }
            } }
            if best != nil && r >= 1 { break }
        }
        return best.flatMap { $0.1 <= maxMeters ? $0.0 : nil }
    }

    func hasEdge(_ n: Int32, _ mode: RouteMode) -> Bool {
        for j in adjStart[Int(n)]..<adjStart[Int(n) + 1] where flags[Int(adj[Int(j)])] & mode.bit != 0 { return true }
        return false
    }

    /// Edge shape from `from` node to the other end.
    func shape(_ e: Int, from: Int32) -> [Pt] {
        var pts = [pt(ea[e])]
        let s = Int(gStart[e])
        for i in 0..<Int(gCount[e]) { pts.append(Pt(x: Double(gLon[s + i]) / 1e6, y: Double(gLat[s + i]) / 1e6)) }
        pts.append(pt(eb[e]))
        return from == ea[e] ? pts : pts.reversed()
    }
}

enum RouteMode: String, CaseIterable, Identifiable, Sendable {
    case drive, walk
    var id: String { rawValue }
    var bit: UInt8 { self == .drive ? 1 : 2 }
    var label: String { self == .drive ? "Drive" : "Walk" }
    /// m/s by OSM class (0 motorway … 10 link) for driving; walking is 1.35 m/s.
    func speed(_ c: UInt8) -> Double {
        if self == .walk { return c == 8 ? 1.3 : 1.35 }
        switch c { case 0: return 29; case 1: return 22; case 2: return 15.6; case 3: return 13.4; case 4, 5: return 11.2; case 10: return 15.6; case 9: return 6.7; default: return 6 }
    }
    var maxSpeed: Double { self == .walk ? 1.35 : 29 }
    var icon: String { self == .drive ? "car.fill" : "figure.walk" }
    /// One default for every entry point: drive, unless the user picked walk in Directions.
    /// Demo/test runs (any FLOOD_DEMO_* flag) ignore a walk saved by an earlier run: FLOOD_DEMO_ROUTE_MODE, else drive.
    static var preferred: RouteMode {
        let env = ProcessInfo.processInfo.environment
        if env.keys.contains(where: { $0.hasPrefix("FLOOD_DEMO_") }) {
            return env["FLOOD_DEMO_ROUTE_MODE"].flatMap { RouteMode(rawValue: $0.lowercased()) } ?? .drive
        }
        return RouteMode(rawValue: UserDefaults.standard.string(forKey: "routeMode") ?? "drive") ?? .drive
    }
}

// MARK: - Flood rules for one routing request (snapshot from the main actor)

struct FloodRules: Sendable {
    var sfha = 6.0, floodway = 20.0, blockedFactor = 1000.0
    var warningCounty = false          // legacy: any flood warning (kept for counties without a coastal library)
    var riverWarning = false           // river/flash flood warning or advisory: uncovered FEMA-zone edges blocked
    var coastalWarning = false         // coastal flood warning/advisory
    var hasCoastalLibrary = false
    var hotGauges: [Pt] = []           // gauges at/forecast >= minor: SFHA edges within radius blocked
    var gaugeRadius = 2000.0
    var waterLevels: [(Pt, Double, Bool)] = [] // (gauge, water NAVD88 ft, tidal) for the below-water test
    /// Inundation libraries: per county edge range, per source the edge's flood level and the current level index.
    var inund: [InundRule] = []

    struct InundRule: Sendable {
        let base: Int, count: Int
        let levels: [UInt8]
        let index: Int
        let low: [UInt8]?
        var lower: Int = -1
        var waterNAVD: Double? = nil
    }

    enum Verdict { case ok, zone, blocked }
    static let underwater = "forecast underwater (inundation map)"

    /// True when an inundation library speaks for this edge (not 254 = outside its coverage).
    func covered(_ e: Int) -> Bool {
        for r in inund where e >= r.base && e < r.base + r.count && r.levels[e - r.base] != 254 { return true }
        return false
    }

    func verdict(_ g: RoadGraph, _ e: Int) -> (mult: Double, v: Verdict, why: String) {
        if g.flags[e] & 16 != 0 { return (1, .ok, "bridge") }   // elevated over the floodplain
        let z = g.zone[e]
        let inSFHA = z & 1 != 0
        // Inundation library first: blocked only where the map shows water at the current/forecast level;
        // a covered edge that stays dry gets the ordinary flood-zone penalty, not a block.
        var covered = false
        for r in inund where e >= r.base && e < r.base + r.count {
            let b = r.levels[e - r.base]
            if b == 254 { continue }
            covered = true
            if b < 254 && Int(b) <= r.index {
                // between two mapped levels: flooded at the lower map, or at the upper map with ground below the water
                if let wn = r.waterNAVD, Int(b) > r.lower {
                    let gr = g.ground[e]
                    if gr != Int16.min && Double(gr) / 10 > wn { return (sfha, .zone, "above the forecast water (between mapped levels)") }
                }
                return (blockedFactor, .blocked, Self.underwater)
            }
            if let low = r.low, low[e - r.base] < 254, Int(low[e - r.base]) <= r.index { return (sfha * 2, .zone, "low-lying, not connected to the water") }
        }
        if covered {
            if z & 2 != 0 { return (floodway, .zone, "floodway") }
            if inSFHA { return (sfha, .zone, "FEMA flood zone") }
            return (1, .ok, "")
        }
        let p = g.pt(g.ea[e])
        // Hazard type decides: river flood zones are blocked under a river alert; under a coastal-only alert a
        // street the coastal map does not reach keeps the mild flood-zone penalty.
        if inSFHA && (riverWarning || (coastalWarning && !hasCoastalLibrary)) { return (blockedFactor, .blocked, "flood zone under an active warning") }
        if inSFHA, hotGauges.contains(where: { Geo.dist(p, $0) <= gaugeRadius }) { return (blockedFactor, .blocked, "flood zone next to a gauge at flood stage") }
        let gr = g.ground[e]
        if gr != Int16.min {
            let ft = Double(gr) / 10
            for (gp, w, tidal) in waterLevels where Geo.dist(p, gp) <= (tidal ? 25_000 : 3_000) && ft < w && (!tidal || ft < 20) {
                return (blockedFactor, .blocked, "road below the current/forecast water level")
            }
        }
        if z & 2 != 0 { return (floodway, .zone, "floodway") }
        if inSFHA { return (sfha, .zone, "FEMA flood zone") }
        return (1, .ok, "")
    }
}

// MARK: - Route result

struct RouteStep: Sendable, Identifiable {
    let id = UUID()
    let text: String
    let meters: Double
    let at: Pt
}

struct RouteResult: Sendable, Identifiable {
    let id = UUID()
    let from: Pt, to: Pt
    let fromName: String, toName: String
    let mode: RouteMode
    let meters: Double
    let seconds: Double
    let points: [Pt]
    let riskySegments: [[Pt]]      // parts of the route inside a flood zone (could not be avoided)
    let blockedUsed: Int
    let zoneUsed: Int
    let avoided: Int               // flooded/zone segments on the plain shortest route that this route avoids
    let steps: [RouteStep]
    let ms: Int
    let note: String
    var why: String = ""
    /// Google Maps waypoints at the decision points where the safe route leaves the plain shortest path.
    var handoffWaypoints: [Pt] = []
    var divergences = 0
    /// Street segments on the plain shortest path that the inundation map puts under water, avoided here.
    var underwaterAvoided = 0
    var underwaterUsed = 0
    var inundNote = ""
    /// Route edges an inundation library covers; 0 = no map for this route (FEMA rule used).
    var coveredEdges = 0
    /// The plain shortest path (what a normal router picks), drawn dashed for comparison.
    var plainPoints: [Pt] = []
    var plainMeters = 0.0
    var plainSeconds = 0.0
    var plainZone = 0          // FEMA flood-zone / floodway segments on the plain path
    var plainUnderwater = 0    // forecast-underwater segments on the plain path
    /// Hand-off check: detours our plain router still takes when forced through the waypoints, and the max gap.
    var handoffAfter = 0
    var handoffGap = 0.0
    /// Text the Google URL uses for the ends ("Beverly Boulevard & Cobbs Creek Parkway, Philadelphia, PA";
    /// "East Lansdowne Elementary School, 2 Lexington Ave, East Lansdowne, PA"); empty = coordinates.
    var fromText = ""
    var toText = ""

    /// True when the plain shortest path differs and crosses something the safe route avoids.
    var showsAlternative: Bool { plainPoints.count >= 2 && divergences > 0 && (plainZone + plainUnderwater) > (zoneUsed + underwaterUsed) }
    /// "+0.81 mi to stay out of flood zones" / "+0.4 mi to stay dry"
    var extraLine: String? {
        guard showsAlternative else { return nil }
        let extra = max(0, meters - plainMeters)
        return "+" + Say.mi(extra) + (plainUnderwater > underwaterUsed ? " to stay dry" : " to stay out of flood zones")
    }

    /// Same builder as the assistant's route sentence, so the card always matches the counts.
    var summary: String { Say.route(to: toName, meters: meters, seconds: seconds, mode: mode.rawValue, blocked: blockedUsed, zone: zoneUsed, avoided: avoided, why: why,
                                    underwaterAvoided: underwaterAvoided, underwaterUsed: underwaterUsed, inund: inundNote) }

    /// 3–8 points sampled along the safe route, for handing off to Google Maps.
    func waypoints(_ n: Int = 6) -> [Pt] {
        guard points.count > 2 else { return [] }
        let k = min(8, max(3, n))
        return (1...k).map { points[min(points.count - 2, $0 * points.count / (k + 1))] }
    }

    /// Google Maps directions URL (no key): the safe route's decision points as waypoints, so Google is
    /// steered onto the flood-avoiding streets. Google may still route differently between them.
    var googleURL: URL? {
        var c = URLComponents(string: "https://www.google.com/maps/dir/")!
        var items = [URLQueryItem(name: "api", value: "1"),
                     URLQueryItem(name: "origin", value: fromText.isEmpty ? String(format: "%.6f,%.6f", from.y, from.x) : fromText),
                     URLQueryItem(name: "destination", value: toText.isEmpty ? String(format: "%.6f,%.6f", to.y, to.x) : toText),
                     URLQueryItem(name: "travelmode", value: mode == .drive ? "driving" : "walking")]
        if !handoffWaypoints.isEmpty {
            items.append(URLQueryItem(name: "waypoints", value: handoffWaypoints.map { String(format: "%.6f,%.6f", $0.y, $0.x) }.joined(separator: "|")))
        }
        c.queryItems = items
        let u = c.url
        flog.notice("[Flood] google handoff waypoints=\(self.handoffWaypoints.count) divergences_before=\(self.divergences) divergences_after=\(self.handoffAfter) max_gap_m=\(Int(self.handoffGap)) url_len=\(u?.absoluteString.count ?? 0)")
        return u
    }
}

// MARK: - A*

enum AStar {
    struct Heap {
        var items: [(Double, Int32)] = []
        mutating func push(_ x: (Double, Int32)) {
            items.append(x); var i = items.count - 1
            while i > 0 { let p = (i - 1) / 2; if items[p].0 <= items[i].0 { break }; items.swapAt(p, i); i = p }
        }
        mutating func pop() -> (Double, Int32)? {
            guard !items.isEmpty else { return nil }
            let top = items[0]; let last = items.removeLast()
            if !items.isEmpty {
                items[0] = last; var i = 0
                while true {
                    let l = 2 * i + 1, r = l + 1; var m = i
                    if l < items.count && items[l].0 < items[m].0 { m = l }
                    if r < items.count && items[r].0 < items[m].0 { m = r }
                    if m == i { break }
                    items.swapAt(i, m); i = m
                }
            }
            return top
        }
    }

    /// Returns (edges as (edgeIndex, fromNode)) or nil.
    static func run(_ g: RoadGraph, from s: Int32, to t: Int32, mode: RouteMode, rules: FloodRules?) -> [(Int, Int32)]? {
        let n = g.nodeCount
        var dist = [Double](repeating: .infinity, count: n)
        var prevEdge = [Int32](repeating: -1, count: n)
        var done = [Bool](repeating: false, count: n)
        let target = g.pt(t)
        var heap = Heap()
        dist[Int(s)] = 0
        heap.push((0, s))
        var cache: [Int: Double] = [:]
        while let (_, u) = heap.pop() {
            if done[Int(u)] { continue }
            done[Int(u)] = true
            if u == t { break }
            for j in g.adjStart[Int(u)]..<g.adjStart[Int(u) + 1] {
                let e = Int(g.adj[Int(j)])
                guard g.flags[e] & mode.bit != 0 else { continue }
                let forward = g.ea[e] == u
                if mode == .drive {
                    if forward && g.flags[e] & 8 != 0 { continue }
                    if !forward && g.flags[e] & 4 != 0 { continue }
                }
                let v = forward ? g.eb[e] : g.ea[e]
                if done[Int(v)] { continue }
                var mult = 1.0
                if let rules {
                    if let c = cache[e] { mult = c } else { mult = rules.verdict(g, e).mult; cache[e] = mult }
                }
                let nd = dist[Int(u)] + Double(g.len[e]) / mode.speed(g.cls[e]) * mult
                if nd < dist[Int(v)] {
                    dist[Int(v)] = nd; prevEdge[Int(v)] = Int32(e)
                    heap.push((nd + Geo.dist(g.pt(v), target) / mode.maxSpeed, v))
                }
            }
        }
        guard dist[Int(t)] < .infinity else { return nil }
        var path: [(Int, Int32)] = []
        var cur = t
        while cur != s {
            let e = Int(prevEdge[Int(cur)])
            let from = g.ea[e] == cur ? g.eb[e] : g.ea[e]
            path.append((e, from)); cur = from
        }
        return path.reversed()
    }
}

// MARK: - Router: graph management, search, shelters, logs

@MainActor
@Observable
final class Router {
    static let shared = Router()
    private(set) var current: RouteResult?
    private(set) var busy = false
    private(set) var lastError: String?
    @ObservationIgnored private var graph: RoadGraph?
    @ObservationIgnored private var graphKey = ""
    @ObservationIgnored private var search: [SearchItem] = []
    /// Tier of the last offline search: full | street | place | none.
    @ObservationIgnored private(set) var lastTier = "none"

    /// County road graphs available on the phone (downloaded packs, then the ones shipped in the app).
    var availableRids: [String] {
        let all = Counties.list.map { "c\($0.fips)" }
        return all.filter { Pack.url("roads_\($0).bin") != nil }
    }

    func clear() { current = nil }

    private func ensureGraph() async -> RoadGraph? {
        let rids = availableRids
        let key = rids.joined(separator: ",")
        if key == graphKey, let graph { return graph }
        guard !rids.isEmpty else { return nil }
        let g = await Task.detached(priority: .userInitiated) { RoadGraph.load(rids: rids) }.value
        graph = g; graphKey = key
        search = await Task.detached(priority: .utility) { SearchItem.load(rids: rids) }.value
        return g
    }

    func rules(for p: Pt) -> FloodRules {
        var r = FloodRules()
        let rc = RemoteSettings.routing
        r.sfha = rc["sfha"] ?? 6; r.floodway = rc["floodway"] ?? 20; r.gaugeRadius = rc["gauge_radius_m"] ?? 2000
        let s = Store.shared
        if (rc["warning_sfha_blocked"] ?? 1) > 0, let c = Counties.at(p) {
            let hz = s.floodHazards(c)
            r.riverWarning = hz.contains("river"); r.coastalWarning = hz.contains("coastal")
            r.warningCounty = r.riverWarning || r.coastalWarning
        }
        for g in s.gauges?.value.gauges.values.map({ $0 }) ?? [] where !g.tidal {
            // river gauges only: tidal water is handled by the coastal inundation map
            let pt = Pt(x: g.lon, y: g.lat)
            if g.worst >= .minor && g.worst != .unknown { r.hotGauges.append(pt) }
            let level = [g.latest?.v, g.crest()?.v].compactMap { $0 }.max()
            if let level, let w = g.navd88(level) { r.waterLevels.append((pt, w, false)) }
        }
        inundNote = ""
        if let graph {
            var notes: [String] = []
            for rid in graph.counties {
                if inundLibs[rid] == nil { inundLibs[rid] = Inundation.load(rid: rid) ?? InundCounty(rid: rid, sources: []) }
                guard let lib = inundLibs[rid], !lib.sources.isEmpty, let base = graph.edgeBase[rid], let n = graph.edgeCountOf[rid] else { continue }
                for st in Inundation.states(lib) where st.source.edgeLevel.count == n {
                    r.inund.append(FloodRules.InundRule(base: base, count: n, levels: st.source.edgeLevel, index: st.index,
                                                        low: st.source.lowLevel?.count == n ? st.source.lowLevel : nil,
                                                        lower: st.lowerIndex, waterNAVD: st.waterNAVD))
                    if st.source.kind == "coastal" && Counties.at(p).map({ "c\($0.fips)" }) == rid { r.hasCoastalLibrary = true }
                    let blocked = st.index < 0 ? 0 : st.source.edgeLevel.filter { $0 < 254 && Int($0) <= st.index }.count
                    let lkey = "\(rid)/\(st.source.id)"
                    if lastInundLevel[lkey] != st.index { lastInundLevel[lkey] = st.index; flog.notice("[Flood] inundation source=\(st.source.id, privacy: .public) gauge=\(st.source.gauge, privacy: .public) water=\(st.water.map { String(format: "%.2f", $0) } ?? "-", privacy: .public) level=\(st.levelText, privacy: .public) levels=\(st.source.levels.count) blocked_edges=\(blocked) county=\(rid, privacy: .public)") }
                    if Counties.at(p).map({ "c\($0.fips)" }) == rid { notes.append("\(st.label), \(st.gaugeText)") }
                }
            }
            inundNote = notes.first ?? ""
            if r.inund.isEmpty { flog.notice("[Flood] inundation: no library for these counties; using the FEMA-zone rule") }
        }
        return r
    }

    @ObservationIgnored private var inundLibs: [String: InundCounty] = [:]
    @ObservationIgnored private var lastInundLevel: [String: Int] = [:]
    /// "NOAA coastal inundation map, The Battery forecast 6.9 ft" for the spot's county (empty if none).
    private(set) var inundNote = ""

    /// Current inundation level per library for the map layer.
    /// Display-only "what-if" level per county (zone close-up tour, when today's forecast draws no water there):
    /// rid -> library level index. Never used by routing. Captions label it as not the forecast.
    var inundPreview: [String: Int] = [:]

    func inundStates() -> [(rid: String, state: InundState)] {
        var out: [(String, InundState)] = []
        for rid in Counties.list.map({ "c\($0.fips)" }) {
            if inundLibs[rid] == nil { inundLibs[rid] = Inundation.load(rid: rid) ?? InundCounty(rid: rid, sources: []) }
            guard let lib = inundLibs[rid] else { continue }
            for st in Inundation.states(lib) {
                if let i = inundPreview[rid], st.index < 0, st.source.kind == "coastal", i < st.source.levels.count {
                    out.append((rid, InundState(source: st.source, water: st.water, index: i, lowerIndex: i, gaugeText: st.gaugeText)))
                } else { out.append((rid, st)) }
            }
        }
        return out
    }

    /// Route from A to B avoiding flooding. Logs one [Flood] route line.
    @discardableResult
    func route(from: Pt, fromName: String, to: Pt, toName: String, mode: RouteMode, setCurrent: Bool = true, originText: String? = nil, destText: String? = nil) async -> RouteResult? {
        busy = true; lastError = nil
        defer { busy = false }
        let t0 = Date()
        guard let g = await ensureGraph() else {
            lastError = "No road map on this phone for this area yet."
            flog.error("[Flood] route failed: no road graph on phone")
            return nil
        }
        let rules = rules(for: from)
        let result: RouteResult? = await Task.detached(priority: .userInitiated) {
            Self.plan(g, from: from, fromName: fromName, to: to, toName: toName, mode: mode, rules: rules, t0: t0)
        }.value
        guard var r = result else {
            lastError = "No \(mode == .drive ? "driving" : "walking") route found between these points on the saved road map."
            flog.error("[Flood] route to \(toName, privacy: .public) mode=\(mode.rawValue, privacy: .public) failed: no path")
            return nil
        }
        // Which hazard drove the route (the card's "Why this route")
        let hazard: String
        switch (rules.coastalWarning, rules.riverWarning) {
        case (true, false): hazard = "Coastal flood warning: streets the coastal map shows underwater are blocked; river flood zones not blocked (no river warning)."
        case (false, true): hazard = "River flood warning: river flood-zone streets are blocked."
        case (true, true): hazard = "Coastal and river flood warnings: underwater and river flood-zone streets are blocked."
        default: hazard = ""
        }
        if !hazard.isEmpty { r.why = hazard + (r.why.isEmpty ? "" : " " + r.why) }
        // The inundation wording applies only when a library covers this route; otherwise say so plainly.
        if r.coveredEdges > 0 { r.inundNote = inundNote }
        else if !inundNote.isEmpty || !rules.inund.isEmpty { r.why = (r.why.isEmpty ? "" : r.why + " ") + "No inundation map for this area: FEMA flood-zone rule used." }
        // Google ends as text: shelter name + address (a building Google geocodes to the same door), and the start's
        // intersection only when the start is within 40 m of a junction of two named streets; otherwise coordinates.
        if let sh = (Store.shared.shelters?.value.shelters ?? []).first(where: { Geo.dist(Pt(x: $0.lon, y: $0.lat), to) < 40 }) {
            r.toText = "\(sh.title), \(sh.addressLine)"
        }
        if let destText, !destText.isEmpty { r.toText = destText }
        r.fromText = originText ?? Self.intersectionText(g, from)
        flog.notice("[Flood] google ends origin='\(r.fromText.isEmpty ? "coords" : r.fromText, privacy: .public)' destination='\(r.toText.isEmpty ? "coords" : r.toText, privacy: .public)'")
        if setCurrent { current = r }
        if setCurrent && r.divergences > 0 {
            flog.notice("[Flood] google handoff plan waypoints=\(r.handoffWaypoints.count) divergences_before=\(r.divergences) divergences_after=\(r.handoffAfter) max_gap_m=\(Int(r.handoffGap)) shortest_mi=\(r.plainMeters / 1609.344, format: .fixed(precision: 2)) safe_mi=\(r.meters / 1609.344, format: .fixed(precision: 2)) shortest_zone=\(r.plainZone) shortest_underwater=\(r.plainUnderwater)")
        }
        flog.notice("[Flood] route\(setCurrent ? "" : " candidate", privacy: .public) to \(toName, privacy: .public) mode=\(mode.rawValue, privacy: .public) mi=\(r.meters / 1609.344, format: .fixed(precision: 2)) km=\(r.meters / 1000, format: .fixed(precision: 2)) min=\(r.seconds / 60, format: .fixed(precision: 1)) blocked_edges=\(r.blockedUsed) zone_edges=\(r.zoneUsed) avoided_zone_edges=\(r.avoided) underwater_avoided=\(r.underwaterAvoided) underwater_used=\(r.underwaterUsed) inund=\(r.inundNote.isEmpty ? "none" : r.inundNote, privacy: .public) steps=\(r.steps.count) ms=\(r.ms)")
        return r
    }

    nonisolated static func plan(_ g: RoadGraph, from: Pt, fromName: String, to: Pt, toName: String, mode: RouteMode, rules: FloodRules, t0: Date) -> RouteResult? {
        guard let s = g.nearest(from, mode: mode), let t = g.nearest(to, mode: mode) else { return nil }
        guard let safe = AStar.run(g, from: s, to: t, mode: mode, rules: rules) else { return nil }
        let plain = AStar.run(g, from: s, to: t, mode: mode, rules: nil) ?? []
        var pts: [Pt] = [from]
        var risky: [[Pt]] = []
        var meters = 0.0, secs = 0.0, blocked = 0, zoneN = 0
        for (e, fromNode) in safe {
            let shp = g.shape(e, from: fromNode)
            pts += shp
            meters += Double(g.len[e]); secs += Double(g.len[e]) / mode.speed(g.cls[e])
            switch rules.verdict(g, e).v {
            case .blocked: blocked += 1; risky.append(shp)
            case .zone: zoneN += 1; risky.append(shp)
            case .ok: break
            }
        }
        pts.append(to)
        let safeSet = Set(safe.map(\.0))
        let avoided = plain.filter { !safeSet.contains($0.0) && rules.verdict(g, $0.0).v != .ok }.count
        let steps = Self.steps(g, safe, mode: mode, toName: toName)
        let hand = Self.decisionPoints(g, safe: safe, plain: plain, mode: mode)
        // the plain shortest path, for the map's dashed "Shortest" line and the card's "+x mi"
        var plainPts: [Pt] = [from]
        var plainMeters = 0.0, plainSecs = 0.0, plainZone = 0, plainUnder = 0
        for (e, fromNode) in plain {
            plainPts += g.shape(e, from: fromNode)
            plainMeters += Double(g.len[e]); plainSecs += Double(g.len[e]) / mode.speed(g.cls[e])
            let v = rules.verdict(g, e)
            if v.why == FloodRules.underwater { plainUnder += 1 } else if v.v != .ok { plainZone += 1 }
        }
        plainPts.append(to)
        let uwAvoided = plain.filter { !safeSet.contains($0.0) && rules.verdict(g, $0.0).why == FloodRules.underwater }.count
        let uwUsed = safe.filter { rules.verdict(g, $0.0).why == FloodRules.underwater }.count
        let coveredN = safe.filter { rules.covered($0.0) }.count
        var note = ""
        if blocked > 0 { note = "\(blocked) road segment\(blocked == 1 ? "" : "s") on this route may be flooded and could not be avoided (often right at the start or end). Check before you go." }
        else if zoneN > 0 { note = "Passes through \(zoneN) segment\(zoneN == 1 ? "" : "s") in a FEMA flood zone (no active flooding reported there)." }
        return RouteResult(from: from, to: to, fromName: fromName, toName: toName, mode: mode, meters: meters, seconds: secs, points: pts,
                           riskySegments: risky, blockedUsed: blocked, zoneUsed: zoneN, avoided: avoided, steps: steps, ms: When.ms(since: t0), note: note,
                           handoffWaypoints: hand.points, divergences: hand.before, underwaterAvoided: uwAvoided, underwaterUsed: uwUsed, coveredEdges: coveredN,
                           plainPoints: plainPts, plainMeters: plainMeters, plainSeconds: plainSecs, plainZone: plainZone, plainUnderwater: plainUnder,
                           handoffAfter: hand.after, handoffGap: hand.maxGap)
    }

    /// Google hand-off waypoints. Our plain shortest path stands in for Google's choice (no Directions API: it needs
    /// a key and billing). Each place where the safe route leaves it (a detour) gets one waypoint in the MIDDLE of a
    /// safe-street segment (not at an intersection), longest detours first, at most 3 (Google Maps URLs allow 3 on
    /// mobile browsers; there is no 'via'). Then we check: our plain router forced through those waypoints should
    /// follow the safe route; detours left over are reported (before / after, max gap in metres).
    nonisolated static func decisionPoints(_ g: RoadGraph, safe: [(Int, Int32)], plain: [(Int, Int32)], mode: RouteMode)
        -> (points: [Pt], before: Int, after: Int, maxGap: Double) {
        func nodes(_ p: [(Int, Int32)]) -> [Int32] {
            guard let last = p.last else { return [] }
            return p.map(\.1) + [g.ea[last.0] == last.1 ? g.eb[last.0] : g.ea[last.0]]
        }
        func detours(_ sn: [Int32], vs other: Set<Int32>) -> [(start: Int, end: Int)] {
            var out: [(start: Int, end: Int)] = []
            var i = 0
            while i < sn.count {
                if !other.contains(sn[i]) {
                    var j = i
                    while j + 1 < sn.count && !other.contains(sn[j + 1]) { j += 1 }
                    out.append((i, j)); i = j + 1
                } else { i += 1 }
            }
            return out
        }
        /// Middle of safe-route edge k (the waypoint Google gets: on one road, not at a junction).
        func mid(_ k: Int) -> Pt {
            let shp = g.shape(safe[k].0, from: safe[k].1)
            if shp.count >= 3 { return shp[shp.count / 2] }
            return Pt(x: (shp[0].x + shp[shp.count - 1].x) / 2, y: (shp[0].y + shp[shp.count - 1].y) / 2)
        }
        let sn = nodes(safe)
        let before = detours(sn, vs: Set(nodes(plain)))
        guard !before.isEmpty, let s = sn.first, let t = sn.last else { return ([], 0, 0, 0) }
        /// Our plain router through the picked safe-route edges, in route order. Each waypoint is modelled as
        /// driving that exact edge (its two end nodes), the way Google passes a mid-road waypoint. No snapping.
        func evaluate(_ ks: [Int]) -> (after: [(start: Int, end: Int)], gap: Double) {
            var stops: [Int32] = [s]
            for k in ks.sorted() { stops.append(sn[k]); stops.append(sn[k + 1]) }
            stops.append(t)
            stops = stops.enumerated().filter { $0.offset == 0 || $0.element != stops[$0.offset - 1] }.map(\.element)
            var forced: [(Int, Int32)] = []
            for (a, b) in zip(stops, stops.dropFirst()) { forced += AStar.run(g, from: a, to: b, mode: mode, rules: nil) ?? [] }
            let fn = nodes(forced)
            let fpts = fn.map(g.pt)
            let gap = sn.map { n in fpts.map { Geo.dist(g.pt(n), $0) }.min() ?? 0 }.max() ?? 0
            return (detours(sn, vs: Set(fn)), gap)
        }
        var picks: [Int] = []
        var remaining = before
        var after = before.count, gap = 0.0
        // Greedy, up to 3 (Google's mobile URL limit): take the longest detour still left and try the edge at
        // 1/2, 1/3 and 2/3 of it; keep whichever leaves the fewest detours (then the smallest gap).
        while picks.count < 3, let next = remaining.max(by: { ($0.end - $0.start) < ($1.end - $1.start) }) {
            var best: (k: Int, after: [(start: Int, end: Int)], gap: Double)?
            for f in [0.5, 1.0 / 3, 2.0 / 3] {
                let k = min(safe.count - 1, max(0, next.start + Int(Double(next.end - next.start) * f)))
                guard k + 1 < sn.count, !picks.contains(k) else { continue }
                let e = evaluate(picks + [k])
                if best == nil || e.after.count < best!.after.count || (e.after.count == best!.after.count && e.gap < best!.gap) { best = (k, e.after, e.gap) }
            }
            guard let b = best else { break }
            picks.append(b.k); remaining = b.after; after = b.after.count; gap = b.gap
            if remaining.isEmpty || gap <= 50 { break }
        }
        let points = picks.sorted().map(mid)
        for (i, p) in points.enumerated() {
            let k = picks.sorted()[i], ni = Int(g.name[safe[k].0])
            flog.notice("[Flood] google waypoint \(i + 1)/\(points.count) \(p.y, format: .fixed(precision: 6)),\(p.x, format: .fixed(precision: 6)) on \(g.names.indices.contains(ni) ? g.names[ni] : "?", privacy: .public)")
        }
        return (points, before.count, after, gap)
    }

    /// "Beverly Boulevard & Cobbs Creek Parkway, Philadelphia, PA" when `p` is within 40 m of a junction of two
    /// differently named streets; "" otherwise (the URL then uses coordinates).
    nonisolated static func intersectionText(_ g: RoadGraph, _ p: Pt) -> String {
        guard let n = g.nearest(p, mode: .drive, maxMeters: 40) else { return "" }
        var names: [String] = []
        for j in g.adjStart[Int(n)]..<g.adjStart[Int(n) + 1] {
            let e = Int(g.adj[Int(j)])
            let ni = Int(g.name[e])
            guard g.names.indices.contains(ni) else { continue }
            let nm = g.names[ni]
            if !nm.isEmpty && !names.contains(nm) { names.append(nm) }
        }
        guard names.count >= 2, let c = Counties.at(p) else { return "" }
        let place = c.name.replacingOccurrences(of: " County", with: "")
        return "\(names[0]) & \(names[1]), \(place)"
    }

    nonisolated static func steps(_ g: RoadGraph, _ path: [(Int, Int32)], mode: RouteMode, toName: String) -> [RouteStep] {
        var out: [RouteStep] = []
        var curName = "", acc = 0.0, startPt: Pt?
        var lastBearing: Double?
        func bearing(_ a: Pt, _ b: Pt) -> Double { atan2((b.x - a.x) * cos(a.y * .pi / 180), b.y - a.y) * 180 / .pi }
        func label(_ n: String) -> String { n.isEmpty ? "the unnamed road" : n }
        for (i, (e, from)) in path.enumerated() {
            let shp = g.shape(e, from: from)
            let n = g.names.indices.contains(Int(g.name[e])) ? g.names[Int(g.name[e])] : ""
            let b0 = bearing(shp[0], shp[1]), b1 = bearing(shp[shp.count - 2], shp[shp.count - 1])
            if i == 0 {
                curName = n; startPt = shp[0]
                out.append(RouteStep(text: "Start on \(label(n))", meters: 0, at: shp[0]))
            } else if n != curName {
                var d = b0 - (lastBearing ?? b0)
                while d > 180 { d -= 360 }; while d < -180 { d += 360 }
                let turn = abs(d) < 25 ? "Continue onto" : abs(d) < 60 ? (d > 0 ? "Bear right onto" : "Bear left onto") : abs(d) < 150 ? (d > 0 ? "Turn right onto" : "Turn left onto") : "Make a U-turn onto"
                if let last = out.indices.last { out[last] = RouteStep(text: out[last].text, meters: acc, at: out[last].at) }
                out.append(RouteStep(text: "\(turn) \(label(n))", meters: 0, at: shp[0]))
                curName = n; acc = 0
            }
            acc += Double(g.len[e]); lastBearing = b1
        }
        if let last = out.indices.last { out[last] = RouteStep(text: out[last].text, meters: acc, at: out[last].at) }
        out.append(RouteStep(text: "Arrive at \(toName)", meters: 0, at: path.last.map { g.pt($0.1 == g.ea[$0.0] ? g.eb[$0.0] : g.ea[$0.0]) } ?? (startPt ?? Pt(x: 0, y: 0))))
        return out
    }

    func graphForMap() async -> RoadGraph? { await ensureGraph() }

    // MARK: shelters ranked by safe travel time

    /// Open > unknown/designated > full, then by safe-route time over the nearest few by distance.
    func routeToNearestShelter(from p: Pt, fromName: String, mode: RouteMode) async -> RouteResult? {
        let ranked = await rankShelters(from: p, mode: mode, limit: 4)
        guard let top = ranked.first else { return nil }
        var best = top.route
        let warned = Counties.at(p).map { Store.shared.warningCounties.contains($0.fips) } ?? false
        let skipped = ranked.isEmpty ? 0 : lastSkippedInZone
        best.why = (warned ? "Nearest shelter by safe route under the active flood warning (flood-zone roads count as blocked)." : "Nearest shelter by safe route.")
            + (skipped > 0 ? " Skipped \(skipped) closer site\(skipped == 1 ? "" : "s") in a FEMA flood zone." : "")
            + (top.shelter.inFloodZone ? " Warning: this site is in flood zone \(top.shelter.fld_zone ?? "A")\(warned ? "; no reachable site outside the flood zone was found" : "")." : "")
        current = best
        flog.notice("[Flood] route to \(best.toName, privacy: .public) (chosen) mode=\(mode.rawValue, privacy: .public) mi=\(best.meters / 1609.344, format: .fixed(precision: 2)) min=\(best.seconds / 60, format: .fixed(precision: 1)) underwater_used=\(best.underwaterUsed) underwater_avoided=\(best.underwaterAvoided) blocked_edges=\(best.blockedUsed)")
        flog.notice("[Flood] nearest shelter by safe route: \(best.toName, privacy: .public) \(best.seconds / 60, format: .fixed(precision: 1)) min zone=\(top.shelter.fld_zone ?? "not checked", privacy: .public)")
        return best
    }

    struct RankedShelter: Identifiable { let shelter: Shelter; let route: RouteResult; var id: Int { shelter.id } }
    private(set) var lastSkippedInZone = 0

    /// Shelters ranked for the picker and the nearest-shelter answer: open > designated > full, then safe-route
    /// time. Sites in a FEMA high-risk zone are never picked under an active warning unless nothing else is
    /// reachable, and otherwise count triple time.
    func rankShelters(from p: Pt, mode: RouteMode, limit: Int = 8) async -> [RankedShelter] {
        let all = Store.shared.shelters?.value.shelters ?? []
        func status(_ s: Shelter) -> Int { s.open ? 0 : (s.status ?? "").uppercased().contains("FULL") ? 2 : 1 }
        let byDist = all.sorted { Geo.dist(p, Pt(x: $0.lon, y: $0.lat)) < Geo.dist(p, Pt(x: $1.lon, y: $1.lat)) }
        let cands = Array(byDist.prefix(limit + 4))
        let warned = Counties.at(p).map { Store.shared.warningCounties.contains($0.fips) } ?? false
        var out: [RankedShelter] = []
        for s in cands {
            let label = s.title + (s.open ? " (open)" : " (designated shelter, not reported open)")
            guard let r = await route(from: p, fromName: Store.shared.spotLabel, to: Pt(x: s.lon, y: s.lat), toName: label, mode: mode, setCurrent: false) else { continue }
            out.append(RankedShelter(shelter: s, route: r))
        }
        let nearestDry = out.filter { !$0.shelter.inFloodZone }.map(\.route.seconds).min()
        lastSkippedInZone = out.filter { $0.shelter.inFloodZone && $0.route.seconds < (nearestDry ?? 0) }.count
        func key(_ x: RankedShelter) -> (Int, Int, Double) {
            let zoneBlock = x.shelter.inFloodZone && warned && nearestDry != nil ? 1 : 0
            return (zoneBlock, status(x.shelter), x.route.seconds * (x.shelter.inFloodZone ? 3 : 1))
        }
        out.sort { key($0) < key($1) }
        flog.notice("[Flood] shelters ranked n=\(out.count) warning=\(warned) in_zone=\(out.filter { $0.shelter.inFloodZone }.count) skipped_closer_in_zone=\(self.lastSkippedInZone) first=\(out.first?.shelter.title ?? "-", privacy: .public)")
        return Array(out.prefix(limit))
    }

    /// Text answer for the assistant's route tool.
    static func toolRoute(from: String, to: String, mode: String) async -> String {
        let r = Router.shared
        let m = RouteMode(rawValue: mode.lowercased()) ?? .drive
        guard let start = await r.resolve(from.isEmpty ? "here" : from) else { return "I could not find the start '\(from)' on the saved maps." }
        let res: RouteResult?
        if to.lowercased().contains("shelter") { res = await r.routeToNearestShelter(from: start.p, fromName: start.name, mode: m) }
        else {
            guard let dest = await r.resolve(to) else { return "I could not find '\(to)' on the saved maps." }
            res = await r.route(from: start.p, fromName: start.name, to: dest.p, toName: dest.name, mode: m)
        }
        guard let res else { return r.lastError ?? "No route found." }
        let steps = res.steps.prefix(3).map { s in s.meters > 0 ? "\(s.text) for \(Say.mi(s.meters))" : s.text }.joined(separator: "; ")
        return "Route to " + res.summary + " First steps: \(steps). The route is on the Map tab."
    }

    /// Road distance for the assistant's shelter answer (the route is also kept on the map).
    static func roadLine(to s: Shelter, from p: Pt, mode: RouteMode = .drive) async -> String? {
        guard let r = await Router.shared.route(from: p, fromName: Store.shared.spotLabel, to: Pt(x: s.lon, y: s.lat), toName: s.title, mode: mode) else { return nil }
        return "\(s.title): " + String(format: "%.1f mi by road (%@, %d min, flood-avoiding)", r.meters / 1609.344, mode == .drive ? "drive" : "walk", max(1, Int((r.seconds / 60).rounded())))
    }

    nonisolated static func oneEdit(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        guard x.count == y.count else { return false }
        return zip(x, y).filter { $0 != $1 }.count <= 1
    }

    // MARK: offline search

    func find(_ q: String, limit: Int = 25) async -> [SearchItem] {
        _ = await ensureGraph()
        let s = q.trimmingCharacters(in: .whitespaces).lowercased()
        guard !s.isEmpty else { return [] }
        var out: [SearchItem] = []
        let parts = s.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        if parts.count == 2, abs(parts[0]) <= 90 { out.append(SearchItem(name: String(format: "%.5f, %.5f", parts[0], parts[1]), kind: "coordinates", p: Pt(x: parts[1], y: parts[0]))) }
        for p in CloudStore.shared.places where p.name.lowercased().contains(s) { out.append(SearchItem(name: p.name, kind: "saved place", p: p.point)) }
        for p in Store.shared.presets where p.name.lowercased().contains(s) || p.id.contains(s) { out.append(SearchItem(name: p.name, kind: "demo place", p: Pt(x: p.lon, y: p.lat))) }
        if s.contains("shelter") {
            for (sh, _) in Store.shared.nearestShelters(5) { out.append(SearchItem(name: sh.title, kind: sh.open ? "open shelter" : "designated shelter", p: Pt(x: sh.lon, y: sh.lat))) }
        }
        // Tiered offline match on normalized words (city/state/zip stripped, Terrace<->Ter etc.):
        // 1 full address/POI/street, 2 the street alone (house number not in OSM), 3 place names (most words).
        let tokens = SearchNorm.query(q)
        guard !tokens.isEmpty else { return Array(out.prefix(limit)) }
        func wordMatch(_ tok: String, _ words: [String]) -> Bool {
            words.contains { w in w == tok || (!tok.allSatisfy(\.isNumber) && w.hasPrefix(tok)) || (tok.count >= 5 && w.count >= tok.count && Self.oneEdit(String(w.prefix(tok.count)), tok)) }
        }
        func rank(_ a: [SearchItem]) -> [SearchItem] { a.sorted { ($0.words.count, $0.name.count) < ($1.words.count, $1.name.count) } }
        var tier = "full"
        var hits = Array(search.lazy.filter { item in tokens.allSatisfy { wordMatch($0, item.words) } }.prefix(limit * 4))
        if hits.isEmpty, let first = tokens.first, first.allSatisfy(\.isNumber), tokens.count > 1 {
            let rest = Array(tokens.dropFirst())
            hits = search.filter { item in item.kind == "street" && rest.allSatisfy { t in wordMatch(t, item.words) } }
            tier = "street"
        }
        if hits.isEmpty {
            let name = tokens.filter { !SearchNorm.streetTypes.contains($0) && !$0.allSatisfy(\.isNumber) }
            let need = max(1, name.count - 1)
            hits = Array(search.lazy.filter { $0.kind != "address" && $0.kind != "street" }.filter { item in name.filter { wordMatch($0, item.words) }.count >= need }.prefix(limit * 4))
            tier = "place"
        }
        out += rank(hits).prefix(limit)
        lastTier = hits.isEmpty ? "none" : tier
        flog.notice("[Flood] search offline q=\(Priv.q(q), privacy: .public) tokens=[\(Priv.q(tokens.joined(separator: " ")), privacy: .public)] tier=\(hits.isEmpty ? "none" : tier, privacy: .public) results=\(hits.count)")
        return Array(out.prefix(limit))
    }

    /// "Manville", "40.5,-74.6", "nearest shelter", a saved place, a POI or an address. Offline index first;
    /// online, Apple's MKLocalSearch (no key) when the saved area has no match.
    func resolve(_ text: String) async -> SearchItem? {
        let t = text.lowercased()
        if t == "here" || t == "me" || t.contains("my location") || t.contains("current"), let p = Store.shared.point { return SearchItem(name: Store.shared.spotLabel, kind: "spot", p: p) }
        if let pr = Store.shared.presets.first(where: { $0.id == t }) { return SearchItem(name: pr.name, kind: "demo place", p: Pt(x: pr.lon, y: pr.lat)) }
        let off = await find(text, limit: 5)
        if let f = off.first {
            flog.notice("[Flood] search q=\(Priv.q(text), privacy: .public) results=\(off.count) source=offline first=\(Priv.q(f.name), privacy: .public)")
            return f
        }
        if Store.shared.online, let on = await OnlineSearch.first(text, near: Store.shared.point) {
            flog.notice("[Flood] search q=\(Priv.q(text), privacy: .public) results=1 source=online first=\(Priv.q(on.name), privacy: .public)")
            return on
        }
        flog.notice("[Flood] search q=\(Priv.q(text), privacy: .public) results=0 source=\(Store.shared.online ? "online" : "offline", privacy: .public) first=-")
        return nil
    }
}

struct SearchItem: Sendable, Identifiable, Hashable {
    let name: String
    let kind: String
    let p: Pt
    /// Normalized words (lowercase, no punctuation, street types abbreviated) for matching.
    let words: [String]
    var lower: String { name.lowercased() }

    init(name: String, kind: String, p: Pt) {
        self.name = name; self.kind = kind; self.p = p
        self.words = SearchNorm.words(name)
    }
    var id: String { "\(kind)|\(name)|\(p.x),\(p.y)" }

    nonisolated static func load(rids: [String]) -> [SearchItem] {
        var out: [SearchItem] = []
        for rid in rids {
            guard let u = Pack.url("search_\(rid).json"), let d = try? Data(contentsOf: u),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            for s in o["streets"] as? [[Any]] ?? [] where s.count == 3 {
                if let n = s[0] as? String, let la = (s[1] as? NSNumber)?.doubleValue, let lo = (s[2] as? NSNumber)?.doubleValue { out.append(SearchItem(name: n, kind: "street", p: Pt(x: lo, y: la))) }
            }
            for s in o["pois"] as? [[Any]] ?? [] where s.count == 4 {
                if let n = s[0] as? String, let k = s[1] as? String, let la = (s[2] as? NSNumber)?.doubleValue, let lo = (s[3] as? NSNumber)?.doubleValue { out.append(SearchItem(name: n, kind: k, p: Pt(x: lo, y: la))) }
            }
            for s in o["addresses"] as? [[Any]] ?? [] where s.count == 4 {
                if let h = s[0] as? String, let st = s[1] as? String, let la = (s[2] as? NSNumber)?.doubleValue, let lo = (s[3] as? NSNumber)?.doubleValue { out.append(SearchItem(name: "\(h) \(st)", kind: "address", p: Pt(x: lo, y: la))) }
            }
        }
        flog.notice("[Flood] search index \(out.count) entries from [\(rids.joined(separator: ","), privacy: .public)]")
        return out
    }
}


/// Query / index normalization for offline search.
enum SearchNorm {
    static let abbrev: [String: String] = [
        "street": "st", "avenue": "ave", "av": "ave", "terrace": "ter", "terr": "ter", "road": "rd", "boulevard": "blvd", "drive": "dr",
        "place": "pl", "lane": "ln", "court": "ct", "highway": "hwy", "parkway": "pkwy", "square": "sq", "circle": "cir",
        "north": "n", "south": "s", "east": "e", "west": "w", "saint": "st", "mount": "mt", "route": "rt", "expressway": "expy", "turnpike": "tpke"]
    static let streetTypes: Set<String> = ["st", "ave", "ter", "rd", "blvd", "dr", "pl", "ln", "ct", "hwy", "pkwy", "sq", "cir", "n", "s", "e", "w", "rt"]
    static let places: Set<String> = ["hoboken", "philadelphia", "philly", "manville", "jersey", "city", "union", "weehawken", "ocean", "cape", "may",
                                      "somerset", "nj", "pa", "ny", "new", "york", "manhattan", "usa", "us", "county"]

    static func words(_ s: String) -> [String] {
        let cleaned = s.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " }
        return String(cleaned).split(separator: " ").map { abbrev[String($0)] ?? String($0) }
    }

    /// "1 Castle Point Terrace, Hoboken, NJ 07030" -> ["1", "castle", "point", "ter"]
    static func query(_ q: String) -> [String] {
        let parts = q.split(separator: ",")
        let main = parts.first.map(String.init) ?? q
        var w = words(main)
        // a single-part query may end with a city/state/zip
        if parts.count <= 1 { while let last = w.last, w.count > 1, places.contains(last) || (last.count == 5 && last.allSatisfy(\.isNumber)) { w.removeLast() } }
        return w
    }
}
