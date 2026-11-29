import SwiftUI
import FoundationModels
import FirebaseAILogic

// The route check. The road graph and the flood layers pick the route; then Firebase AI looks at it against everything
// the phone knows: what other phones reported over the mesh, the FEMA flood zones and the street map saved on the
// phone, the NOAA / NWS forecast-water map, and active flood alerts. Gemini through Firebase AI Logic when online, the
// on-device model when not. It returns a verdict and a reason; it does not change the route.

@Generable
struct RouteVerdict {
    @Guide(description: "go: nothing in the facts speaks against this route. caution: part of it is in a flood zone, or a report or alert is near it. do not go: a report, the forecast water or an alert says a street on it is flooded or closed.", .anyOf(["go", "caution", "do not go"]))
    var verdict: String
    @Guide(description: "One or two short sentences, at most 30 words, from the facts given only. Name the street or the report that matters, if any.")
    var reason: String
    @Guide(description: "true if a report from another phone speaks about a street or place on this route")
    var reportOnRoute: Bool
}

@MainActor
@Observable
final class RouteChecker {
    static let shared = RouteChecker()
    struct Checked: Hashable { let verdict: String; let reason: String; let source: AskSource; let ms: Int; let against: [String]; let reports: [String] }
    private(set) var results: [UUID: Checked] = [:]
    private(set) var busy: UUID?

    static let instructions = "You check a walking or driving route to safety during a flood, for the person about to take it. You are given the route and what this phone knows: flood zones, forecast water, alerts, and what other phones nearby reported. Judge only from those facts. Do not invent streets, depths or closures. When you mention a report from another phone, copy its street names and wording exactly as given; never shorten \"between 4th and 6th\" to a single street."

    func check(_ r: RouteResult, store: Store) async {
        guard results[r.id] == nil, busy != r.id else { return }
        busy = r.id
        defer { if busy == r.id { busy = nil } }
        let t0 = Date()
        let heard = Mesh.shared.heardReports
        let alerts = store.alertsHere.filter(\.isFlood).prefix(3).map(\.event)
        var against = ["street map saved on the phone", "FEMA flood zones"]
        var facts = [
            "Route: \(r.mode == .drive ? "drive" : "walk") to \(r.toName), \(Say.mi(r.meters)), \(Say.minutes(r.seconds)).",
            "Streets, in order: " + r.steps.prefix(10).map(\.text).joined(separator: "; "),
            "FEMA flood zones (saved map): \(r.zoneUsed) segment\(r.zoneUsed == 1 ? "" : "s") of this route are inside a mapped flood zone; these are parts that could not be avoided, with no active flooding reported on them. The route already avoids \(r.avoided) flood-zone or flooded segment\(r.avoided == 1 ? "" : "s") that the shortest way would use.",
        ]
        if !r.inundNote.isEmpty {
            facts.append("NOAA / NWS forecast-water map: \(r.underwaterUsed) segment\(r.underwaterUsed == 1 ? "" : "s") of this route forecast under water, \(r.underwaterAvoided) avoided. \(r.inundNote)")
            against.append("NOAA forecast water")
        }
        if !alerts.isEmpty { facts.append("Active flood alerts here: " + alerts.joined(separator: ", ")); against.append("NWS alerts") }
        if heard.isEmpty { facts.append("Reports from other phones nearby: none received.") }
        else { facts.append("Reports from other phones nearby:\n" + heard.joined(separator: "\n")); against.append("\(heard.count) report\(heard.count == 1 ? "" : "s") from other phones") }
        let prompt = facts.joined(separator: "\n") + "\nIs this route safe to take now?"
        let device = !store.online || !Cloud.enabled || UserDefaults.standard.string(forKey: "askMode") == AskMode.device.rawValue
        var got: RouteVerdict?, source = AskSource.rules
        if !device {
            got = try? await Assistant.withTimeout(12) { try await LanguageModelSession(model: Cloud.gemini, instructions: Self.instructions).respond(to: prompt, generating: RouteVerdict.self).content }
            if got != nil { source = .cloud }
        }
        if got == nil, SystemLanguageModel.default.isAvailable {
            do { got = try await LanguageModelSession(model: SystemLanguageModel.default, instructions: Self.instructions).respond(to: prompt, generating: RouteVerdict.self).content; source = .onDevice }
            catch { flog.error("[Flood] route check on-device failed: \(String(reflecting: error), privacy: .public)") }
        }
        let ms = When.ms(since: t0)
        guard var v = got else {
            flog.error("[Flood] route check: no model answered in \(ms) ms")
            return
        }
        // the model may not call a route with flooded segments "go"
        if v.verdict == "go", r.underwaterUsed > 0 || r.blockedUsed > 0 { v.verdict = "caution" }
        // what the other phones said is shown as they said it, next to the model's reason
        let said = heard.prefix(3).map { $0.replacingOccurrences(of: "- another phone's agent answered: ", with: "").replacingOccurrences(of: "another phone reported: ", with: "").replacingOccurrences(of: "- ", with: "") }
        results[r.id] = Checked(verdict: v.verdict, reason: v.reason, source: source, ms: ms, against: against, reports: Array(said))
        flog.notice("[Flood] route check source=\(source.rawValue, privacy: .public) verdict=\(v.verdict, privacy: .public) report_on_route=\(v.reportOnRoute) against=[\(against.joined(separator: ", "), privacy: .public)] heard=\(heard.count) zone_segments=\(r.zoneUsed) underwater=\(r.underwaterUsed) ms=\(ms) reason=\(v.reason, privacy: .public)")
    }
}

/// On the route card: "Checked by Firebase AI", the verdict, the reason, and what it was checked against.
struct RouteCheckRow: View {
    let route: RouteResult
    let store: Store
    var body: some View {
        let c = RouteChecker.shared
        VStack(alignment: .leading, spacing: 4) {
            if let r = c.results[route.id] {
                let color: Color = r.verdict == "go" ? .green : r.verdict == "caution" ? .orange : .red
                HStack(spacing: 6) {
                    Image(systemName: r.verdict == "go" ? "checkmark.shield.fill" : "exclamationmark.shield.fill").foregroundStyle(color)
                    Text(r.verdict == "go" ? "Route checked: go" : r.verdict == "caution" ? "Route checked: take care" : "Route checked: do not go").font(.subheadline.weight(.bold)).foregroundStyle(color)
                    Spacer(minLength: 4)
                    Text((r.source == .cloud ? "Gemini" : "On device") + " · Firebase AI Logic · " + String(format: "%.1f s", Double(r.ms) / 1000)).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                }
                Text(r.reason).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                ForEach(r.reports, id: \.self) { t in
                    Label(t, systemImage: "iphone.radiowaves.left.and.right").font(.footnote).fixedSize(horizontal: false, vertical: true)
                }
                Text("Checked against: " + r.against.joined(separator: " · ")).font(.footnote.weight(.semibold)).foregroundStyle(Theme.text.opacity(0.75)).fixedSize(horizontal: false, vertical: true)
            } else if c.busy == route.id {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Firebase AI is checking this route…").font(.subheadline.weight(.semibold)) }
            }
        }
        .task(id: route.id) { await c.check(route, store: store) }
    }
}
