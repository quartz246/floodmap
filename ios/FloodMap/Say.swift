import Foundation

// Ready-to-speak sentences built in code (the Dock pattern). Every assistant tool returns one `say` line;
// the model only picks and joins them, so numbers, units and labels are identical on device (Apple
// Foundation Models) and in the cloud (Gemini). Pure functions: no app state, unit-tested on CI (ios/tests).

enum Depth {
    static let adultFt = 5.75  // 5'9"
    static let doorFt = 80.0 / 12

    /// Body landmarks for a 5'9" adult, in feet above the ground (Remote Config "depth_bands" can replace them).
    nonisolated(unsafe) static var marks: [(name: String, ft: Double)] = [("ankle", 0.4), ("knee", 1.6), ("waist", 3.3), ("chest", 4.2), ("shoulder", 4.7), ("neck", 5.0), ("head", 5.75)]

    /// Where the water reaches on a 5'9" adult. Between two landmarks it names both ("Chest to shoulder-deep");
    /// a landmark is the upper bound of its band, so 4.7 ft is chest to shoulder, not neck.
    static func band(_ ft: Double) -> String {
        if ft < 0.05 { return "Dry at ground level" }
        let m = marks
        for i in m.indices where ft <= m[i].ft {
            if i == 0 { return "\(m[0].name.capitalized)-deep" }
            if m[i].name == "head" { return "\(m[i - 1].name.capitalized)-deep, over the mouth" }
            return "\(m[i - 1].name.capitalized) to \(m[i].name)-deep"
        }
        return "Over an adult's head"
    }

    /// "chest to shoulder-deep on an adult", "neck-deep on an adult, over the mouth", "over an adult's head"
    static func onAdult(_ ft: Double) -> String {
        let b = band(ft).lowercased()
        if b.contains("adult") || ft < 0.05 { return b }
        if let comma = b.firstIndex(of: ",") { return String(b[..<comma]) + " on an adult" + String(b[comma...]) }
        return b + " on an adult"
    }

    static func phrase(_ ft: Double) -> String {
        ft < 0.05 ? "Dry at ground level" : "\(feet(ft)): \(onAdult(ft))"
    }

    static func feet(_ ft: Double) -> String {
        if ft < 1 && ft > 0 { return "\(Int((ft * 12).rounded())) in" }
        return String(format: "%.1f ft", ft)
    }

    /// One line on cars, from NWS Turn Around Don't Drown numbers.
    static func carLine(_ ft: Double) -> String? {
        switch ft {
        case 2...: "2 ft of moving water carries away most vehicles, even SUVs and pickups."
        case 1...: "1 ft of moving water floats most cars."
        case 0.5...: "6 in of water reaches the bottom of most cars: stalling, loss of control."
        default: nil
        }
    }
}

enum Say {
    /// Miles with a fixed format: "0.48 mi" under 1 mile, "2.3 mi" above.
    static func mi(_ meters: Double) -> String {
        let m = meters / 1609.344
        return m < 0.05 ? "under 0.1 mi" : String(format: m < 1 ? "%.2f mi" : "%.1f mi", m)
    }

    static func minutes(_ seconds: Double) -> String { "about \(max(1, Int((seconds / 60).rounded()))) min" }

    /// my_zone. `alerts` are pre-formatted "Coastal Flood Warning until 6:00 AM".
    static func zone(zone: String?, subtype: String, bfe: Double?, alerts: [String], urgent: Bool) -> String {
        var s: String
        let z = (zone ?? "").uppercased(), sub = subtype.uppercased()
        let bfeText = bfe.map { " Base flood elevation \(String(format: "%.0f", $0)) ft." } ?? ""
        if zone == nil { s = "There is no FEMA flood zone data for this spot." }
        else if sub.contains("FLOODWAY") { s = "You're in the regulatory floodway of zone \(z), where floodwater is deepest and fastest (high risk).\(bfeText)" }
        else if z.hasPrefix("V") { s = "You're in zone \(z), the 1%-a-year coastal flood zone with waves (high risk).\(bfeText)" }
        else if z.hasPrefix("A") { s = "You're in zone \(z), the 1%-a-year flood zone (high risk).\(bfeText)" }
        else if z == "X" && sub.contains("0.2") { s = "You're in zone X (shaded), the 0.2%-a-year (500-year) flood area (moderate risk)." }
        else if z == "X" { s = "You're in zone X, minimal flood risk on FEMA's map." }
        else { s = "You're in FEMA zone \(z)." }
        s += alerts.isEmpty ? " No flood alert is active here." : " Active: \(alerts.joined(separator: "; "))."
        if urgent { s += " " + urgentLine }
        return s
    }

    static let urgentLine = "Get to higher ground now; call 911 if you are in danger."

    /// 911 / higher ground only when a warning is active here AND water now or forecast reaches knee-deep
    /// (1.6 ft) at this spot, or when the person asks for help.
    static func urgent(warningActive: Bool, depthNowOrForecast: Double?, askedForHelp: Bool) -> Bool {
        askedForHelp || (warningActive && (depthNowOrForecast ?? 0) >= 1.6)
    }

    /// water_height_at_me: scenario depths only, never gauge stages.
    /// Scenarios with no number are left out; if none has one, the reason is given instead of a list of blanks.
    static func water(_ scenarios: [(label: String, depth: Double?)], why: String? = nil) -> String {
        let known = scenarios.filter { $0.depth != nil }
        if known.isEmpty { return why ?? "No flood depth can be worked out for this spot from the saved data." }
        return known.map { sc in
            let d = sc.depth ?? 0
            if d < 0.05 { return "\(sc.label): dry here (water stays \(Depth.feet(-d)) below ground)" }
            return "\(sc.label): about \(Depth.feet(d)) at this spot (\(Depth.onAdult(d)))"
        }.joined(separator: "; ") + "."
    }

    /// nearest_shelter.
    static func shelter(name: String, straightMeters: Double, bearing: String, roadMeters: Double?, open: Bool, inFloodArea: Bool,
                        floodZone: String? = nil, org: String? = nil, skipped: String? = nil) -> String {
        var s = "Nearest shelter: \(name), \(mi(straightMeters)) away (straight line) to the \(bearing)"
        if let r = roadMeters { s += ", \(mi(r)) by road" }
        s += open ? "; reported OPEN by FEMA" : "; a designated shelter, not reported open by FEMA; call 211 to confirm"
        if let o = org { s += " (run by \(o))" }
        s += "."
        if let z = floodZone { s += " Warning: it is in FEMA flood zone \(z)." }
        else if inFloodArea { s += " FEMA lists this site in a flood or surge area." }
        if let k = skipped { s += " \(k)" }
        return s
    }

    /// Route card summary and the route tool's sentence (same logic, so the card never contradicts the counts).
    static func route(to: String, meters: Double, seconds: Double, mode: String, blocked: Int, zone: Int, avoided: Int, why: String,
                      underwaterAvoided: Int = 0, underwaterUsed: Int = 0, inund: String = "") -> String {
        var s = "\(to): \(mi(meters)) by road, \(minutes(seconds)) \(mode == "walk" ? "walking" : "driving")"
        if !inund.isEmpty {
            // inundation map in use: only streets the map puts under water count as flooded.
            // Anything still under water on the chosen route is said first and plainly.
            if underwaterUsed > 0 {
                s += ". ⚠ It crosses \(underwaterUsed) street segment\(underwaterUsed == 1 ? "" : "s") forecast to be underwater at the crest; no dry way exists (\(inund))"
                if underwaterAvoided > 0 { s += ". It avoids \(underwaterAvoided) other\(underwaterAvoided == 1 ? "" : "s")" }
            } else if underwaterAvoided > 0 {
                s += ", avoids \(underwaterAvoided) street segment\(underwaterAvoided == 1 ? "" : "s") forecast to be underwater at the crest (\(inund))"
            } else {
                s += ", no street on this route is forecast underwater (\(inund))"
            }
            if underwaterUsed == 0 && zone > 0 { s += "; \(zone) segment\(zone == 1 ? "" : "s") in a FEMA flood zone but not forecast underwater" }
            return s + "." + (why.isEmpty ? "" : " \(why)")
        }
        if blocked > 0 {
            s += avoided > 0 ? ", avoids \(avoided) flooded road segment\(avoided == 1 ? "" : "s") but still passes \(blocked) that may be flooded (no fully dry way exists)"
                             : ", passes \(blocked) road segment\(blocked == 1 ? "" : "s") that may be flooded (no fully dry way exists)"
        } else if avoided > 0 {
            s += ", avoids \(avoided) flooded road segment\(avoided == 1 ? "" : "s")"
            if zone > 0 { s += "; \(zone) segment\(zone == 1 ? "" : "s") still in a FEMA flood zone" }
        } else if zone > 0 {
            s += ", passes \(zone) segment\(zone == 1 ? "" : "s") in a FEMA flood zone (no active flooding reported there)"
        } else {
            s += ", no flooded or flood-zone segments"
        }
        return s + "." + (why.isEmpty ? "" : " \(why)")
    }

    /// gauge_status: stages are labelled as gauge stage, never as depth.
    static func gauge(name: String, nowStage: Double?, crestStage: Double?, crestWhen: String?, floodStage: Double?, category: String) -> String {
        var s = "\(name): gauge stage"
        if let n = nowStage { s += " \(String(format: "%.1f", n)) ft now" }
        if let c = crestStage { s += ", forecast crest \(String(format: "%.1f", c)) ft\(crestWhen.map { " (\($0))" } ?? "")" }
        if let f = floodStage { s += "; flood stage is \(String(format: "%.1f", f)) ft" }
        return s + " (\(category.lowercased())). Gauge stage is the river or tide height at the gauge, not the depth at your spot."
    }
}
