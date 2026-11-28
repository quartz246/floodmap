import Foundation
import SwiftUI
import CoreLocation
import MultipeerConnectivity
import MapLibre
import FoundationModels
import FirebaseAILogic
import FirebaseFirestore

// Neighbor mesh: phones running Flood Map find each other over Bluetooth and peer-to-peer Wi-Fi (MultipeerConnectivity),
// with no internet and no cell signal. Each phone's assistant works for its owner:
//  - the requester's assistant turns "my son needs an asthma inhaler" into a typed Need and sends it out;
//  - every phone relays it onward (hop count, de-duplicated by id), so it travels phone to phone;
//  - a helper's assistant checks the need against what its owner said they can offer, and ASKS THE OWNER before answering;
//  - once someone says yes, the requester's phone picks a meeting point outside the flood zone and both get a route;
//  - the first phone in the chain that is online also saves the need to Firestore, so it leaves the dead zone.
// Rules built in: opt-in only; nothing is offered or located without a tap; no medical advice; this never replaces 911.

struct MeshNeed: Codable, Hashable, Sendable {
    var category: String      // medical, water, food, power, transport, shelter, rescue, other
    var item: String
    var urgency: String       // now, today, later
    var summary: String
}

struct MeshMsg: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var kind: String          // need | offer | meetup | post (neighborhood chat) | hello (presence, area only)
    var tag: String? = nil    // post: danger | road | need | offer | info
    var from: String          // anonymous id like "N-4F2A", never a name
    var ttl: Int
    var hops: Int
    var at: Double
    var need: MeshNeed? = nil
    var replyTo: String? = nil     // the need this answers
    var to: String? = nil          // addressed peer id (offer -> requester, meetup -> helper)
    var text: String? = nil
    var lat: Double? = nil
    var lon: Double? = nil
    var place: String? = nil
}

@Generable
struct NeedDraft {
    @Guide(description: "Kind of help", .anyOf(["medical", "water", "food", "power", "transport", "shelter", "rescue", "other"]))
    var category: String
    @Guide(description: "The thing or help needed, 1 to 4 words, like 'asthma inhaler'")
    var item: String
    @Guide(description: "How soon", .anyOf(["now", "today", "later"]))
    var urgency: String
    @Guide(description: "One short sentence a stranger can act on. No names, no medical advice.")
    var summary: String
}

/// Privacy guard: before a message leaves this phone, the phone's own AI finds the personal details in it, and the
/// app takes exactly those words out. The model only points; code does the removing, so nothing else changes.
@Generable
struct PersonalDetails {
    @Guide(description: "Every person's name in the message, copied exactly as written. Empty if none.")
    var names: [String]
    @Guide(description: "Phone numbers, emails, and house or apartment numbers, copied exactly as written. Not street names. Empty if none.")
    var numbers: [String]
}

enum PrivacyGuard {
    /// On the phone only, never the cloud: the model lists the personal details, fixed patterns catch what it missed.
    static func scrub(_ text: String) async -> (text: String, removed: [String], by: String) {
        var out = text, removed: [String] = [], by = "patterns"
        func note(_ kind: String) { if !removed.contains(kind) { removed.append(kind) } }
        // 1. Numbers first, by fixed patterns: phone numbers, emails, house numbers. (Measured on the phone: the
        //    on-device model's safety filter refuses a message that still has a phone number in it.)
        for (pattern, kind) in [(#"(\+?\d[\d\s().-]{7,}\d)"#, "a phone number"),
                                (#"[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "an email"),
                                (#"\b\d{1,5}(?=\s+[A-Z][a-z]+\s+(St|Street|Ave|Avenue|Rd|Road|Blvd|Dr|Drive|Ln|Lane|Pl|Place|Ct|Court)\b)"#, "a house number")] {
            if out.range(of: pattern, options: .regularExpression) != nil {
                out = out.replacingOccurrences(of: pattern, with: "", options: .regularExpression); note(kind)
            }
        }
        // 2. Names: the phone's own model reads what is left and points at the people's names; code removes exactly those.
        if SystemLanguageModel.default.isAvailable {
            do {
                let session = LanguageModelSession(model: SystemLanguageModel(guardrails: .permissiveContentTransformations),
                                                   instructions: "You are given a short neighborhood message. Reply with the names of people that appear in it, copied exactly, separated by commas. Street names, places and things are not people. If there is no person's name, reply NONE.")
                let reply = try await session.respond(to: out).content
                by = "on-device model"
                var found = 0
                for raw in reply.split(whereSeparator: { ",;\n".contains($0) }) {
                    let n = raw.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".\"'")))
                    guard n.count >= 2, n.count <= 40, n.uppercased() != "NONE", n.first?.isUppercase == true, out.localizedCaseInsensitiveContains(n) else { continue }
                    // never a street: "Jefferson" in "Jefferson St" stays
                    if out.range(of: NSRegularExpression.escapedPattern(for: n) + #"\s+(St|Street|Ave|Avenue|Rd|Road|Blvd|Dr|Drive|Ln|Lane|Pl|Place|Ct|Court)\b"#, options: .regularExpression) != nil { continue }
                    out = out.replacingOccurrences(of: n, with: "a neighbor", options: .caseInsensitive); note("a name"); found += 1
                }
                flog.notice("[Flood] mesh privacy model names_found=\(found) reply_chars=\(reply.count)")
            } catch {
                flog.error("[Flood] mesh privacy model failed: \(String(reflecting: error), privacy: .public)")
            }
        }
        // 3. Backstop for a name the model did not point at.
        let namePattern = #"(?<=\b(This is|this is|My name is|my name is|I am|I'm) )(?!a neighbor)[A-Z][a-z]+( [A-Z][a-z]+)?"#
        if out.range(of: namePattern, options: .regularExpression) != nil {
            out = out.replacingOccurrences(of: namePattern, with: "a neighbor", options: .regularExpression); note("a name")
        }
        // tidy what the removals left behind ("This is  at  Jefferson St, call me on , we…")
        for (pattern, with) in [(#"\b(This is|this is|My name is|my name is|I am|I'm)\s+(at|on|in)\b"#, "At"), (#"\b(This is|this is|My name is|my name is)\s*[,.]\s*"#, ""),
                                (#",?\s*\b(call|text|reach)( me| us)?( on| at)?\s*(?=[,.]|$)"#, ""), (#"\s+([,.])"#, "$1"), (#",\s*,"#, ","), (#"\s{2,}"#, " ")] {
            out = out.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        if let f = out.first, f.isLowercase { out = f.uppercased() + out.dropFirst() }
        return (out, removed, by)
    }
}

@Generable
struct AreaBrief {
    @Guide(description: "One sentence: what is going on around this person right now, from the neighbors' posts only")
    var headline: String
    @Guide(description: "1 to 4 short points, each from a post: hazards, roads, who needs what, who offers what", .count(1...4))
    var points: [String]
}

@Generable
struct PostTag {
    @Guide(description: "What kind of neighborhood post this is", .anyOf(["danger", "road", "need", "offer", "info"]))
    var tag: String
}

/// A neighbor as others see them: an anonymous id and an area about half a mile wide, never an exact spot.
struct MeshNeighbor: Identifiable, Hashable {
    let id: String
    var lat: Double
    var lon: Double
    var seen = Date()
    var hops = 0
}

struct MeshMeet: Hashable { var name: String; var lat: Double; var lon: Double }

struct MeshPost: Identifiable, Hashable {
    let id: String
    let from: String
    let text: String
    let tag: String
    let at: Date
    let lat: Double?
    let lon: Double?
    let hops: Int
    var mine = false
}

@Generable
struct MatchDraft {
    @Guide(description: "True only if something on the owner's list would really meet this need")
    var canHelp: Bool
    @Guide(description: "The one item from the owner's list that fits, or empty")
    var with: String
}

// MARK: - Radio link (off the main actor: MultipeerConnectivity calls back on its own queues)

final class MeshLink: NSObject, MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate, @unchecked Sendable {
    static let service = "floodmesh"
    let me: MCPeerID
    private let session: MCSession
    private let advertiser: MCNearbyServiceAdvertiser
    private let browser: MCNearbyServiceBrowser
    var onPeers: (@Sendable ([String]) -> Void)?
    var onData: (@Sendable (Data, String) -> Void)?

    init(name: String) {
        me = MCPeerID(displayName: name)
        session = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
        advertiser = MCNearbyServiceAdvertiser(peer: me, discoveryInfo: nil, serviceType: Self.service)
        browser = MCNearbyServiceBrowser(peer: me, serviceType: Self.service)
        super.init()
        session.delegate = self; advertiser.delegate = self; browser.delegate = self
    }

    func start() { advertiser.startAdvertisingPeer(); browser.startBrowsingForPeers() }
    func stop() { advertiser.stopAdvertisingPeer(); browser.stopBrowsingForPeers(); session.disconnect() }

    /// Send to every connected phone except `except` (the one it came from).
    func send(_ data: Data, except: String? = nil) {
        let to = session.connectedPeers.filter { $0.displayName != except }
        guard !to.isEmpty else { return }
        try? session.send(data, toPeers: to, with: .reliable)
    }

    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        onPeers?(session.connectedPeers.map(\.displayName))
    }
    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) { onData?(data, peerID.displayName) }
    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?,
                    invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        invitationHandler(true, session)
    }
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        flog.error("[Flood] mesh advertise failed: \((error as NSError).localizedDescription, privacy: .public)")
    }
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        // Both sides browse and advertise: only the smaller name invites, so two phones never invite each other at once.
        if me.displayName < peerID.displayName { browser.invitePeer(peerID, to: session, withContext: nil, timeout: 20) }
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}
    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        flog.error("[Flood] mesh browse failed: \((error as NSError).localizedDescription, privacy: .public)")
    }
}

// MARK: - The mesh and this phone's assistant

struct MeshCard: Identifiable, Hashable {
    enum Kind: String { case mine, incoming, offer, meetup, info }
    let id: String
    var kind: Kind
    var title: String
    var detail: String
    var status: String = ""
    var msg: MeshMsg? = nil
    var answered = false
    var at = Date()
}

@MainActor
@Observable
final class Mesh {
    static let shared = Mesh()
    static let offerChoices = ["inhaler", "first aid kit", "drinking water", "food", "phone charger", "generator", "boat", "4x4 vehicle", "a dry room", "a ride"]

    var on: Bool = UserDefaults.standard.bool(forKey: "mesh.on") { didSet { UserDefaults.standard.set(on, forKey: "mesh.on"); on ? start() : stop() } }
    var offers: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "mesh.offers") ?? []) { didSet { UserDefaults.standard.set(Array(offers), forKey: "mesh.offers") } }
    private(set) var peers: [String] = []
    private(set) var cards: [MeshCard] = []
    /// Neighborhood chat, newest first, and who is around (approximate areas only).
    private(set) var posts: [MeshPost] = []
    private(set) var neighbors: [String: MeshNeighbor] = [:]
    /// The agreed meeting point, drawn on the neighborhood map.
    private(set) var meet: MeshMeet? = nil
    /// What the phone's own AI makes of the neighborhood feed, for its owner.
    private(set) var brief: AreaBrief?
    private(set) var briefSource = ""
    private(set) var briefAt: Date?
    /// What the privacy guard took out of the last outgoing message (shown under the composer).
    private(set) var lastScrub: String?
    @ObservationIgnored private var briefTask: Task<Void, Never>?

    /// The feed as plain lines, newest first (also what the Ask tab's `neighborhood` tool returns).
    var feedText: String {
        var lines = posts.prefix(20).map { p in "[\(p.tag)] \(p.mine ? "me" : p.from): \(p.text)" }
        lines += cards.filter { $0.kind == .incoming && !$0.answered }.prefix(5).map { "[need] a neighbor needs: \($0.title). \($0.detail)" }
        return lines.isEmpty ? "No neighbor has posted anything yet." : lines.joined(separator: "\n")
    }

    /// Local AI reads the feed for its owner: on device (works with no network); Gemini through Firebase AI Logic when online.
    func refreshBrief(store: Store) {
        guard on, !posts.isEmpty || cards.contains(where: { $0.kind == .incoming }) else { return }
        briefTask?.cancel()
        let feed = feedText, online = Cloud.enabled && store.online
        briefTask = Task {
            try? await Task.sleep(for: .seconds(2))      // let a burst of posts settle
            guard !Task.isCancelled else { return }
            let t0 = Date()
            let instructions = "You brief one person on what their neighbors are reporting during a flood. Use only the posts given. No advice beyond them, no invented streets or numbers."
            let prompt = "Neighbors' posts, newest first:\n" + feed
            var got: AreaBrief?, src = ""
            // Neighbors' posts are read on the phone. Gemini is used only on a phone with no on-device model.
            if SystemLanguageModel.default.isAvailable, let b = try? await LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions).respond(to: prompt, generating: AreaBrief.self).content { got = b; src = "On device · Firebase AI Logic" }
            else if online, let b = try? await Assistant.withTimeout(8, { try await LanguageModelSession(model: Cloud.gemini, instructions: instructions).respond(to: prompt, generating: AreaBrief.self).content }) { got = b; src = "Gemini · Firebase AI Logic" }
            guard !Task.isCancelled, let got else { return }
            brief = got; briefSource = src; briefAt = Date()
            flog.notice("[Flood] mesh brief source=\(src, privacy: .public) points=\(got.points.count) posts=\(self.posts.count) ms=\(When.ms(since: t0))")
        }
    }
    private(set) var busy = false
    /// Demo: answer "Can help" and accept the first offer without a tap (only with FLOOD_DEMO_MESH_AUTO=1).
    var auto = false

    let myId: String = {
        if let s = UserDefaults.standard.string(forKey: "mesh.id") { return s }
        let a = Array("23456789ABCDEFGHJKMNPQRSTVWXYZ")
        let s = "N-" + String((0..<4).map { _ in a[Int.random(in: 0..<a.count)] })
        UserDefaults.standard.set(s, forKey: "mesh.id"); return s
    }()
    @ObservationIgnored private var link: MeshLink?
    @ObservationIgnored private var seen: Set<String> = []
    @ObservationIgnored private var lastAsk = Date.distantPast
    @ObservationIgnored private var uplinked: Set<String> = []

    func start() {
        guard link == nil else { return }
        let l = MeshLink(name: myId)
        l.onPeers = { names in Task { @MainActor in Mesh.shared.peersChanged(names) } }
        l.onData = { data, from in Task { @MainActor in await Mesh.shared.received(data, from: from) } }
        l.start(); link = l
        flog.notice("[Flood] mesh started id=\(self.myId, privacy: .public)")
    }
    func stop() { link?.stop(); link = nil; peers = []; flog.notice("[Flood] mesh stopped") }

    /// Area only: rounded to 0.01 degree, about half a mile.
    static func coarse(_ v: Double) -> Double { (v * 100).rounded() / 100 }

    /// Tell phones in reach that this phone is here, with its area only (sent when a phone connects).
    func hello(store: Store) {
        guard on, let p = store.point else { return }
        var m = MeshMsg(id: UUID().uuidString, kind: "hello", from: myId, ttl: 3, hops: 0, at: Date().timeIntervalSince1970)
        m.lat = Self.coarse(p.y); m.lon = Self.coarse(p.x)
        seen.insert(m.id); send(m)
    }

    /// Neighborhood chat: a post every phone in reach sees and relays, with the sender's area. The on-device model tags it.
    func post(_ text: String, store: Store) async {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard on, !raw.isEmpty else { return }
        let clean = await PrivacyGuard.scrub(raw)
        let t = clean.text
        if !clean.removed.isEmpty { lastScrub = "Your phone removed \(clean.removed.joined(separator: ", ")) before sending." } else { lastScrub = nil }
        flog.notice("[Flood] mesh privacy by=\(clean.by, privacy: .public) removed=\(clean.removed.joined(separator: ","), privacy: .public)")
        var tag = "info"
        if SystemLanguageModel.default.isAvailable,
           let d = try? await LanguageModelSession(model: SystemLanguageModel.default, instructions: "You label short neighborhood messages sent during a flood.")
            .respond(to: "Message: \"\(t)\"", generating: PostTag.self).content { tag = d.tag }
        var m = MeshMsg(id: UUID().uuidString, kind: "post", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970, text: String(t.prefix(280)))
        m.tag = tag
        if let p = store.point { m.lat = Self.coarse(p.y); m.lon = Self.coarse(p.x) }
        seen.insert(m.id); send(m)
        posts.insert(MeshPost(id: m.id, from: myId, text: m.text ?? t, tag: tag, at: Date(), lat: m.lat, lon: m.lon, hops: 0, mine: true), at: 0)
        flog.notice("[Flood] mesh post id=\(m.id.prefix(8), privacy: .public) tag=\(tag, privacy: .public) chars=\(t.count) peers=\(self.peers.count)")
        refreshBrief(store: store)
    }

    private func peersChanged(_ names: [String]) {
        if names.count > peers.count { hello(store: Store.shared) }
        peers = names.sorted()
        flog.notice("[Flood] mesh peers=\(names.count) \(names.sorted().joined(separator: ","), privacy: .public)")
    }

    private func put(_ c: MeshCard) { if let i = cards.firstIndex(where: { $0.id == c.id }) { cards[i] = c } else { cards.insert(c, at: 0) } }
    private func send(_ m: MeshMsg, except: String? = nil) {
        guard let d = try? JSONEncoder().encode(m) else { return }
        link?.send(d, except: except)
    }

    // MARK: Requester

    /// "My son needs an asthma inhaler" -> a typed need, sent to every phone in reach. `sos`: rescue, with the exact spot.
    func ask(_ text: String, sos: Bool = false, store: Store) async {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard on, !raw.isEmpty, !busy else { return }
        // Privacy first: personal details come out on the phone, before the request is parsed, sent or saved anywhere.
        let clean = await PrivacyGuard.scrub(raw)
        let t = clean.text
        if !clean.removed.isEmpty { lastScrub = "Your phone removed \(clean.removed.joined(separator: ", ")) before sending." } else { lastScrub = nil }
        flog.notice("[Flood] mesh privacy by=\(clean.by, privacy: .public) removed=\(clean.removed.joined(separator: ","), privacy: .public)")
        guard Date().timeIntervalSince(lastAsk) > 15 else { put(MeshCard(id: "rate", kind: .info, title: "One request at a time", detail: "Wait a few seconds before sending another.")); return }
        lastAsk = Date(); busy = true
        defer { busy = false }
        let t0 = Date()
        var need = MeshNeed(category: sos ? "rescue" : "other", item: String(t.prefix(40)), urgency: sos ? "now" : "today", summary: t)
        var by = "rules"
        let prompt = "Someone in a flood wrote this to their neighbors: \"\(t)\". Turn it into a need a stranger can act on."
        let instructions = "You turn a person's message into a short, typed request for help between neighbors in a flood. Keep their meaning. No names, no medical advice, no invented details."
        // The phone's own model first (the words never leave the phone); Gemini only if this phone has no model, and then
        // only the text the privacy guard already cleaned.
        if SystemLanguageModel.default.isAvailable, let d = try? await LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions).respond(to: prompt, generating: NeedDraft.self).content {
            need = MeshNeed(category: sos ? "rescue" : d.category, item: d.item, urgency: sos ? "now" : d.urgency, summary: d.summary); by = "on-device"
        } else if Cloud.enabled, store.online, let d = try? await Assistant.withTimeout(8, { try await LanguageModelSession(model: Cloud.gemini, instructions: instructions).respond(to: prompt, generating: NeedDraft.self).content }) {
            need = MeshNeed(category: sos ? "rescue" : d.category, item: d.item, urgency: sos ? "now" : d.urgency, summary: d.summary); by = "cloud"
        }
        var m = MeshMsg(id: UUID().uuidString, kind: "need", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970, need: need)
        if let p = store.point {
            // Area only (about half a mile) until a helper is confirmed; a rescue call carries the exact spot.
            m.lat = sos ? p.y : (p.y * 100).rounded() / 100
            m.lon = sos ? p.x : (p.x * 100).rounded() / 100
        }
        if sos, let d = store.report?.scenario(.now)?.depthFt ?? store.report?.scenario(.forecast)?.depthFt { m.text = String(format: "water at the spot: %.1f ft", max(0, d)) }
        seen.insert(m.id)
        send(m)
        put(MeshCard(id: m.id, kind: .mine, title: (sos ? "SOS · " : "") + need.item, detail: need.summary,
                     status: peers.isEmpty ? "No phone in reach yet · it goes out when one connects" : "Sent to \(peers.count) phone\(peers.count == 1 ? "" : "s") in reach", msg: m))
        flog.notice("[Flood] mesh need id=\(m.id.prefix(8), privacy: .public) cat=\(need.category, privacy: .public) item=\(need.item, privacy: .public) urgency=\(need.urgency, privacy: .public) parsed_by=\(by, privacy: .public) peers=\(self.peers.count) ms=\(When.ms(since: t0))")
        uplink(m, store: store)
    }

    // MARK: Every phone: relay, match, answer

    private func received(_ data: Data, from peer: String) async {
        guard on, let m = try? JSONDecoder().decode(MeshMsg.self, from: data), !seen.contains(m.id) else { return }
        seen.insert(m.id)
        let store = Store.shared
        // Relay onward, one hop further, to everyone except where it came from.
        if m.ttl > 0, m.from != myId {
            var r = m; r.ttl -= 1; r.hops += 1
            send(r, except: peer)
        }
        if m.from != myId, let la = m.lat, let lo = m.lon, m.kind != "meetup" {
            // remember roughly where this neighbor is (area only; an offer or an SOS carries more, by the sender's choice)
            neighbors[m.from] = MeshNeighbor(id: m.from, lat: Self.coarse(la), lon: Self.coarse(lo), hops: m.hops)
        }
        switch m.kind {
        case "hello":
            if m.from != myId { flog.notice("[Flood] mesh hello from=\(m.from, privacy: .public) hops=\(m.hops)") }
        case "post":
            guard m.from != myId, let t = m.text else { return }
            posts.insert(MeshPost(id: m.id, from: m.from, text: t, tag: m.tag ?? "info", at: Date(timeIntervalSince1970: m.at), lat: m.lat, lon: m.lon, hops: m.hops), at: 0)
            if posts.count > 200 { posts.removeLast(posts.count - 200) }
            flog.notice("[Flood] mesh post received from=\(m.from, privacy: .public) tag=\(m.tag ?? "info", privacy: .public) hops=\(m.hops)")
            refreshBrief(store: store)
        case "need":
            guard m.from != myId, let need = m.need else { return }
            flog.notice("[Flood] mesh need received id=\(m.id.prefix(8), privacy: .public) cat=\(need.category, privacy: .public) hops=\(m.hops) from=\(m.from, privacy: .public)")
            uplink(m, store: store)
            let match = await matches(need)
            var c = MeshCard(id: m.id, kind: .incoming, title: need.item, detail: need.summary + (m.text.map { " · " + $0 } ?? ""), msg: m)
            c.status = match.isEmpty ? "Nothing on your list fits. You can still answer." : "You said you can help with: \(match)"
            if need.urgency == "now" { c.status += " · If anyone is in danger, call 911 if you can." }
            put(c)
            if auto, !match.isEmpty { await canHelp(c, with: match, store: store) }
        case "offer":
            guard m.to == myId, let nid = m.replyTo, let mine = cards.first(where: { $0.id == nid }) else { return }
            var c = MeshCard(id: m.id, kind: .offer, title: "\(m.from) can help", detail: (m.text ?? "can help") + " · for: " + mine.title, msg: m)
            if let p = store.point, let la = m.lat, let lo = m.lon { c.status = "about " + Say.mi(Geo.dist(p, Pt(x: lo, y: la))) + " away" }
            put(c)
            if var mineC = cards.first(where: { $0.id == nid }) { mineC.status = "1 neighbor can help"; put(mineC) }
            flog.notice("[Flood] mesh offer from=\(m.from, privacy: .public) for=\(nid.prefix(8), privacy: .public) hops=\(m.hops)")
            if auto { await accept(c, store: store) }
        case "meetup":
            guard m.to == myId, let la = m.lat, let lo = m.lon else { return }
            await showMeetup(id: m.id, name: m.place ?? "Meeting point", at: Pt(x: lo, y: la), with: m.from, store: store)
        default: break
        }
    }

    /// Does anything on the owner's "I can help with" list meet this need? The assistant decides; the owner still confirms.
    private func matches(_ need: MeshNeed) async -> String {
        guard !offers.isEmpty else { return "" }
        let list = offers.sorted().joined(separator: ", ")
        if SystemLanguageModel.default.isAvailable,
           let d = try? await LanguageModelSession(model: SystemLanguageModel.default, instructions: "You check whether a neighbor's need can be met by something on your owner's list. Be strict: answer true only for a real fit.")
            .respond(to: "Need: \(need.item). \(need.summary)\nMy owner can help with: \(list)", generating: MatchDraft.self).content {
            return d.canHelp && offers.contains(d.with) ? d.with : (d.canHelp ? (offers.first { need.item.localizedCaseInsensitiveContains($0) || $0.localizedCaseInsensitiveContains(need.item) } ?? "") : "")
        }
        return offers.first { need.item.localizedCaseInsensitiveContains($0) || need.summary.localizedCaseInsensitiveContains($0) } ?? ""
    }

    /// The owner tapped "I can help": the answer goes back with this phone's location, so a meeting point can be found.
    func canHelp(_ card: MeshCard, with what: String, store: Store) async {
        guard let need = card.msg, !card.answered else { return }
        var o = MeshMsg(id: UUID().uuidString, kind: "offer", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970,
                        replyTo: need.id, to: need.from, text: what.isEmpty ? "can help" : "has: \(what)")
        if let p = store.point { o.lat = p.y; o.lon = p.x }
        seen.insert(o.id); send(o)
        var c = card; c.answered = true; c.status = "You offered to help. Waiting for them to accept."; put(c)
        flog.notice("[Flood] mesh offer sent for=\(need.id.prefix(8), privacy: .public) with=\(what, privacy: .public) accepted_by_owner=true")
    }
    func decline(_ card: MeshCard) { var c = card; c.answered = true; c.status = "You passed on this one."; put(c) }

    /// The requester accepts an offer: pick a meeting point outside the flood zone between the two, tell the helper, route both.
    func accept(_ card: MeshCard, store: Store) async {
        guard let o = card.msg, !card.answered, let me = store.point, let la = o.lat, let lo = o.lon else { return }
        var c = card; c.answered = true; c.status = "Accepted"; put(c)
        let mid = Pt(x: (me.x + lo) / 2, y: (me.y + la) / 2)
        let dry = (store.shelters?.value.shelters ?? []).filter { !$0.inFloodZone }
        let pick = dry.min { Geo.dist(mid, Pt(x: $0.lon, y: $0.lat)) < Geo.dist(mid, Pt(x: $1.lon, y: $1.lat)) }
        // A known dry public building if one is within a mile of the midpoint, else the midpoint itself.
        let near = pick.flatMap { Geo.dist(mid, Pt(x: $0.lon, y: $0.lat)) < 1600 ? $0 : nil }
        let spot = near.map { Pt(x: $0.lon, y: $0.lat) } ?? mid
        let name = near?.title ?? "Halfway point"
        var m = MeshMsg(id: UUID().uuidString, kind: "meetup", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970, replyTo: o.replyTo, to: o.from)
        m.lat = spot.y; m.lon = spot.x; m.place = name
        seen.insert(m.id); send(m)
        await showMeetup(id: m.id, name: name, at: spot, with: o.from, store: store)
    }

    private func showMeetup(id: String, name: String, at spot: Pt, with other: String, store: Store) async {
        meet = MeshMeet(name: name, lat: spot.y, lon: spot.x)
        var detail = "with \(other)"
        var mi = -1.0
        if let me = store.point, let r = await Router.shared.route(from: me, fromName: store.spotLabel, to: spot, toName: name, mode: .walk) {
            mi = r.meters / 1609.344
            detail += " · " + Say.mi(r.meters) + " on foot, by the flood-avoiding route"
        }
        put(MeshCard(id: id, kind: .meetup, title: "Meet at \(name)", detail: detail, status: "Outside the FEMA flood zone when a dry public building is close; route drawn on the Map"))
        flog.notice("[Flood] mesh meetup at=\(name, privacy: .public) with=\(other, privacy: .public) route_mi=\(mi, format: .fixed(precision: 2))")
    }

    /// Any phone that is online saves the need to Firestore, so it leaves the dead zone (private to this user's account).
    private func uplink(_ m: MeshMsg, store: Store) {
        guard store.online, !uplinked.contains(m.id), let uid = CloudStore.shared.uid, let need = m.need else { return }
        uplinked.insert(m.id)
        var doc: [String: Any] = ["kind": m.kind, "from": m.from, "hops": m.hops, "at": m.at, "category": need.category, "item": need.item,
                                  "urgency": need.urgency, "summary": need.summary, "relayed_by": myId, "saved": FieldValue.serverTimestamp()]
        if let la = m.lat, let lo = m.lon { doc["lat"] = la; doc["lon"] = lo }
        Firestore.firestore().document("users/\(uid)/mesh/\(m.id)").setData(doc) { err in
            if let err { flog.error("[Flood] mesh uplink failed: \((err as NSError).localizedDescription, privacy: .public)") }
            else { flog.notice("[Flood] mesh uplink firestore ok id=\(m.id.prefix(8), privacy: .public) hops=\(m.hops)") }
        }
    }
}

// MARK: - Neighbors tab

struct NeighborsView: View {
    let store: Store
    @State private var mesh = Mesh.shared
    @State private var text = ""
    @State private var chat = ""

    func where_(_ lat: Double?, _ lon: Double?) -> String {
        guard let me = store.point, let la = lat, let lo = lon else { return "" }
        let d = Geo.dist(me, Pt(x: lo, y: la))
        return d < 400 ? "nearby" : "≈ " + Say.mi(d) + " " + Geo.bearing(from: me, to: Pt(x: lo, y: la))
    }

    func postRow(_ p: MeshPost) -> some View {
        let color: Color = p.tag == "danger" ? .red : p.tag == "road" ? .orange : p.tag == "need" ? .yellow : p.tag == "offer" ? .green : .gray
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(p.mine ? "You" : p.from).font(.caption.weight(.bold))
                Text(p.tag.uppercased()).font(.caption2.weight(.bold)).padding(.horizontal, 6).padding(.vertical, 2).background(color.opacity(0.3), in: .capsule)
                Text([p.mine ? "" : where_(p.lat, p.lon), When.age(p.at), p.hops > 0 ? "\(p.hops) hop\(p.hops == 1 ? "" : "s")" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(p.text).font(.body).fixedSize(horizontal: false, vertical: true)
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(p.mine ? 0.10 : 0.05), in: .rect(cornerRadius: 12))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Toggle(isOn: Bindable(mesh).on) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Join the neighbor mesh").font(.headline)
                            Text("A local, AI-powered network: phone to phone over Bluetooth and Wi-Fi, no internet needed. You are \(mesh.myId), never your name.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(14).background(Color.card, in: .rect(cornerRadius: 16))

                    if mesh.on {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Private by design", systemImage: "lock.shield.fill").font(.subheadline.weight(.bold)).foregroundStyle(.green)
                            Text("Your phone's own AI handles it: it removes names, phone numbers and house numbers before anything is sent, shows others only your area (about half a mile), and asks you before it offers help or shares your spot. No account, no server in between.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(Color.green.opacity(0.10), in: .rect(cornerRadius: 14))
                        Label(mesh.peers.isEmpty ? "Looking for phones nearby…" : "\(mesh.peers.count) phone\(mesh.peers.count == 1 ? "" : "s") in reach: \(mesh.peers.joined(separator: ", "))",
                              systemImage: "point.3.connected.trianglepath.dotted").font(.subheadline.weight(.semibold)).foregroundStyle(mesh.peers.isEmpty ? Color.secondary : Color.green)

                        if let b = mesh.brief {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Image(systemName: "sparkles").font(.caption.weight(.bold))
                                    Text("AROUND YOU · " + mesh.briefSource.uppercased()).font(.caption.weight(.bold))
                                    if let t = mesh.briefAt { Text(When.age(t)).font(.caption).foregroundStyle(.secondary) }
                                }.foregroundStyle(.cyan)
                                Text(b.headline).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                                ForEach(Array(b.points.enumerated()), id: \.offset) { _, pt in
                                    Label(pt, systemImage: "circle.fill").labelStyle(.titleAndIcon).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                                }
                                Text(mesh.briefSource.hasPrefix("On device") ? "Your phone's own AI read your neighbors' posts for you. Nothing left the mesh." : "This phone has no on-device model, so Gemini read the posts.").font(.caption2).foregroundStyle(.secondary)
                            }
                            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.card, in: .rect(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.cyan.opacity(0.5), lineWidth: 1))
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Neighborhood map").font(.headline)
                            NeighborMap(me: store.point, neighbors: mesh.neighbors.values.sorted { $0.id < $1.id }, posts: Array(mesh.posts.prefix(8)), meet: mesh.meet)
                                .frame(height: 300).clipShape(.rect(cornerRadius: 12))
                            Text("Each neighbor is drawn as an area about half a mile wide, never an address. The map is saved on the phone and works with no connection.").font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(14).background(Color.card, in: .rect(cornerRadius: 16))

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Neighborhood chat").font(.headline)
                            HStack(spacing: 8) {
                                TextField("Tell your neighbors…", text: $chat, axis: .vertical).lineLimit(1...3)
                                    .padding(12).background(Color.black.opacity(0.3), in: .rect(cornerRadius: 12))
                                Button { let t = chat; chat = ""; Task { await mesh.post(t, store: store) } } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 36)) }
                                    .disabled(chat.trimmingCharacters(in: .whitespaces).isEmpty)
                            }
                            if let n = mesh.lastScrub { Label(n, systemImage: "lock.shield.fill").font(.caption.weight(.semibold)).foregroundStyle(.green) }
                            if mesh.posts.isEmpty { Text("Nothing posted yet. Posts reach every phone on the mesh and show your area, not your address.").font(.caption).foregroundStyle(.secondary) }
                            ForEach(mesh.posts.prefix(8)) { p in postRow(p) }
                        }
                        .padding(14).background(Color.card, in: .rect(cornerRadius: 16))

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Ask neighbors for help").font(.headline)
                            TextField("What do you need?", text: $text, axis: .vertical).lineLimit(1...3)
                                .padding(12).background(Color.black.opacity(0.3), in: .rect(cornerRadius: 12))
                            HStack(spacing: 10) {
                                Button { let t = text; text = ""; Task { await mesh.ask(t, store: store) } } label: {
                                    Label(mesh.busy ? "Sending…" : "Send to neighbors", systemImage: "paperplane.fill").font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                                }.buttonStyle(.borderedProminent).disabled(mesh.busy || text.trimmingCharacters(in: .whitespaces).isEmpty)
                                Button { Task { await mesh.ask(text.isEmpty ? "I am stuck and need help getting out." : text, sos: true, store: store); text = "" } } label: {
                                    Label("SOS", systemImage: "sos").font(.headline).frame(minWidth: 80, minHeight: 44)
                                }.buttonStyle(.borderedProminent).tint(.red).disabled(mesh.busy)
                            }
                            Text("SOS sends your exact spot to phones in reach. It does not replace 911: call if you can.").font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(14).background(Color.card, in: .rect(cornerRadius: 16))

                        VStack(alignment: .leading, spacing: 8) {
                            Text("I can help with").font(.headline)
                            Text("Your phone only tells you when a request fits. Nothing is offered until you tap.").font(.caption).foregroundStyle(.secondary)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)], alignment: .leading, spacing: 6) {
                                ForEach(Mesh.offerChoices, id: \.self) { o in
                                    let sel = mesh.offers.contains(o)
                                    Button { if sel { mesh.offers.remove(o) } else { mesh.offers.insert(o) } } label: {
                                        Text(o).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                                            .padding(.horizontal, 10).padding(.vertical, 7).frame(maxWidth: .infinity)
                                            .background(sel ? Color.cyan.opacity(0.35) : Color.white.opacity(0.08), in: .capsule)
                                    }.buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(14).background(Color.card, in: .rect(cornerRadius: 16))

                        ForEach(mesh.cards) { c in card(c) }
                    }
                }
                .padding(16)
            }
            .navigationTitle("Neighbors")
        }
    }

    @ViewBuilder func card(_ c: MeshCard) -> some View {
        let color: Color = c.kind == .meetup ? .green : c.kind == .incoming ? .orange : c.kind == .offer ? .cyan : .gray
        VStack(alignment: .leading, spacing: 8) {
            Text(c.kind == .mine ? "MY REQUEST" : c.kind == .incoming ? "A NEIGHBOR NEEDS" : c.kind == .offer ? "OFFER OF HELP" : c.kind == .meetup ? "MEETING POINT" : "NOTE")
                .font(.caption.weight(.bold)).foregroundStyle(color)
            Text(c.title).font(.title3.bold())
            Text(c.detail).font(.body).fixedSize(horizontal: false, vertical: true)
            if !c.status.isEmpty { Text(c.status).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if c.kind == .incoming, !c.answered {
                Text("Saying yes shares this phone's location with them, to find a meeting point.").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button("I can help") { Task { await mesh.canHelp(c, with: mesh.offers.first { c.status.contains($0) } ?? "", store: store) } }.buttonStyle(.borderedProminent)
                    Button("Not me") { mesh.decline(c) }.buttonStyle(.bordered)
                }
            }
            if c.kind == .offer, !c.answered {
                Button("Accept and pick a meeting point") { Task { await mesh.accept(c, store: store) } }.buttonStyle(.borderedProminent)
            }
            if c.kind == .meetup {
                Button { MapUI.shared.goTab = 0; MapUI.shared.refitRoute(seconds: 1.0) } label: { Label("Show the route on the map", systemImage: "map.fill") }.buttonStyle(.bordered)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.card, in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(color.opacity(0.5), lineWidth: 1))
    }
}


/// Who is around, drawn without map tiles so it works with no network: you in the middle, each neighbor as a soft
/// disc about half a mile wide in their direction. Areas, never exact spots.
/// The neighborhood on the real map (the offline OpenStreetMap basemap already on the phone): you, each neighbor as an
/// approximate area (never a point address), where posts came from, and the agreed meeting point.
struct NeighborMap: UIViewRepresentable {
    let me: Pt?
    let neighbors: [MeshNeighbor]
    let posts: [MeshPost]
    let meet: MeshMeet?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MLNMapView {
        let m = MLNMapView(frame: .zero, styleURL: Basemap.styleURL())
        m.delegate = context.coordinator
        m.logoView.isHidden = true; m.attributionButton.isHidden = true
        m.isRotateEnabled = false; m.isPitchEnabled = false
        let c = me.map { CLLocationCoordinate2D(latitude: $0.y, longitude: $0.x) } ?? CLLocationCoordinate2D(latitude: 39.0, longitude: -96.5)
        m.setCenter(c, zoomLevel: me == nil ? 3 : 13.5, animated: false)
        context.coordinator.want = self
        return m
    }

    func updateUIView(_ m: MLNMapView, context: Context) {
        context.coordinator.want = self
        context.coordinator.draw(m)
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency MLNMapViewDelegate {
        var want: NeighborMap?
        var drawn = ""
        var framed = ""

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) { drawn = ""; draw(mapView) }

        private func source(_ style: MLNStyle, _ id: String, _ shapes: [MLNPointFeature]) -> MLNShapeSource {
            let shape = MLNShapeCollectionFeature(shapes: shapes)
            if let s = style.source(withIdentifier: id) as? MLNShapeSource { s.shape = shape; return s }
            let s = MLNShapeSource(identifier: id, shape: shape, options: nil)
            style.addSource(s); return s
        }
        private func point(_ lat: Double, _ lon: Double, _ label: String) -> MLNPointFeature {
            let f = MLNPointFeature(); f.coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon); f.attributes = ["label": label]; return f
        }
        private func label(_ id: String, _ src: MLNShapeSource, _ color: UIColor, dy: Double) -> MLNSymbolStyleLayer {
            let l = MLNSymbolStyleLayer(identifier: id, source: src)
            l.text = NSExpression(forKeyPath: "label")
            l.textFontNames = NSExpression(forConstantValue: ["NotoSans-Medium"]); l.textFontSize = NSExpression(forConstantValue: 13)
            l.textColor = NSExpression(forConstantValue: color); l.textHaloColor = NSExpression(forConstantValue: UIColor.black); l.textHaloWidth = NSExpression(forConstantValue: 2)
            l.textOffset = NSExpression(forConstantValue: NSValue(cgVector: CGVector(dx: 0, dy: dy)))
            l.textAllowsOverlap = NSExpression(forConstantValue: true); l.textIgnoresPlacement = NSExpression(forConstantValue: true)
            return l
        }

        func draw(_ m: MLNMapView) {
            guard let p = want, let style = m.style else { return }
            let key = "\(p.me?.x ?? 0),\(p.me?.y ?? 0)|" + p.neighbors.map { "\($0.id)@\($0.lat),\($0.lon)" }.joined(separator: ";") + "|" + p.posts.map(\.id).joined(separator: ";") + "|\(p.meet?.name ?? "")"
            guard key != drawn else { return }
            drawn = key
            let cyan = UIColor(red: 0.2, green: 0.85, blue: 1, alpha: 1), amber = UIColor(red: 1, green: 0.75, blue: 0.2, alpha: 1), green = UIColor(red: 0.3, green: 0.95, blue: 0.5, alpha: 1)

            // neighbors: an area about 400 m in radius at every zoom (the position itself is already rounded to 0.01 degree)
            let ns = source(style, "nb-area", p.neighbors.map { point($0.lat, $0.lon, $0.hops > 0 ? "\($0.id) · \($0.hops + 1) hops" : $0.id) })
            if style.layer(withIdentifier: "nb-area") == nil {
                let lat = p.me?.y ?? 40
                var stops: [NSNumber: NSNumber] = [:]
                for z in [9, 11, 13, 15, 17] { stops[NSNumber(value: z)] = NSNumber(value: 400 / (78271.5 * cos(lat * .pi / 180) / pow(2, Double(z)))) }
                let a = MLNCircleStyleLayer(identifier: "nb-area", source: ns)
                a.circleRadius = NSExpression(format: "mgl_interpolate:withCurveType:parameters:stops:($zoomLevel, 'exponential', 2, %@)", stops)
                a.circleColor = NSExpression(forConstantValue: cyan); a.circleOpacity = NSExpression(forConstantValue: 0.22)
                a.circleStrokeColor = NSExpression(forConstantValue: cyan); a.circleStrokeWidth = NSExpression(forConstantValue: 2); a.circleStrokeOpacity = NSExpression(forConstantValue: 0.9)
                style.addLayer(a)
                style.addLayer(label("nb-label", ns, .white, dy: 0))
            }
            // where posts came from (area only), nudged so several posts from one neighbor do not sit on top of each other
            let ps = source(style, "nb-posts", p.posts.enumerated().compactMap { (i, q) -> MLNPointFeature? in
                guard let la = q.lat, let lo = q.lon, !q.mine else { return nil }
                let a = Double(i) * 1.3
                return point(la + 0.0018 * sin(a), lo + 0.0024 * cos(a), q.tag)
            })
            if style.layer(withIdentifier: "nb-posts") == nil {
                let c = MLNCircleStyleLayer(identifier: "nb-posts", source: ps)
                c.circleRadius = NSExpression(forConstantValue: 6); c.circleColor = NSExpression(forConstantValue: amber)
                c.circleStrokeColor = NSExpression(forConstantValue: UIColor.black); c.circleStrokeWidth = NSExpression(forConstantValue: 2)
                style.addLayer(c)
                style.addLayer(label("nb-posts-label", ps, amber, dy: 1.2))
            }
            let ms = source(style, "nb-meet", p.meet.map { [point($0.lat, $0.lon, "Meet: " + $0.name)] } ?? [])
            if style.layer(withIdentifier: "nb-meet") == nil {
                let c = MLNCircleStyleLayer(identifier: "nb-meet", source: ms)
                c.circleRadius = NSExpression(forConstantValue: 10); c.circleColor = NSExpression(forConstantValue: green)
                c.circleStrokeColor = NSExpression(forConstantValue: UIColor.black); c.circleStrokeWidth = NSExpression(forConstantValue: 3)
                style.addLayer(c)
                style.addLayer(label("nb-meet-label", ms, green, dy: 1.5))
            }
            let me = source(style, "nb-me", p.me.map { [point($0.y, $0.x, "You")] } ?? [])
            if style.layer(withIdentifier: "nb-me") == nil {
                let c = MLNCircleStyleLayer(identifier: "nb-me", source: me)
                c.circleRadius = NSExpression(forConstantValue: 8); c.circleColor = NSExpression(forConstantValue: UIColor.white)
                c.circleStrokeColor = NSExpression(forConstantValue: UIColor.black); c.circleStrokeWidth = NSExpression(forConstantValue: 3)
                style.addLayer(c)
                style.addLayer(label("nb-me-label", me, .white, dy: 1.4))
            }

            // frame everyone: you, the neighbors and the meeting point
            var pts = p.neighbors.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
            if let q = p.meet { pts.append(CLLocationCoordinate2D(latitude: q.lat, longitude: q.lon)) }
            guard let s = p.me else { return }
            let fkey = "\(pts.count)|\(p.meet?.name ?? "")|\(s.x),\(s.y)"
            guard fkey != framed, m.bounds.width > 0 else { return }
            framed = fkey
            let here = CLLocationCoordinate2D(latitude: s.y, longitude: s.x)
            if pts.isEmpty { m.setCenter(here, zoomLevel: 13.5, animated: false); return }
            pts.append(here)
            let la = pts.map(\.latitude), lo = pts.map(\.longitude)
            let pad = 0.006   // room for the neighbor's area circle
            let b = MLNCoordinateBounds(sw: CLLocationCoordinate2D(latitude: la.min()! - pad, longitude: lo.min()! - pad), ne: CLLocationCoordinate2D(latitude: la.max()! + pad, longitude: lo.max()! + pad))
            m.setVisibleCoordinateBounds(b, edgePadding: UIEdgeInsets(top: 24, left: 24, bottom: 24, right: 24), animated: true, completionHandler: nil)
            flog.notice("[Flood] mesh map neighbors=\(p.neighbors.count) posts=\(p.posts.count) meet=\(p.meet?.name ?? "none", privacy: .public)")
        }
    }
}
