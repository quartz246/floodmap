import Foundation

/// Stage-indexed inundation libraries (docs/PACK_FORMAT.md §13): NOAA OCM coastal inundation by ft above MHHW,
/// NWS flood inundation libraries per river gauge. For every road edge of a county graph the pack stores the
/// lowest library level at which the edge is under water (255 never, 254 outside the library).
struct InundSource: Sendable {
    let id, kind, name, gauge, station, levelUnit: String
    let mhhwStage: Double?        // coastal: gauge stage of MHHW (level = stage - mhhwStage)
    let mhhwNAVD: Double?         // coastal: MHHW in ft NAVD88 (CO-OPS), for between-level interpolation
    let gaugeZero: Double?        // riverine elevation libraries: level = stage + gaugeZero
    let levels: [Double]
    let missing: [Double]
    let edgeLevel: [UInt8]
    let lowLevel: [UInt8]?
    let images: [String: String]
    let imageBbox: [Double]
    let fetched: String
}

struct InundCounty: Sendable {
    let rid: String
    let sources: [InundSource]
}

/// The level each source is at right now: the higher of the gauge's latest reading and its forecast crest.
struct InundState: Sendable {
    let source: InundSource
    let water: Double?        // in the library's unit
    let index: Int            // -1 = below the lowest mapped level (nothing underwater)
    /// Largest mapped level <= water (between two maps only streets flooded at this one, or at `index` with ground
    /// below the water elevation, count as underwater). -1 = none.
    let lowerIndex: Int
    /// Coastal: water surface ft NAVD88 (mhhw_navd88 + water).
    var waterNAVD: Double? { source.kind == "coastal" ? water.flatMap { w in source.mhhwNAVD.map { $0 + w } } : nil }
    let gaugeText: String     // "Battery forecast 6.9 ft"
    var levelText: String {
        guard index >= 0 else { return "below the lowest mapped level" }
        let v = source.levels[index]
        return source.kind == "coastal" ? String(format: "%.0f ft above MHHW", v) : String(format: "%.1f ft", v)
    }
    var label: String { source.kind == "coastal" ? "NOAA coastal inundation map" : "NWS flood inundation map" }
}

enum Inundation {
    static func load(rid: String) -> InundCounty? {
        guard let u = Pack.url("inund_\(rid).json"), let d = try? Data(contentsOf: u),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let srcs = j["sources"] as? [[String: Any]] else { return nil }
        func bytes(_ name: String?) -> [UInt8]? {
            guard let name, let u = Pack.url(name), let d = try? Data(contentsOf: u) else { return nil }
            return [UInt8](d)
        }
        let out: [InundSource] = srcs.compactMap { s in
            guard let edges = bytes(s["edges_file"] as? String) else { return nil }
            return InundSource(id: s["id"] as? String ?? "", kind: s["kind"] as? String ?? "", name: s["name"] as? String ?? "",
                               gauge: s["gauge"] as? String ?? "", station: s["station"] as? String ?? "", levelUnit: s["level_unit"] as? String ?? "",
                               mhhwStage: (s["mhhw_stage"] as? NSNumber)?.doubleValue, mhhwNAVD: (s["mhhw_navd88"] as? NSNumber)?.doubleValue, gaugeZero: (s["gauge_zero"] as? NSNumber)?.doubleValue,
                               levels: (s["levels"] as? [NSNumber] ?? []).map(\.doubleValue), missing: (s["missing_levels"] as? [NSNumber] ?? []).map(\.doubleValue),
                               edgeLevel: edges, lowLevel: bytes(s["lowlying_file"] as? String),
                               images: s["images"] as? [String: String] ?? [:], imageBbox: (s["image_bbox"] as? [NSNumber] ?? []).map(\.doubleValue),
                               fetched: s["fetched"] as? String ?? "")
        }
        flog.notice("[Flood] inundation library \(rid, privacy: .public): \(out.map { "\($0.id)(\($0.levels.count) levels, gauge \($0.gauge))" }.joined(separator: ", "), privacy: .public)")
        return out.isEmpty ? nil : InundCounty(rid: rid, sources: out)
    }

    /// Current level per source from the gauges the app has (live or saved).
    @MainActor static func states(_ c: InundCounty) -> [InundState] {
        c.sources.map { s in
            let g = Store.shared.gauges?.value.gauges[s.gauge]
            let latest = g?.latest?.v, crest = g?.crest()?.v
            let stage = [latest, crest].compactMap { $0 }.max()
            var water: Double?
            if let st = stage {
                if s.kind == "coastal", let m = s.mhhwStage { water = st - m }
                else if let z = s.gaugeZero { water = st + z }
                else { water = st }
            }
            var idx = -1
            if let w = water, let first = s.levels.first, w > first - 0.5 {
                idx = s.levels.firstIndex { $0 >= w - 0.05 } ?? (s.levels.count - 1)
            }
            let which = (crest ?? -.infinity) >= (latest ?? -.infinity) ? "forecast" : "now"
            let gname = g?.name.components(separatedBy: " (").first ?? s.gauge
            let gtext = stage.map { String(format: "%@ %@ %.1f ft", gname, which, $0) } ?? "\(s.gauge): no reading"
            var lower = -1
            if let w = water { for (i, v) in s.levels.enumerated() where v <= w + 0.05 { lower = i } }
            return InundState(source: s, water: water, index: idx, lowerIndex: lower, gaugeText: gtext)
        }
    }
}
