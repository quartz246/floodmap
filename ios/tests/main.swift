// Unit test of the assistant's say-builders (ios/FloodMap/Say.swift), run on CI:
//   swiftc ios/FloodMap/Say.swift ios/tests/main.swift -o saytest && ./saytest
// Inputs: Hoboken demo place 500 Jefferson Street from the pack (Python, 2026-11-27 ~08:45 UTC snapshot):
// 1 m ground 4.51 ft NAVD88, zone AE, BFE 9 ft; The Battery gauge (BATN6, MLLW, NAVD88 offset -2.77):
// now 3.78 ft, forecast crest 6.9 ft (minor flood stage 7.0), record 13.88 ft (Sandy 2012);
// nearest shelter Hoboken HS 0.34 mi NE straight line, 0.48 mi / 1.2 min by safe drive route with 8 SFHA
// segments unavoidable under the coastal flood warning (avoided 0).
import Foundation

var failures = 0
func check(_ name: String, _ got: String, contains: [String], not: [String] = []) {
    let ok = contains.allSatisfy { got.contains($0) } && not.allSatisfy { !got.contains($0) }
    if !ok { failures += 1 }
    print("\(ok ? "PASS" : "FAIL") \(name)\n     \(got)")
}

let ground = 4.51, bfe = 9.0, off = -2.77
let base = bfe - ground, now = 3.78 + off - ground, crest = 6.9 + off - ground, record = 13.88 + off - ground

for warning in [true, false] {
    print("\n== Hoboken, 500 Jefferson Street, coastal flood warning \(warning ? "ACTIVE" : "not active") ==")
    let urgent = Say.urgent(warningActive: warning, depthNowOrForecast: max(now, crest), askedForHelp: false)
    let alerts = warning ? ["Coastal Flood Warning until 6:00 AM"] : []
    // Q1 "Am I in a flood zone?"
    check("Q1 my_zone", Say.zone(zone: "AE", subtype: "", bfe: bfe, alerts: alerts, urgent: urgent),
          contains: ["zone AE", "1%-a-year flood zone (high risk)", "Base flood elevation 9 ft"], not: ["911"])
    // Q2 "How deep could it get here?"
    check("Q2 water_height_at_me", Say.water([("100-year flood", base), ("forecast crest", crest), ("water now", now), ("record crest (2012)", record)]),
          contains: ["100-year flood: about 4.5 ft at this spot (chest to shoulder-deep on an adult)", "forecast crest: dry here"], not: ["gauge stage"])
    // Q3 "Where's the nearest shelter?"
    check("Q3 nearest_shelter", Say.shelter(name: "Hoboken HS", straightMeters: 0.34 * 1609.344, bearing: "northeast", roadMeters: 0.48 * 1609.344, open: false, inFloodArea: false),
          contains: ["0.34 mi away (straight line)", "0.48 mi by road", "not reported open by FEMA; call 211"])
    // Q4 "How do I get there safely?"
    check("Q4 route", Say.route(to: "Hoboken HS", meters: 0.48 * 1609.344, seconds: 72, mode: "drive", blocked: warning ? 8 : 0, zone: warning ? 0 : 8, avoided: 0,
                                why: warning ? "Nearest by safe route under the active flood warning." : ""),
          contains: ["0.48 mi by road", "about 1 min driving"], not: ["no flooded or flood-zone segments"])
}
print("\n== Shelter in a flood zone (Hoboken HS is in AE per tools/annotate_shelters.py) ==")
check("shelter zone warning + org", Say.shelter(name: "St. Peter & Paul Church", straightMeters: 0.46 * 1609.344, bearing: "east", roadMeters: 0.6 * 1609.344, open: false, inFloodArea: false,
                                                floodZone: nil, org: "Red Cross Of Northern New Jersey", skipped: "Skipped 1 closer site in a FEMA flood zone."),
      contains: ["run by Red Cross", "Skipped 1 closer site in a FEMA flood zone", "call 211"])
check("in-zone shelter warned", Say.shelter(name: "Hoboken HS", straightMeters: 549, bearing: "northeast", roadMeters: 772, open: false, inFloodArea: true, floodZone: "AE"),
      contains: ["Warning: it is in FEMA flood zone AE"])
print("\n== Extra checks ==")
check("urgent only with warning + knee-deep now/forecast", "\(Say.urgent(warningActive: true, depthNowOrForecast: 1.7, askedForHelp: false)) \(Say.urgent(warningActive: true, depthNowOrForecast: 0.5, askedForHelp: false)) \(Say.urgent(warningActive: false, depthNowOrForecast: 3, askedForHelp: false)) \(Say.urgent(warningActive: false, depthNowOrForecast: nil, askedForHelp: true))", contains: ["true false false true"])
check("band 4.7", Depth.band(4.7), contains: ["Chest to shoulder-deep"])
check("gauge sentence labels stage", Say.gauge(name: "New York Harbor at The Battery", nowStage: 3.78, crestStage: 6.9, crestWhen: "10:00 AM", floodStage: 7.0, category: "No flooding"),
      contains: ["gauge stage 3.8 ft now", "not the depth at your spot"])
print(failures == 0 ? "\nALL PASS" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
