import Foundation
import CoreLocation

// MARK: - What the water could do at one spot

struct GroundElev: Sendable {
    let ft: Double
    let source: String        // "USGS EPQS 1 m (live)" / "offline 3DEP grid, 20 m"
    let live: Bool
    let fetched: Date?
    let note: String          // measured error of the offline grid, or "1 m lidar DEM"
    /// Set when a 1 m lidar value replaced the offline grid for this spot: the grid's value, shown as "updated".
    var updatedFrom: Double? = nil
}

struct BFEInfo: Sendable {
    let ft: Double
    let method: String
}

enum ScenarioKind: String, CaseIterable, Sendable, Identifiable {
    case base, forecast, now, record
    var id: String { rawValue }
    var tab: String {
        switch self {
        case .base: "100-yr"
        case .forecast: "Forecast"
        case .now: "Now"
        case .record: "Record"
        }
    }
}

struct Scenario: Sendable, Identifiable {
    let kind: ScenarioKind
    let title: String
    let waterNAVD: Double?
    let depthFt: Double?
    let method: String
    let uncertainty: String
    let source: String
    let asOf: Date?
    var id: String { kind.rawValue }
}

struct GaugeNear: Sendable { let gauge: Gauge; let meters: Double }

struct FloodReport: Sendable {
    let point: Pt
    let label: String
    let region: Region?
    let zone: Zone?
    let ground: GroundElev?
    let bfe: BFEInfo?
    let scenarios: [Scenario]
    let gauges: [GaugeNear]
    let zonesFetched: Date?
    let zonesSource: String

    var coord: CLLocationCoordinate2D { .init(latitude: point.y, longitude: point.x) }
    func scenario(_ k: ScenarioKind) -> Scenario? { scenarios.first { $0.kind == k } }
    var risk: Risk? { zone?.risk }
}

enum Flood {
    static let disclaimer = "Estimate, not an official forecast. Follow local evacuation orders."

    static func zoneMeaning(_ z: Zone?) -> String {
        guard let z else { return "No FEMA flood zone data here." }
        let zone = z.zone.uppercased(), sub = z.subtype.uppercased()
        if z.risk == .floodway { return "Regulatory floodway: the river channel and nearby land that carry the deepest, fastest floodwater." }
        if zone.hasPrefix("V") { return "Coastal high-hazard area: 1% chance of flooding each year, with waves 3 ft or higher." }
        if zone == "AO" { return "Shallow flooding (sheet flow): 1% chance each year\(z.depth.map { ", about \(Depth.feet($0)) deep" } ?? "")." }
        if zone == "A" { return "High-risk area: 1% chance of flooding each year. FEMA has not set a flood elevation here." }
        if zone.hasPrefix("A") { return "Special Flood Hazard Area: 1% chance of flooding each year, about 26% over a 30-year mortgage." }
        if zone == "X" && sub.contains("0.2") { return "0.2% annual chance (500-year) flood area, or 100-year flooding under 1 ft deep." }
        if zone == "X" { return "Minimal flood hazard on FEMA's map. Not zero: FEMA says more than 25% of flood insurance claims come from outside high-risk zones." }
        if zone == "D" { return "Possible but undetermined flood hazard: FEMA has not studied this area." }
        if zone == "OPEN WATER" { return "Open water." }
        return "FEMA zone \(z.zone)."
    }

    /// FEMA BFE at a point: the polygon's static BFE (coastal maps), else interpolated between the two
    /// nearest BFE lines with different elevations (riverine maps), the way a FIRM is read by hand.
    static func bfe(at p: Pt, zone: Zone?, lines: [BFELine]) -> BFEInfo? {
        guard let z = zone, z.zone.uppercased().hasPrefix("A") || z.zone.uppercased().hasPrefix("V") else { return nil }
        if let b = z.bfe { return BFEInfo(ft: b, method: "FEMA base flood elevation \(String(format: "%.0f", b)) ft \(z.datum) for this zone") }
        guard !lines.isEmpty else { return nil }
        let ds = lines.map { (d: Geo.dist(p, toLine: $0.pts), e: $0.elev) }.sorted { $0.d < $1.d }
        guard let first = ds.first, first.d < 1500 else { return nil }
        for s in ds.dropFirst() {
            if s.d > 800 || abs(s.e - first.e) > 3 { break }
            if s.e != first.e {
                let e = first.e + (s.e - first.e) * first.d / (first.d + s.d)
                return BFEInfo(ft: e, method: String(format: "Interpolated between FEMA BFE lines %.0f ft (%.0f m away) and %.0f ft (%.0f m away), NAVD88", first.e, first.d, s.e, s.d))
            }
        }
        return BFEInfo(ft: first.e, method: String(format: "Nearest FEMA BFE line, %.0f ft NAVD88, %.0f m away", first.e, first.d))
    }

    static let bathtub = "Bathtub estimate: assumes the water surface at the gauge is level all the way to you. It ignores the river's slope, levees, flood walls, pumps and storm drains, so the real depth can be several feet higher or lower."

    static func groundNote(_ g: GroundElev?) -> String {
        guard let g else { return "" }
        let upd = g.updatedFrom.map { " Updated online: the offline grid said \(String(format: "%.1f", $0)) ft." } ?? ""
        return "Ground \(String(format: "%.1f", g.ft)) ft NAVD88 from \(g.source) (\(g.note)).\(upd)"
    }

    /// The closest high-risk zone that carries a base flood elevation, within about 2 km.
    static func nearestBFE(_ p: Pt, in data: RegionData?) -> (bfe: Double, zone: String, meters: Double)? {
        guard let data else { return nil }
        let pad = 0.02
        var best: (bfe: Double, zone: String, meters: Double)?
        for z in data.zones {
            guard let b = z.bfe, z.risk == .high || z.risk == .high_coastal || z.risk == .floodway,
                  p.x >= z.minX - pad, p.x <= z.maxX + pad, p.y >= z.minY - pad, p.y <= z.maxY + pad, let outer = z.rings.first else { continue }
            let d = Geo.dist(p, toLine: outer)
            if d < (best?.meters ?? 2000) { best = (b, z.zone, d) }
        }
        return best
    }

    static func report(at p: Pt, label: String, data: RegionData?, gauges: GaugeFile?, liveGround: GroundElev?) -> FloodReport {
        let t0 = Date()
        let zone = data?.zone(at: p)
        var ground = liveGround
        if ground == nil, let d = data, let e = d.elev?.sample(lon: p.x, lat: p.y) {
            let c = d.elevCheck
            ground = GroundElev(ft: e, source: "offline USGS 3DEP grid, \(d.elev?.resM ?? 0) m", live: false, fetched: d.elev?.fetched,
                                note: c.map { "measured vs 1 m lidar here: median \(String(format: "%.1f", $0.median_abs_ft)) ft off, 90% within \(String(format: "%.1f", $0.p90_abs_ft)) ft" } ?? "error not measured")
        }
        let bfe = bfe(at: p, zone: zone, lines: data?.bfe ?? [])
        var sc: [Scenario] = []
        let src = data?.zonesSource ?? "FEMA NFHL"

        // 1. FEMA 1%-annual-chance flood
        if let z = zone, z.zone.uppercased() == "AO", let d = z.depth {
            sc.append(Scenario(kind: .base, title: "FEMA 100-year flood (1% chance each year)", waterNAVD: nil, depthFt: d,
                               method: "FEMA zone AO depth: \(Depth.feet(d)) of shallow flooding.",
                               uncertainty: "FEMA's mapped average depth for the zone.", source: src, asOf: data?.zonesFetched))
        } else if let b = bfe, let g = ground {
            sc.append(Scenario(kind: .base, title: "FEMA 100-year flood (1% chance each year)", waterNAVD: b.ft, depthFt: b.ft - g.ft,
                               method: "Depth = flood elevation − ground. \(b.method). \(groundNote(g))",
                               uncertainty: "FEMA models the water level; ground comes from USGS lidar. Depth at your door can differ by a foot or more (curbs, steps, basements, fill).",
                               source: src, asOf: data?.zonesFetched))
        } else {
            let why: String
            if zone == nil { why = data == nil ? "This spot is outside the offline map pack." : "No FEMA flood zone polygon covers this spot." }
            else if zone!.risk == .moderate || zone!.risk == .minimal {
                // say what is true here, and where the nearest mapped flood elevation is
                var t = zone!.risk == .moderate ? "Outside the 1% flood zone (zone \(zone!.zone), 0.2% chance a year). No base flood elevation is mapped at this spot."
                                                : "Outside FEMA's flood zones (zone \(zone!.zone), minimal risk). No base flood elevation is mapped at this spot."
                if let n = nearestBFE(p, in: data) {
                    t += " The nearest mapped flood elevation is \(String(format: "%.0f", n.bfe)) ft (zone \(n.zone), \(Geo.miles(n.meters)) away)."
                    if let g = ground { t += g.ft >= n.bfe ? " The ground here is \(String(format: "%.1f", g.ft)) ft, \(Depth.feet(g.ft - n.bfe)) above it." : " The ground here is \(String(format: "%.1f", g.ft)) ft, lower than that level, but FEMA maps this spot outside the 1% flood." }
                }
                why = t
            }
            else if ground == nil { why = "No ground elevation for this spot." }
            else { why = "FEMA has not set a flood elevation here (zone \(zone!.zone))." }
            sc.append(Scenario(kind: .base, title: "FEMA 100-year flood (1% chance each year)", waterNAVD: nil, depthFt: nil, method: why,
                               uncertainty: "", source: src, asOf: data?.zonesFetched))
        }

        // 2-4. Gauge-based bathtub estimates: nearest gauge with a known datum. River gauges within 3 km,
        // tidal gauges within 25 km and only for low ground (tides cannot reach a hilltop).
        let all: [Gauge] = gauges.map { Array($0.gauges.values) } ?? []
        let near = all.map { GaugeNear(gauge: $0, meters: Geo.dist(p, Pt(x: $0.lon, y: $0.lat))) }.sorted { $0.meters < $1.meters }
        let usable = near.filter { n in
            guard n.gauge.navd88_offset != nil else { return false }
            if n.gauge.tidal { return n.meters <= 25_000 && (ground?.ft ?? 99) < 20 }
            return n.meters <= 3_000
        }
        func gaugeScenario(_ kind: ScenarioKind, _ title: String, pick: (Gauge) -> (TV)?, what: (Gauge, TV) -> String) -> Scenario {
            guard let g = ground else {
                return Scenario(kind: kind, title: title, waterNAVD: nil, depthFt: nil, method: "No ground elevation for this spot.", uncertainty: "", source: "", asOf: nil)
            }
            for n in usable {
                guard let v = pick(n.gauge), let w = n.gauge.navd88(v.v) else { continue }
                return Scenario(kind: kind, title: title, waterNAVD: w, depthFt: w - g.ft,
                                method: "\(what(n.gauge, v)) at \(n.gauge.name) (\(Geo.miles(n.meters)) away) = water at \(String(format: "%.1f", w)) ft NAVD88 (\(n.gauge.datum_method)). \(groundNote(g))",
                                uncertainty: bathtub, source: "NOAA NWPS gauge \(n.gauge.lid)", asOf: v.date)
            }
            let why = usable.isEmpty ? "No river gauge within 2 miles (or tidal gauge within 15 miles) whose datum can be tied to ground level." : "The nearby gauges have no \(kind == .forecast ? "current forecast" : kind == .record ? "record crest" : "reading")."
            return Scenario(kind: kind, title: title, waterNAVD: nil, depthFt: nil, method: why, uncertainty: "", source: "", asOf: nil)
        }
        sc.append(gaugeScenario(.forecast, "NWS forecast crest (next days)", pick: { $0.crest() }, what: { g, v in "Forecast crest \(String(format: "%.1f", v.v)) ft on \(v.date.map(When.short) ?? v.t)" }))
        sc.append(gaugeScenario(.now, "Water level now", pick: { $0.latest }, what: { g, v in "Latest reading \(String(format: "%.1f", v.v)) ft (\(v.date.map { When.age($0) } ?? v.t))" }))
        sc.append(gaugeScenario(.record, "Record flood crest", pick: { g in g.crests.max { $0.stage < $1.stage }.map { TV(t: $0.time, v: $0.stage) } },
                                what: { g, v in "Record crest \(String(format: "%.2f", v.v)) ft on \(v.date.map { d in let f = DateFormatter(); f.dateFormat = "MMM d, yyyy"; return f.string(from: d) } ?? v.t)" }))

        let r = FloodReport(point: p, label: label, region: data?.region, zone: zone, ground: ground, bfe: bfe, scenarios: sc,
                            gauges: Array(near.prefix(6)), zonesFetched: data?.zonesFetched, zonesSource: src)
        let base = r.scenario(.base)?.depthFt
        flog.notice("[Flood] report \(Priv.place(label), privacy: .public) \(Priv.coord(p.y, p.x), privacy: .public) region=\(data?.region.id ?? "none", privacy: .public) zone=\(zone?.zone ?? "none", privacy: .public) \(zone?.subtype ?? "", privacy: .public) ground=\(ground.map { String(format: "%.1f", $0.ft) } ?? "?", privacy: .public) [\(ground?.source ?? "-", privacy: .public)] bfe=\(bfe.map { String(format: "%.1f", $0.ft) } ?? "-", privacy: .public) depth100=\(base.map { String(format: "%.1f", $0) } ?? "-", privacy: .public) in \(When.ms(since: t0)) ms")
        return r
    }
}
