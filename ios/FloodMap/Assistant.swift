import Foundation
import FoundationModels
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
        log.notice("[Flood] tool my_zone called")
        ToolLog.shared.add("my_zone")
        return ctx.zone
    }
}

struct WaterTool: Tool {
    let name = "water_height_at_me"
    let description = "How deep flood water could get at the user's spot (feet, and compared with an adult 5'9\"), for the FEMA 100-year flood, the NWS forecast crest, the water level now, or the record crest, with method and uncertainty."
    let ctx: AskContext
    func call(arguments: WaterArgs) async throws -> String {
        log.notice("[Flood] tool water_height_at_me called scenario=\(arguments.scenario, privacy: .public)")
        ToolLog.shared.add("water_height_at_me(\(arguments.scenario))")
        return ctx.water
    }
}

struct ShelterTool: Tool {
    let name = "nearest_shelter"
    let description = "Nearest emergency shelters to the user: name, distance, direction, address, whether FEMA reports them open, and flood-area warnings."
    let ctx: AskContext
    func call(arguments: SpotArgs) async throws -> String {
        log.notice("[Flood] tool nearest_shelter called")
        ToolLog.shared.add("nearest_shelter")
        let road = await Assistant.shelterRoad()
        return ctx.shelters + (road.isEmpty ? "" : " By road: " + road)
    }
}

struct GaugeTool: Tool {
    let name = "gauge_status"
    let description = "NOAA river and tide gauges near the user: water level now, forecast crest, flood category, and what NWS says happens at that level."
    let ctx: AskContext
    func call(arguments: SpotArgs) async throws -> String {
        log.notice("[Flood] tool gauge_status called")
        ToolLog.shared.add("gauge_status")
        return ctx.gauges
    }
}

struct TodoTool: Tool {
    let name = "what_to_do"
    let description = "Official flood safety actions (NWS, FEMA, Ready.gov) for the user's situation."
    let ctx: AskContext
    func call(arguments: TodoArgs) async throws -> String {
        log.notice("[Flood] tool what_to_do called situation=\(arguments.situation, privacy: .public)")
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
        log.notice("[Flood] tool route called from=\(arguments.from, privacy: .public) to=\(arguments.to, privacy: .public) mode=\(arguments.mode, privacy: .public)")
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
        You are Flood Map, a flood safety assistant on an iPhone, used during floods, often with no internet.
        The user is at: \(c.place).
        Always call a tool to get facts. Use only numbers the tools give you; never guess depths, places or times.
        Answer in at most three short sentences, plain words, no lists, no markdown.
        When you give a distance, say whether it is straight line or by road, exactly as the tool says.
        Say how old the data is when it matters, and say plainly when something is an estimate.
        If life is in danger, tell them to call 911 and get to higher ground first.
        """
    }

    @MainActor static func context(_ s: Store) -> AskContext {
        let r = s.report
        var zone = "Place: \(s.spotLabel)\(s.isSimulated ? " (simulated location for the demo)" : "")."
        if let r {
            if let z = r.zone { zone += " FEMA flood zone \(z.zone): \(z.risk.title.lowercased()). \(Flood.zoneMeaning(z))" }
            else { zone += r.region == nil ? " Outside the offline flood maps." : " No FEMA zone polygon here." }
            if let g = r.ground { zone += String(format: " Ground %.1f ft above sea level (NAVD88, %@).", g.ft, g.source) }
            zone += " Flood map: \(r.zonesSource), downloaded \(r.zonesFetched.map(When.short) ?? "?")."
        }
        let here = s.alertsHere
        if here.isEmpty { zone += " No active NWS alert covers this spot in the saved data." }
        for a in here.prefix(3) { zone += " ACTIVE: \(a.event) until \(a.endDate.map(When.short) ?? "?") (\(a.sender)). \(a.headline)" }
        if let f = s.alerts?.fetched { zone += " Alerts as of \(When.short(f)) (\(When.age(f)))\(s.online ? "" : ", phone is offline")." }

        var water = ""
        if let r {
            for sc in r.scenarios {
                if let d = sc.depthFt {
                    let what = d > 0.05 ? "\(Depth.feet(d)) deep, \(Depth.band(d).lowercased()) on an adult 5'9\"" : "dry: water stays \(Depth.feet(-d)) below ground"
                    let car: String = Depth.carLine(d) ?? ""
                    let asOf: String = sc.asOf.map { " As of " + When.short($0) + "." } ?? ""
                    water += sc.title + ": " + what + ". " + car + " Method: " + sc.method + asOf + " "
                    if !sc.uncertainty.isEmpty {
                        let u: String = sc.kind == .base ? "depth at the door can differ by a foot or more" : "bathtub estimate, can be several feet off"
                        water += "Uncertainty: " + u + ". "
                    }
                } else {
                    water += "\(sc.title): no estimate (\(sc.method)) "
                }
            }
        } else { water = "No location yet." }

        var shelters = ""
        if let p = s.point {
            let near = s.nearestShelters(3)
            let open = s.shelters?.value.open_now ?? 0
            shelters = open == 0 ? "FEMA reports no open shelters nearby right now; these are designated shelter buildings, not confirmed open (call 211 or check local news). " : ""
            for (sh, m) in near {
                let dir = Geo.bearing(from: p, to: Pt(x: sh.lon, y: sh.lat))
                let status: String = sh.open ? "OPEN" : "not reported open"
                let fp: String = sh.inFloodplain ? ", in a flood area" : ""
                shelters += sh.title + ", " + Geo.miles(m) + " away (straight line) " + dir + ", " + sh.addressLine + ", " + status + fp + ". "
            }
            if let f = s.shelters?.fetched { shelters += "Shelter list as of \(When.short(f))." }
        }

        var gauges = ""
        for n in (r?.gauges ?? []).prefix(4) {
            let g = n.gauge
            gauges += "\(g.name) (\(Geo.miles(n.meters)) away): "
            if let o = g.latest { gauges += String(format: "now %.1f ft (%@), ", o.v, o.date.map { When.age($0) } ?? "") }
            if let c = g.crest() { gauges += String(format: "forecast crest %.1f ft at %@ (%@), ", c.v, c.date.map(When.short) ?? "", g.category(of: c.v).label.lowercased()) }
            if let m = g.categories.minor { gauges += String(format: "flood stage %.1f ft. ", m) } else { gauges += "no flood stage set. " }
            if let c = g.crest(), let imp = g.impacts.filter({ $0.stage <= c.v }).max(by: { $0.stage < $1.stage }) { gauges += "NWS: at \(imp.stage) ft, \(imp.text) " }
        }
        if gauges.isEmpty { gauges = "No gauges near this spot in the saved data." }
        else if let f = s.gauges?.fetched { gauges += "Gauge data as of \(When.short(f)) (\(When.age(f)))." }

        let g = s.guidance
        let risky = (r?.risk).map { [.high, .high_coastal, .floodway].contains($0) } ?? false
        var general = (g?.now ?? []).joined(separator: " ")
        if risky && !here.isEmpty { general = "You are in a high-risk flood zone under an active alert: be ready to leave and go to higher ground now. " + general }
        let todo: [String: String] = [
            "general": general + " " + (g?.facts.prefix(3).joined(separator: " ") ?? ""),
            "driving": (g?.driving ?? []).joined(separator: " ") + " " + (g?.facts.dropFirst(1).prefix(3).joined(separator: " ") ?? ""),
            "trapped": (g?.trapped ?? []).joined(separator: " "),
            "evacuating": general + " " + (g?.driving.first ?? ""),
            "after": (g?.water ?? []).joined(separator: " "),
        ]
        let regionName: String = r?.region.map { ", " + $0.name } ?? ""
        return AskContext(place: s.spotLabel + regionName, zone: zone, water: water, shelters: shelters, gauges: gauges, todo: todo, online: s.online)
    }

    /// Road distance to the nearest shelter, so answers never mix straight-line and road miles unlabelled.
    @MainActor static func shelterRoad() async -> String {
        guard let p = Store.shared.point, let s = Store.shared.nearestShelters(1).first?.0 else { return "" }
        return await Router.roadLine(to: s, from: p) ?? ""
    }

    static func tools(_ c: AskContext) -> [any Tool] {
        [MyZoneTool(ctx: c), WaterTool(ctx: c), ShelterTool(ctx: c), GaugeTool(ctx: c), TodoTool(ctx: c), RouteTool()]
    }

    /// Cloud when online (richer answer), Apple's on-device model offline or if the cloud fails,
    /// and the plain tool data if neither model is available — the app never goes silent.
    @MainActor static func ask(_ q: String, store: Store, mode: AskMode) async -> (String, AskSource, Int) {
        let t0 = Date()
        ToolLog.shared.reset()
        let c = context(store)
        let device = SystemLanguageModel.default.isAvailable
        let cloudOK = Cloud.enabled && store.online
        log.notice("[Flood] ask start chars=\(q.count) mode=\(mode.rawValue, privacy: .public) online=\(store.online) cloud=\(Cloud.enabled) device_model=\(device)")
        if mode != .device && cloudOK {
            do {
                let text = try await withTimeout(cloudTimeout) {
                    let session = LanguageModelSession(model: Cloud.gemini, tools: tools(c), instructions: instructions(c))
                    return try await session.respond(to: q).content
                }
                log.notice("[Flood] ask answered CLOUD in \(When.ms(since: t0)) ms chars=\(text.count)")
                return (text, .cloud, When.ms(since: t0))
            } catch {
                log.error("[Flood] ask cloud failed after \(When.ms(since: t0)) ms: \(String(reflecting: error), privacy: .public) -> on-device")
            }
        }
        if mode != .cloud || !cloudOK, device {
            do {
                let session = LanguageModelSession(model: SystemLanguageModel.default, tools: tools(c), instructions: instructions(c))
                let text = try await session.respond(to: q).content
                log.notice("[Flood] ask answered ON DEVICE in \(When.ms(since: t0)) ms chars=\(text.count)")
                return (text, .onDevice, When.ms(since: t0))
            } catch {
                log.error("[Flood] ask on-device failed after \(When.ms(since: t0)) ms: \(String(reflecting: error), privacy: .public) -> data only")
            }
        }
        let text = rules(q, c)
        log.notice("[Flood] ask answered DATA ONLY in \(When.ms(since: t0)) ms")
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
                log.notice("[Flood] cloud call start model=\(Cloud.modelName, privacy: .public)")
                let r = try await op()
                log.notice("[Flood] cloud call ok in \(When.ms(since: t0)) ms")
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
        case .available: "Apple on-device model ready"
        case .unavailable(.appleIntelligenceNotEnabled): "Turn on Apple Intelligence for the on-device assistant"
        case .unavailable(.modelNotReady): "On-device model downloading"
        case .unavailable(.deviceNotEligible): "No on-device model on this iPhone"
        default: "On-device model unavailable"
        }
    }
}
