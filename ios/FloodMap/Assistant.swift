import Foundation
import FoundationModels
import CoreLocation
import FirebaseAILogic

// MARK: - Facts for one question (built on the main actor from local data; the tools only read it)

struct AskContext: Sendable {
    let place: String
    let zone: String
    let water: String
    let shelters: String
    let gauges: String
    let todo: [String: String]
    let online: Bool
}

enum AskSource: String, Sendable {
    case onDevice = "ON DEVICE", cloud = "CLOUD", rules = "ON DEVICE · DATA ONLY"
}

enum AskMode: String, CaseIterable, Identifiable {
    case auto, device, cloud
    var id: String { rawValue }
    var label: String { self == .auto ? "Auto" : self == .device ? "On device" : "Cloud" }
}

// MARK: - Tools over the local data (same tools for Apple's on-device model and for Gemini)

@Generable
struct SpotArgs {
    @Guide(description: "Leave empty. The app always uses the user's current spot.")
    var place: String
}

@Generable
struct WaterArgs {
    @Guide(description: "Which flood to check", .anyOf(["100-year", "forecast", "now", "record", "all"]))
    var scenario: String
}

@Generable
struct TodoArgs {
    @Guide(description: "The user's situation", .anyOf(["general", "driving", "trapped", "evacuating", "after"]))
    var situation: String
}

struct MyZoneTool: Tool {
    let name = "my_zone"
    let description = "FEMA flood zone and risk at the user's spot, ground elevation, and active NWS flood alerts there."
    let ctx: AskContext
    func call(arguments: SpotArgs) async throws -> String {
        flog.notice("[Flood] tool my_zone called")
        ToolLog.shared.add("my_zone")
        return ctx.zone
    }
}

struct WaterTool: Tool {
    let name = "water_height_at_me"
    let description = "How deep flood water could get at the user's spot (feet, and compared with an adult 5'9\"), for the FEMA 100-year flood, the NWS forecast crest, the water level now, or the record crest, with method and uncertainty."
    let ctx: AskContext
    func call(arguments: WaterArgs) async throws -> String {
        flog.notice("[Flood] tool water_height_at_me called scenario=\(arguments.scenario, privacy: .public)")
        ToolLog.shared.add("water_height_at_me(\(arguments.scenario))")
        return ctx.water
    }
}

struct ShelterTool: Tool {
    let name = "nearest_shelter"
    let description = "Nearest emergency shelters to the user: name, distance, direction, address, whether FEMA reports them open, and flood-area warnings."
    let ctx: AskContext
    func call(arguments: SpotArgs) async throws -> String {
        flog.notice("[Flood] tool nearest_shelter called")
        ToolLog.shared.add("nearest_shelter")
        return await Assistant.shelterSay() ?? ctx.shelters
    }
}

struct GaugeTool: Tool {
    let name = "gauge_status"
    let description = "NOAA river and tide gauges near the user: water level now, forecast crest, flood category, and what NWS says happens at that level."
    let ctx: AskContext
    func call(arguments: SpotArgs) async throws -> String {
        flog.notice("[Flood] tool gauge_status called")
        ToolLog.shared.add("gauge_status")
        return ctx.gauges
    }
}

struct TodoTool: Tool {
    let name = "what_to_do"
    let description = "Official flood safety actions (NWS, FEMA, Ready.gov) for the user's situation."
    let ctx: AskContext
    func call(arguments: TodoArgs) async throws -> String {
        flog.notice("[Flood] tool what_to_do called situation=\(arguments.situation, privacy: .public)")
        ToolLog.shared.add("what_to_do(\(arguments.situation))")
        return ctx.todo[arguments.situation] ?? ctx.todo["general"] ?? ""
    }
}

/// Which tools the model called for the current question (tools run off the main actor).
final class ToolLog: @unchecked Sendable {
    static let shared = ToolLog()
    private let lock = NSLock()
    private var names: [String] = []
    func reset() { lock.lock(); names = []; lock.unlock() }
    func add(_ n: String) { lock.lock(); names.append(n); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return names }
}

/// What neighbors on the local mesh are reporting (posts and open needs), for questions like "is 5th Street passable?".
struct NeighborhoodTool: Tool {
    let name = "neighborhood"
    let description = "What nearby neighbors on the phone-to-phone mesh have posted: hazards, road conditions, who needs help, who offers help. Use for questions about what is happening nearby or what neighbors are saying."
    func call(arguments: SpotArgs) async throws -> String {
        flog.notice("[Flood] tool neighborhood called")
        ToolLog.shared.add("neighborhood")
        return await MainActor.run { Mesh.shared.on ? "Neighbors' posts, newest first: " + Mesh.shared.feedText.replacingOccurrences(of: "\n", with: " | ") : "The neighbor mesh is off. Turn it on in the Neighbors tab." }
    }
}

@Generable
struct RouteArgs {
    @Guide(description: "Start: 'here' for the user's current spot, or a place, street, address or 'lat,lon'")
    var from: String
    @Guide(description: "Destination: a place, street, address, 'lat,lon', or 'nearest shelter'")
    var to: String
    @Guide(description: "Travel mode", .anyOf(["drive", "walk"]))
    var mode: String
}

struct RouteTool: Tool {
    let name = "route"
    let description = "Directions between two places that avoid flooded roads and FEMA flood zones, computed on the phone from the saved road map. Use for 'how do I get to', 'route to the shelter', 'safe way to'."
    func call(arguments: RouteArgs) async throws -> String {
        flog.notice("[Flood] tool route called from=\(arguments.from, privacy: .public) to=\(arguments.to, privacy: .public) mode=\(arguments.mode, privacy: .public)")
        ToolLog.shared.add("route")
        return await Router.toolRoute(from: arguments.from, to: arguments.to, mode: arguments.mode)
    }
}

// MARK: - Hybrid assistant

enum AssistantError: LocalizedError {
    case timeout(Int)
    var errorDescription: String? { if case .timeout(let s) = self { return "Cloud did not answer in \(s) s" }; return nil }
}

enum Assistant {
    static let cloudTimeout = 12

    static func instructions(_ c: AskContext) -> String {
        """
        You are HighGround, a flood safety assistant on an iPhone, used during floods, often with no internet.
        The user is at: \(c.place).
        Call the tool that answers the question. Each tool returns ready sentences.
        Answer with the relevant tool sentence or sentences copied word for word, joined if needed.
        Do not change, round, convert or add any number, and do not add advice that no tool gave.
        Answer the question first. Plain text, no lists, no markdown.
        """
    }

    /// Every tool text is a ready `say` sentence from Say.swift: deterministic numbers, labelled units.
    @MainActor static func context(_ s: Store, question: String = "") -> AskContext {
        let r = s.report
        let here = s.alertsHere
        let warning = here.contains { $0.isFlood && $0.event.localizedCaseInsensitiveContains("warning") }
        let nowOrForecast = [r?.scenario(.now)?.depthFt, r?.scenario(.forecast)?.depthFt].compactMap { $0 }.max()
        let q = question.lowercased()
        let asked = ["help", "trapped", "emergency", "911", "danger", "drowning", "stuck"].contains { q.contains($0) }
        let urgent = Say.urgent(warningActive: warning, depthNowOrForecast: nowOrForecast, askedForHelp: asked)
        let alerts = here.filter(\.isFlood).prefix(2).map { "\($0.event)\($0.endDate.map { " until " + When.short($0) } ?? "")" }

        let zone = Say.zone(zone: r?.zone?.zone, subtype: r?.zone?.subtype ?? "", bfe: r?.bfe?.ft ?? r?.zone?.bfe, alerts: Array(alerts), urgent: urgent)
        let labels: [ScenarioKind: String] = [.base: "100-year flood", .forecast: "forecast crest", .now: "water now", .record: "record crest"]
        let water = r.map { rep in Say.water(ScenarioKind.allCases.map { k in (labels[k] ?? k.rawValue, rep.scenario(k)?.depthFt) }, why: rep.scenario(.base)?.method) } ?? "No location yet."

        var shelters = "No shelter data for this spot."
        if let p = s.point, let first = s.nearestShelters(1).first {
            let (sh, m) = first
            shelters = Say.shelter(name: sh.title, straightMeters: m, bearing: Geo.bearing(from: p, to: Pt(x: sh.lon, y: sh.lat)), roadMeters: nil, open: sh.open,
                                   inFloodArea: sh.inFloodplain, floodZone: sh.inFloodZone ? sh.fld_zone : nil, org: sh.orgName)
        }

        var gs: [String] = []
        for n in (r?.gauges ?? []).prefix(2) {
            let g = n.gauge, c = g.crest()
            gs.append(Say.gauge(name: g.name, nowStage: g.latest?.v, crestStage: c?.v, crestWhen: c?.date.map(When.short), floodStage: g.categories.minor, category: g.worst.label))
        }
        let gauges = gs.isEmpty ? "No gauges near this spot in the saved data." : gs.joined(separator: " ")

        let g = s.guidance
        let lead = urgent ? Say.urgentLine + " " : ""
        let todo: [String: String] = [
            "general": lead + (g?.now.dropFirst().prefix(2).joined(separator: " ") ?? "") + " " + (g?.facts.first ?? ""),
            "driving": (g?.driving.prefix(2).joined(separator: " ") ?? "") + " " + (g?.facts.dropFirst(2).first ?? ""),
            "trapped": Say.urgentLine + " " + (g?.trapped.prefix(2).joined(separator: " ") ?? ""),
            "evacuating": lead + (g?.now.first ?? "") + " " + (g?.driving.first ?? ""),
            "after": (g?.water ?? []).prefix(2).joined(separator: " "),
        ]
        let regionName: String = r?.region.map { ", " + $0.name } ?? ""
        return AskContext(place: s.spotLabel + regionName, zone: zone, water: water, shelters: shelters, gauges: gauges, todo: todo, online: s.online)
    }

    /// Shelter sentence with straight-line AND road distance (nearest by flood-avoiding route).
    @MainActor static func shelterSay() async -> String? {
        guard let p = Store.shared.point,
              let r = await Router.shared.routeToNearestShelter(from: p, fromName: Store.shared.spotLabel, mode: .drive),
              let sh = (Store.shared.shelters?.value.shelters ?? []).min(by: { Geo.dist($0.coord, CLLocationCoordinate2D(latitude: r.to.y, longitude: r.to.x)) < Geo.dist($1.coord, CLLocationCoordinate2D(latitude: r.to.y, longitude: r.to.x)) }) else { return nil }
        let skipped = Router.shared.lastSkippedInZone
        return Say.shelter(name: sh.title, straightMeters: Geo.dist(p, r.to), bearing: Geo.bearing(from: p, to: r.to), roadMeters: r.meters, open: sh.open,
                           inFloodArea: sh.inFloodplain, floodZone: sh.inFloodZone ? sh.fld_zone : nil, org: sh.orgName,
                           skipped: skipped > 0 ? "Skipped \(skipped) closer site\(skipped == 1 ? "" : "s") in a FEMA flood zone." : nil)
    }

    static func tools(_ c: AskContext) -> [any Tool] {
        [MyZoneTool(ctx: c), WaterTool(ctx: c), ShelterTool(ctx: c), GaugeTool(ctx: c), TodoTool(ctx: c), RouteTool(), NeighborhoodTool()]
    }

    /// Cloud when online (richer answer), Apple's on-device model offline or if the cloud fails,
    /// and the plain tool data if neither model is available — the app never goes silent.
    @MainActor static func ask(_ q: String, store: Store, mode: AskMode) async -> (String, AskSource, Int) {
        let t0 = Date()
        ToolLog.shared.reset()
        let c = context(store, question: q)
        let device = SystemLanguageModel.default.isAvailable
        let cloudOK = Cloud.enabled && store.online
        flog.notice("[Flood] ask start chars=\(q.count) mode=\(mode.rawValue, privacy: .public) online=\(store.online) cloud=\(Cloud.enabled) device_model=\(device)")
        if mode != .device && cloudOK {
            do {
                let text = try await withTimeout(cloudTimeout) {
                    let session = LanguageModelSession(model: Cloud.gemini, tools: tools(c), instructions: instructions(c))
                    return try await session.respond(to: q).content
                }
                flog.notice("[Flood] ask answered CLOUD in \(When.ms(since: t0)) ms chars=\(text.count)")
                return (text, .cloud, When.ms(since: t0))
            } catch {
                flog.error("[Flood] ask cloud failed after \(When.ms(since: t0)) ms: \(String(reflecting: error), privacy: .public) -> on-device")
            }
        }
        if mode != .cloud || !cloudOK, device {
            do {
                let session = LanguageModelSession(model: SystemLanguageModel.default, tools: tools(c), instructions: instructions(c))
                let text = try await session.respond(to: q).content
                flog.notice("[Flood] ask answered ON DEVICE in \(When.ms(since: t0)) ms chars=\(text.count)")
                return (text, .onDevice, When.ms(since: t0))
            } catch {
                flog.error("[Flood] ask on-device failed after \(When.ms(since: t0)) ms: \(String(reflecting: error), privacy: .public) -> data only")
            }
        }
        let text = rules(q, c)
        flog.notice("[Flood] ask answered DATA ONLY in \(When.ms(since: t0)) ms")
        return (text, .rules, When.ms(since: t0))
    }

    /// No model at all: pick the tool output by keywords.
    static func rules(_ q: String, _ c: AskContext) -> String {
        let s = q.lowercased()
        func has(_ w: [String]) -> Bool { w.contains { s.contains($0) } }
        func use(_ tool: String, _ text: String) -> String { ToolLog.shared.add(tool); return text }
        if has(["route", "directions", "how do i get", "way to", "drive to", "walk to"]) { return use("route", "Open Map → Directions for a flood-avoiding route; the assistant model is not available on this phone.") }
        if has(["shelter", "where should i go", "evacuat", "safe place"]) { return use("nearest_shelter", c.shelters) }
        if has(["deep", "high", "height", "how much water", "waist", "depth"]) { return use("water_height_at_me", c.water) }
        if has(["river", "gauge", "rising", "crest", "tide"]) { return use("gauge_status", c.gauges) }
        if has(["drive", "car", "road"]) { return use("what_to_do(driving)", c.todo["driving"] ?? "") }
        if has(["trapped", "stuck", "attic", "roof"]) { return use("what_to_do(trapped)", c.todo["trapped"] ?? "") }
        if has(["do", "should", "safe", "help"]) { return use("what_to_do(general)", c.todo["general"] ?? "") }
        return use("my_zone", c.zone)
    }

    static func withTimeout<T: Sendable>(_ seconds: Int, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { g in
            g.addTask {
                let t0 = Date()
                flog.notice("[Flood] cloud call start model=\(Cloud.modelName, privacy: .public)")
                let r = try await op()
                flog.notice("[Flood] cloud call ok in \(When.ms(since: t0)) ms")
                return r
            }
            g.addTask { try await Task.sleep(for: .seconds(seconds)); throw AssistantError.timeout(seconds) }
            defer { g.cancelAll() }
            guard let r = try await g.next() else { throw AssistantError.timeout(seconds) }
            return r
        }
    }

    nonisolated static func modelStatus() -> String {
        switch SystemLanguageModel.default.availability {
        case .available: "on-device model ready (Firebase AI Logic)"
        case .unavailable(.appleIntelligenceNotEnabled): "Turn on Apple Intelligence for the on-device assistant"
        case .unavailable(.modelNotReady): "On-device model downloading"
        case .unavailable(.deviceNotEligible): "No on-device model on this iPhone"
        default: "On-device model unavailable"
        }
    }
}
