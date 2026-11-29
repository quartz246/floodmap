import Foundation
import SwiftUI
import CoreLocation
import MultipeerConnectivity
import Network
import CoreBluetooth
import MapLibre
import FoundationModels
import FirebaseAILogic
import FirebaseFirestore

// Agent mesh: phones running Flood Map find each other over Bluetooth and peer-to-peer Wi-Fi (MultipeerConnectivity),
// with no internet and no cell signal. On every phone runs an agent that works for its owner, and the agents talk to
// each other. Each agent step is one typed call through Firebase AI Logic's session API: Gemini when the phone has a
// connection, the on-device model when it has none.
//  - the owner tells their agent what is going on, once ("my son needs his asthma inhaler");
//  - the agent turns that into a typed need and sends it to the agents in reach; every phone relays it (hops, de-duplicated);
//  - the other agents answer with what THEIR owners know and reported (a shelter with a medic station, a closed
//    pharmacy, a flooded street), and may ask a question back first;
//  - the asking agent puts the answers together for its owner: where to go (a public place, with a route around the
//    water) and what to avoid;
//  - agents also pass along what their owners see, and each one tells its own owner what matters nearby;
//  - any phone in the chain with a connection saves the request to Firestore.
// Rules built in: opt-in only; personal details are removed on the phone before anything is sent; agents exchange
// knowledge, never a person's location: nobody is sent to meet another person; no medical advice; this never replaces 911.

struct MeshNeed: Codable, Hashable, Sendable {
    var category: String      // medical, water, food, power, transport, shelter, rescue, other
    var item: String
    var urgency: String       // now, today, later
    var summary: String
}

struct MeshMsg: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var kind: String          // need | agent (one agent talking to another) | post (a report) | hello (presence, area only)
    var tag: String? = nil    // post: danger | road | need | offer | info · agent: ask | answer | know | ack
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
    @Guide(description: "need: the person asks for a thing or for help. report: the person tells neighbors what they see or know.", .anyOf(["need", "report"]))
    var kind: String
    @Guide(description: "Kind of help", .anyOf(["medical", "water", "food", "power", "transport", "shelter", "rescue", "other"]))
    var category: String
    @Guide(description: "The thing or help needed, 1 to 4 words, like 'asthma inhaler'")
    var item: String
    @Guide(description: "How soon", .anyOf(["now", "today", "later"]))
    var urgency: String
    @Guide(description: "One short sentence another agent can act on. No names, no medical advice.")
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

/// A neighbor's agent asks the requesting agent one thing before it bothers its owner.
@Generable
struct AgentQuestion {
    @Guide(description: "One short question to the other agent about the person in need or the exact item (who it is for, their age, which kind, how urgent). Not about travel or location. Under 15 words. No medical advice.")
    var question: String
}

/// The requesting agent answers from what its owner said, and nothing else.
@Generable
struct AgentAnswer {
    @Guide(description: "One sentence with the facts your owner gave you about who needs it and why (for example age and condition). Only what your owner said. No names, no addresses.")
    var facts: String
    @Guide(description: "True only if those facts answer the other agent's question")
    var answersQuestion: Bool
}

/// Does anything this phone's owner reported help with another agent's need?
@Generable
struct KnowReply {
    @Guide(description: "True only if one of your owner's notes helps with this need (where to get it, what is open, what to avoid on the way)")
    var helps: Bool
    @Guide(description: "What your owner knows that helps, one short sentence built only from the notes. Empty if nothing helps. No names, no home addresses.")
    var answer: String
}

/// What the asking agent tells its owner after hearing the other agents.
@Generable
struct SwarmPlan {
    @Guide(description: "One or two short sentences for your owner: what the other agents reported that answers the need. Only from their replies.")
    var summary: String
    @Guide(description: "The public place an agent named where the need can be met, copied exactly as the agent wrote it. Empty if none was named.")
    var place: String
    @Guide(description: "A street or area the agents said to avoid, copied as written. Empty if none.")
    var avoid: String
}

/// One line of the agents' conversation, as the owner sees it.
struct AgentLine: Identifiable, Hashable {
    enum Who: Hashable { case owner, mine, other(String), tool }
    let id = UUID()
    let who: Who
    let text: String
    var engine = ""      // "Gemini" | "On device" | "" (no model in this step)
    var ms = 0
    let at = Date()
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
        me = Self.peerID(name)
        session = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
        advertiser = MCNearbyServiceAdvertiser(peer: me, discoveryInfo: nil, serviceType: Self.service)
        browser = MCNearbyServiceBrowser(peer: me, serviceType: Self.service)
        super.init()
        session.delegate = self; advertiser.delegate = self; browser.delegate = self
    }

    /// The same MCPeerID across launches: a new id under an old name leaves stale entries on the other phones and
    /// makes discovery slower every launch (measured: 0.7 s, 17 s, 33 s, 66 s).
    static func peerID(_ name: String) -> MCPeerID {
        if let d = UserDefaults.standard.data(forKey: "mesh.peer"),
           let p = try? NSKeyedUnarchiver.unarchivedObject(ofClass: MCPeerID.self, from: d), p.displayName == name { return p }
        let p = MCPeerID(displayName: name)
        if let d = try? NSKeyedArchiver.archivedData(withRootObject: p, requiringSecureCoding: true) { UserDefaults.standard.set(d, forKey: "mesh.peer") }
        return p
    }
    // Link state, touched only on `q`. A handshake over Bluetooth can take longer than a few seconds: discovery is
    // never torn down while a peer has been found or a session is connecting (measured: restarting every 8 s gave
    // 0 connections in 8 offline launches).
    private let q = DispatchQueue(label: "mesh.link")
    private var found: [String: (peer: MCPeerID, at: Date, invited: Date?)] = [:]
    private var connecting: Date?
    private var lastActivity = Date()
    private var watchdog: DispatchSourceTimer?
    private var t0 = Date()
    private func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }

    func start() {
        t0 = Date()
        advertiser.startAdvertisingPeer(); browser.startBrowsingForPeers()
        flog.notice("[Flood] mesh link advertising + browsing as \(self.me.displayName, privacy: .public)")
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume(); watchdog = t
    }
    func stop() { watchdog?.cancel(); watchdog = nil; advertiser.stopAdvertisingPeer(); browser.stopBrowsingForPeers(); session.disconnect() }

    private func invite(_ peer: MCPeerID, why: String) {
        found[peer.displayName]?.invited = Date()
        browser.invitePeer(peer, to: session, withContext: nil, timeout: 30)
        flog.notice("[Flood] mesh link invite sent to=\(peer.displayName, privacy: .public) why=\(why, privacy: .public) t=\(self.ms()) ms")
    }

    /// Every 2 s while alone: invite a found peer again, or, only if nothing at all was found for 20 s, restart discovery.
    private func tick() {
        guard session.connectedPeers.isEmpty else { return }
        let now = Date()
        if let c = connecting, now.timeIntervalSince(c) < 30 { return }      // a handshake is in flight: leave it alone
        connecting = nil
        if !found.isEmpty {
            for (_, f) in found {
                let mine = me.displayName < f.peer.displayName
                let sinceInvite = f.invited.map { now.timeIntervalSince($0) } ?? .infinity
                // the smaller name invites at once; the other side also invites if nothing came in 6 s; either retries every 10 s
                if sinceInvite > 10, mine || now.timeIntervalSince(f.at) > 6 { invite(f.peer, why: f.invited == nil ? (mine ? "found" : "no invitation in 6 s") : "retry") }
            }
            return
        }
        // No discovery restart here. Stopping and starting the same browser every 20 s crashed the app (SIGTRAP in
        // CFNetwork _BrowserCancel, measured Nov 29 next to an Android phone, which this link never finds, so the
        // restart fired forever). The browser and advertiser keep looking on their own.
    }

    /// Send to every connected phone except `except` (the one it came from).
    func send(_ data: Data, except: String? = nil) {
        let to = session.connectedPeers.filter { $0.displayName != except }
        guard !to.isEmpty else { return }
        try? session.send(data, toPeers: to, with: .reliable)
    }

    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        let name = state == .connected ? "connected" : state == .connecting ? "connecting" : "notConnected"
        flog.notice("[Flood] mesh link session \(name, privacy: .public) peer=\(peerID.displayName, privacy: .public) t=\(self.ms()) ms")
        q.async {
            self.lastActivity = Date()
            switch state {
            case .connecting: self.connecting = Date()
            case .connected: self.connecting = nil
            default:
                self.connecting = nil
                // a failed handshake: try this peer again in a moment instead of restarting discovery
                if self.found[peerID.displayName] != nil { self.found[peerID.displayName]?.invited = Date().addingTimeInterval(-8) }
            }
        }
        onPeers?(session.connectedPeers.map(\.displayName))
    }
    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) { onData?(data, peerID.displayName) }
    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?,
                    invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        flog.notice("[Flood] mesh link invitation received from=\(peerID.displayName, privacy: .public), accepted t=\(self.ms()) ms")
        q.async { self.connecting = Date(); self.lastActivity = Date() }
        invitationHandler(true, session)
    }
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        flog.error("[Flood] mesh advertise failed: \((error as NSError).localizedDescription, privacy: .public)")
    }
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        flog.notice("[Flood] mesh link found peer=\(peerID.displayName, privacy: .public) t=\(self.ms()) ms")
        q.async {
            self.lastActivity = Date()
            self.found[peerID.displayName] = (peerID, Date(), nil)
            // Both sides browse and advertise: the smaller name invites first, so two phones do not invite each other at once.
            if self.me.displayName < peerID.displayName, !self.session.connectedPeers.contains(peerID) { self.invite(peerID, why: "found") }
        }
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        flog.notice("[Flood] mesh link lost peer=\(peerID.displayName, privacy: .public) t=\(self.ms()) ms")
        q.async { self.found[peerID.displayName] = nil }
    }
    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        flog.error("[Flood] mesh browse failed: \((error as NSError).localizedDescription, privacy: .public)")
    }
}


// MARK: - Second radio link: Network.framework, Bonjour + TCP over peer-to-peer Wi-Fi (AWDL)
//
// Measured in Airplane Mode: MultipeerConnectivity finds the other device at once, but its session handshake sat in
// .connecting for 10 s and failed, 4 of 4 times from the phone. This link does the same job with plain parts: each
// device advertises `_hgmesh._tcp`, browses for it, and opens a TCP connection with peer-to-peer enabled. Wired and
// cellular interfaces are prohibited, so a link can only be a radio link between the two devices.
// Frames: 4-byte length + payload. The first frame on a connection is 0x01 + the sender's mesh id.
final class NetLink: @unchecked Sendable {
    static let type = "_hgmesh._tcp"
    let name: String
    var onPeers: (@Sendable ([String]) -> Void)?
    var onData: (@Sendable (Data, String) -> Void)?
    var log: @Sendable (String) -> Void = { _ in }
    private let q = DispatchQueue(label: "mesh.net")
    private var listener: NWListener?
    private var browser: NWBrowser?
    private final class Conn: @unchecked Sendable { let c: NWConnection; var name: String?; var ready = false; init(_ c: NWConnection) { self.c = c } }
    private var conns: [ObjectIdentifier: Conn] = [:]
    private var dialing: [String: Date] = [:]
    private var seenServices: [String: NWEndpoint] = [:]
    private var timer: DispatchSourceTimer?
    private let t0 = Date()
    private func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }

    init(name: String) { self.name = name }

    private var params: NWParameters {
        let p = NWParameters.tcp
        p.includePeerToPeer = true
        p.prohibitedInterfaceTypes = [.wiredEthernet, .cellular, .loopback]
        return p
    }

    func start() {
        q.async {
            do {
                let l = try NWListener(using: self.params)
                l.service = NWListener.Service(name: self.name, type: Self.type)
                l.stateUpdateHandler = { [weak self] s in self?.log("net listener \(s)") }
                l.newConnectionHandler = { [weak self] c in self?.adopt(c, name: nil) }
                l.start(queue: self.q); self.listener = l
            } catch { self.log("net listener FAILED: \(error.localizedDescription)") }
            let b = NWBrowser(for: .bonjour(type: Self.type, domain: nil), using: self.params)
            b.stateUpdateHandler = { [weak self] s in self?.log("net browser \(s)") }
            b.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self else { return }
                var now: [String: NWEndpoint] = [:]
                for r in results {
                    guard case let .service(n, t, d, _) = r.endpoint, n != self.name else { continue }
                    now[n] = .service(name: n, type: t, domain: d, interface: nil)
                    if self.seenServices[n] == nil { self.log("net found service=\(n) on=[\(r.interfaces.map { "\($0.name) \($0.type)" }.joined(separator: ", "))] t=\(self.ms()) ms") }
                }
                for n in self.seenServices.keys where now[n] == nil { self.log("net lost service=\(n) t=\(self.ms()) ms") }
                self.seenServices = now
                self.dialAll()
            }
            b.start(queue: self.q); self.browser = b
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now() + 1.5, repeating: 1.5)
            t.setEventHandler { [weak self] in self?.dialAll() }
            t.resume(); self.timer = t
            self.log("net link advertising + browsing \(Self.type) as \(self.name)")
        }
    }

    func stop() {
        q.async {
            self.timer?.cancel(); self.timer = nil
            self.listener?.cancel(); self.listener = nil; self.browser?.cancel(); self.browser = nil
            for k in self.conns.values { k.c.cancel() }
            self.conns = [:]; self.dialing = [:]; self.seenServices = [:]
        }
    }

    private var readyNames: [String] { Array(Set(conns.values.filter { $0.ready }.compactMap(\.name))).sorted() }

    /// Dial every advertised device we have no ready connection to. Both sides dial; a spare connection is harmless.
    private func dialAll() {
        let have = Set(readyNames), now = Date()
        for (n, ep) in seenServices where !have.contains(n) {
            if let d = dialing[n], now.timeIntervalSince(d) < 4 { continue }
            dialing[n] = now
            log("net dial to=\(n) t=\(ms()) ms")
            adopt(NWConnection(to: ep, using: params), name: n)
        }
    }

    private func adopt(_ c: NWConnection, name: String?) {
        let k = Conn(c); k.name = name
        let id = ObjectIdentifier(c)
        conns[id] = k
        if name == nil { log("net incoming connection t=\(ms()) ms") }
        c.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            switch s {
            case .ready:
                k.ready = true
                let via = c.currentPath?.availableInterfaces.first.map { "\($0.name) (\($0.type))" } ?? "?"
                self.log("net connection ready peer=\(k.name ?? "unnamed yet") via=\(via) t=\(self.ms()) ms")
                self.frame(c, Data([1]) + Data(self.name.utf8))
                if k.name != nil { self.onPeers?(self.readyNames) }
                self.receive(k)
            case .failed(let e): self.log("net connection failed peer=\(k.name ?? "?") \(e.localizedDescription) t=\(self.ms()) ms"); self.drop(k)
            case .cancelled: self.drop(k)
            case .waiting(let e): self.log("net connection waiting peer=\(k.name ?? "?") \(e.localizedDescription)")
            default: break
            }
        }
        c.start(queue: q)
        // a dial that is not ready in 6 s is abandoned; the 1.5 s timer dials again
        q.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, !k.ready, self.conns[id] != nil else { return }
            let path = c.currentPath
            self.log("net dial gave up peer=\(k.name ?? "?") state=\(c.state) path=\(path.map { "\($0.status)" } ?? "none") interfaces=[\(path?.availableInterfaces.map { "\($0.name) \($0.type)" }.joined(separator: ", ") ?? "")] t=\(self.ms()) ms")
            c.cancel()
        }
    }

    private func drop(_ k: Conn) {
        guard conns.removeValue(forKey: ObjectIdentifier(k.c)) != nil else { return }
        if k.ready { log("net connection closed peer=\(k.name ?? "?") t=\(ms()) ms"); onPeers?(readyNames) }
    }

    private func frame(_ c: NWConnection, _ payload: Data) {
        var n = UInt32(payload.count).bigEndian
        c.send(content: Data(bytes: &n, count: 4) + payload, completion: .contentProcessed { _ in })
    }

    private func receive(_ k: Conn) {
        k.c.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] head, _, _, err in
            guard let self, let head, head.count == 4, err == nil else { k.c.cancel(); return }
            let n = Int(head.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            guard n > 0, n < 1_000_000 else { k.c.cancel(); return }
            k.c.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] body, _, _, err in
                guard let self, let body, body.count == n, err == nil else { k.c.cancel(); return }
                if body.first == 1 {
                    k.name = String(decoding: body.dropFirst(), as: UTF8.self)
                    self.log("net peer named \(k.name ?? "?") t=\(self.ms()) ms")
                    self.onPeers?(self.readyNames)
                } else if let from = k.name { self.onData?(body, from) }
                self.receive(k)
            }
        }
    }

    /// Send to every connected device except `except` (one connection per device).
    func send(_ data: Data, except: String? = nil) {
        q.async {
            var done = Set<String>()
            for k in self.conns.values where k.ready {
                guard let n = k.name, n != except, !done.contains(n) else { continue }
                done.insert(n); self.frame(k.c, data)
            }
        }
    }
}


// MARK: - Third radio link: Bluetooth LE (CoreBluetooth), no Wi-Fi needed at all
//
// Measured in Airplane Mode: the two Wi-Fi based links found the other device but could not carry data. Bluetooth is
// the one radio that is on in every offline state, so the mesh messages (a few hundred bytes of JSON) also travel
// over a GATT service. Every device is both roles: it advertises the service and scans for it.
//   RX characteristic: a central writes frames to the peripheral.   TX characteristic: the peripheral notifies frames.
// Frames: 4-byte length + payload, cut into pieces that fit the link. The first frame is 0x01 + the sender's mesh id.
final class BLELink: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, CBPeripheralManagerDelegate, @unchecked Sendable {
    nonisolated(unsafe) static let service = CBUUID(string: "8C5D0001-6F2A-4B1E-9D3C-48474D455348")
    nonisolated(unsafe) static let rxID = CBUUID(string: "8C5D0002-6F2A-4B1E-9D3C-48474D455348")
    nonisolated(unsafe) static let txID = CBUUID(string: "8C5D0003-6F2A-4B1E-9D3C-48474D455348")
    let name: String
    var onPeers: (@Sendable ([String]) -> Void)?
    var onData: (@Sendable (Data, String) -> Void)?
    var log: @Sendable (String) -> Void = { _ in }
    private let q = DispatchQueue(label: "mesh.ble")
    private var central: CBCentralManager?
    private var periph: CBPeripheralManager?
    private var tx: CBMutableCharacteristic?
    /// A device we connected to (we are the central).
    private final class Out: @unchecked Sendable { let p: CBPeripheral; var rx: CBCharacteristic?; var name: String?; var inbuf = Data(); var queue: [Data] = []; var writing = false; init(_ p: CBPeripheral) { self.p = p } }
    /// A device that connected to us (we are the peripheral).
    private final class In: @unchecked Sendable { let c: CBCentral; var name: String?; var inbuf = Data(); init(_ c: CBCentral) { self.c = c } }
    private var outs: [UUID: Out] = [:]
    private var ins: [UUID: In] = [:]
    private var notifyQueue: [(Data, CBCentral)] = []
    private let t0 = Date()
    private func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }

    init(name: String) { self.name = name; super.init() }

    func start() {
        q.async {
            // no system alert when Bluetooth is switched off: the other links carry the mesh then
            self.central = CBCentralManager(delegate: self, queue: self.q, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            self.periph = CBPeripheralManager(delegate: self, queue: self.q, options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
            self.log("ble link starting as \(self.name)")
        }
    }
    func stop() {
        q.async {
            self.central?.stopScan(); for o in self.outs.values { self.central?.cancelPeripheralConnection(o.p) }
            self.periph?.stopAdvertising(); self.periph?.removeAllServices()
            self.outs = [:]; self.ins = [:]; self.notifyQueue = []; self.central = nil; self.periph = nil
        }
    }

    private var names: [String] { Array(Set(outs.values.filter { $0.rx != nil }.compactMap(\.name) + ins.values.compactMap(\.name))).sorted() }
    private static func framed(_ payload: Data) -> Data { var n = UInt32(payload.count).bigEndian; return Data(bytes: &n, count: 4) + payload }
    /// Whole frames out of a receive buffer.
    private static func frames(_ buf: inout Data) -> [Data] {
        var out: [Data] = []
        while buf.count >= 4 {
            let n = Int(buf.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            guard n > 0, n < 200_000 else { buf = Data(); break }
            guard buf.count >= 4 + n else { break }
            out.append(Data(buf.dropFirst(4).prefix(n)))
            buf = Data(buf.dropFirst(4 + n))
        }
        return out
    }
    /// One frame: a greeting returns the sender's id (the caller stores it); anything else is a mesh message.
    private func got(_ payload: Data, from name: String?, how: String) -> String? {
        if payload.first == 1 {
            let n = String(decoding: payload.dropFirst(), as: UTF8.self)
            log("ble peer named \(n) (\(how)) t=\(ms()) ms")
            return n
        }
        if let name { onData?(payload, name) }
        return nil
    }

    // ---- we are the central ----
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        log("ble central state=\(c.state.rawValue) (5 = on, 4 = off, 3 = not allowed)")
        if c.state == .poweredOn { c.scanForPeripherals(withServices: [Self.service], options: nil) }
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard outs[p.identifier] == nil else { return }
        log("ble found device name=\(advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? "?") rssi=\(rssi) t=\(ms()) ms")
        outs[p.identifier] = Out(p); p.delegate = self
        c.connect(p, options: nil)
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) { log("ble connected (as central) t=\(ms()) ms"); p.discoverServices([Self.service]) }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        log("ble connect failed: \(error?.localizedDescription ?? "?")"); c.connect(p, options: nil)
    }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        log("ble disconnected (as central) \(error?.localizedDescription ?? "") t=\(ms()) ms")
        if let o = outs[p.identifier] { o.rx = nil; o.name = nil; o.inbuf = Data(); o.queue = []; o.writing = false }
        onPeers?(names)
        c.connect(p, options: nil)      // waits until the device is back in reach
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] where s.uuid == Self.service { p.discoverCharacteristics([Self.rxID, Self.txID], for: s) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard let o = outs[p.identifier] else { return }
        for ch in s.characteristics ?? [] {
            if ch.uuid == Self.txID { p.setNotifyValue(true, for: ch) }
            if ch.uuid == Self.rxID { o.rx = ch }
        }
        guard o.rx != nil else { return }
        log("ble link ready (as central) write_max=\(p.maximumWriteValueLength(for: .withResponse)) t=\(ms()) ms")
        write(o, Data([1]) + Data(name.utf8))
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard ch.uuid == Self.txID, let o = outs[p.identifier], let v = ch.value else { return }
        o.inbuf.append(v)
        var buf = o.inbuf; let fs = Self.frames(&buf); o.inbuf = buf
        for f in fs { if let n = got(f, from: o.name, how: "we are central") { o.name = n; onPeers?(names) } }
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        guard let o = outs[p.identifier] else { return }
        if let error { log("ble write failed: \(error.localizedDescription)") }
        o.writing = false; pump(o)
    }
    private func write(_ o: Out, _ payload: Data) {
        let all = Self.framed(payload), step = max(20, o.p.maximumWriteValueLength(for: .withResponse))
        var i = 0
        while i < all.count { o.queue.append(all.subdata(in: i ..< min(all.count, i + step))); i += step }
        pump(o)
    }
    private func pump(_ o: Out) {
        guard !o.writing, let rx = o.rx, !o.queue.isEmpty else { return }
        o.writing = true
        o.p.writeValue(o.queue.removeFirst(), for: rx, type: .withResponse)
    }

    // ---- we are the peripheral ----
    func peripheralManagerDidUpdateState(_ m: CBPeripheralManager) {
        log("ble peripheral state=\(m.state.rawValue)")
        guard m.state == .poweredOn else { return }
        let t = CBMutableCharacteristic(type: Self.txID, properties: [.notify], value: nil, permissions: [.readable])
        let r = CBMutableCharacteristic(type: Self.rxID, properties: [.write], value: nil, permissions: [.writeable])
        let s = CBMutableService(type: Self.service, primary: true)
        s.characteristics = [t, r]; tx = t
        m.removeAllServices(); m.add(s)
        m.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.service], CBAdvertisementDataLocalNameKey: name])
    }
    func peripheralManagerDidStartAdvertising(_ m: CBPeripheralManager, error: Error?) { log("ble advertising \(error.map { "FAILED: " + $0.localizedDescription } ?? "on")") }
    func peripheralManager(_ m: CBPeripheralManager, central c: CBCentral, didSubscribeTo ch: CBCharacteristic) {
        log("ble device subscribed (we are peripheral) notify_max=\(c.maximumUpdateValueLength) t=\(ms()) ms")
        if ins[c.identifier] == nil { ins[c.identifier] = In(c) }
        notify(c, Data([1]) + Data(name.utf8))
    }
    func peripheralManager(_ m: CBPeripheralManager, central c: CBCentral, didUnsubscribeFrom ch: CBCharacteristic) {
        log("ble device unsubscribed t=\(ms()) ms"); ins[c.identifier] = nil; onPeers?(names)
    }
    func peripheralManager(_ m: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for r in requests where r.characteristic.uuid == Self.rxID {
            let i = ins[r.central.identifier] ?? In(r.central); ins[r.central.identifier] = i
            if let v = r.value { i.inbuf.append(v) }
            var buf = i.inbuf; let fs = Self.frames(&buf); i.inbuf = buf
            for f in fs { if let n = got(f, from: i.name, how: "we are peripheral") { i.name = n; onPeers?(names) } }
        }
        if let first = requests.first { m.respond(to: first, withResult: .success) }
    }
    private func notify(_ c: CBCentral, _ payload: Data) {
        let all = Self.framed(payload), step = max(20, c.maximumUpdateValueLength)
        var i = 0
        while i < all.count { notifyQueue.append((all.subdata(in: i ..< min(all.count, i + step)), c)); i += step }
        drain()
    }
    private func drain() {
        guard let m = periph, let tx else { return }
        while let (d, c) = notifyQueue.first {
            guard m.updateValue(d, for: tx, onSubscribedCentrals: [c]) else { return }     // full: continues in isReady
            notifyQueue.removeFirst()
        }
    }
    func peripheralManagerIsReady(toUpdateSubscribers m: CBPeripheralManager) { drain() }

    /// Send to every connected device except `except`, once per device (our own connection to it first).
    func send(_ data: Data, except: String? = nil) {
        q.async {
            var done = Set<String>()
            for o in self.outs.values where o.rx != nil {
                guard let n = o.name, n != except, !done.contains(n) else { continue }
                done.insert(n); self.write(o, data)
            }
            for i in self.ins.values {
                guard let n = i.name, n != except, !done.contains(n) else { continue }
                done.insert(n); self.notify(i.c, data)
            }
        }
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
    /// True when every agent in reach is reached over Bluetooth only (no Wi-Fi link to any of them).
    private(set) var viaBluetooth = false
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
        var lines = posts.filter { !$0.mine }.prefix(20).map { p in "[\(p.tag)] \(p.from): \(p.text)" }
        lines += cards.filter { $0.kind == .incoming && !$0.answered }.prefix(5).map { "[need] a neighbor needs: \($0.title). \($0.detail)" }
        return lines.isEmpty ? "No neighbor has posted anything yet." : lines.joined(separator: "\n")
    }

    /// Local AI reads the feed for its owner: on device (works with no network); Gemini through Firebase AI Logic when online.
    func refreshBrief(store: Store) {
        guard on, posts.contains(where: { !$0.mine }) || cards.contains(where: { $0.kind == .incoming }) else { return }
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
    /// The agents' conversation as this phone saw it, oldest first.
    private(set) var log: [AgentLine] = []
    /// What the owner told the agent, per need (already cleaned), so the agent can answer questions about it.
    @ObservationIgnored private var told: [String: String] = [:]
    @ObservationIgnored private var sosIds: Set<String> = []
    /// My needs nobody has answered yet: sent again when a new agent comes into reach (receivers drop repeats by id).
    @ObservationIgnored private var openNeeds: [MeshMsg] = []
    /// Needs this agent can meet, waiting for the other agent's answer before the owner is asked.
    /// What the other agents answered to each of my needs, and the timer that waits for the answers to settle.
    @ObservationIgnored private var answers: [String: [(from: String, text: String)]] = [:]
    /// What this phone heard from other phones: neighbourhood posts and the answers their agents gave to my requests.
    var heardReports: [String] {
        let fromAnswers = answers.values.flatMap { $0 }.suffix(8).map { "- another phone's agent answered: \($0.text)" }
        let fromPosts = posts.filter { !$0.mine }.prefix(6).map { "- [\($0.tag)] another phone reported: \($0.text)" }
        return Array(fromAnswers) + fromPosts
    }
    @ObservationIgnored private var settle: [String: Task<Void, Never>] = [:]

    private func say(_ who: AgentLine.Who, _ text: String, _ engine: String = "", _ ms: Int = 0) {
        log.append(AgentLine(who: who, text: text, engine: engine, ms: ms))
        if log.count > 120 { log.removeFirst(log.count - 120) }
    }

    /// One agent step, typed, through Firebase AI Logic's session API: Gemini when this phone is online, the on-device
    /// model when it is not (or when the owner chose "On device"). Same call, same type, either model.
    private func think<T: Generable & Sendable>(_ type: T.Type, _ instructions: String, _ prompt: String, store: Store) async -> (value: T, engine: String, ms: Int)? {
        let t0 = Date()
        let deviceOnly = UserDefaults.standard.string(forKey: "askMode") == "device" || ProcessInfo.processInfo.environment["FLOOD_DEMO_MODE"]?.lowercased() == "device"
        if Cloud.enabled, store.online, !deviceOnly,
           let v = try? await Assistant.withTimeout(8, { try await LanguageModelSession(model: Cloud.gemini, instructions: instructions).respond(to: prompt, generating: T.self).content }) {
            return (v, "Gemini", When.ms(since: t0))
        }
        if SystemLanguageModel.default.isAvailable,
           let v = try? await LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions).respond(to: prompt, generating: T.self).content {
            return (v, "On device", When.ms(since: t0))
        }
        return nil
    }
    /// Demo: answer "Can help" and accept the first offer without a tap (only with FLOOD_DEMO_MESH_AUTO=1).
    var auto = false
    var pace: Double = 0
    /// Settings: may this phone's agent answer other agents from its owner's reports? On unless the owner switched it off.
    var shareReports: Bool = UserDefaults.standard.object(forKey: "mesh.shareReports") as? Bool ?? true { didSet { UserDefaults.standard.set(shareReports, forKey: "mesh.shareReports") } }
    var showRoute = false
    /// Demo flag: opens or closes the Settings sheet on the Agents tab.
    var demoShowSettings = false

    let myId: String = {
        if let s = UserDefaults.standard.string(forKey: "mesh.id") { return s }
        let a = Array("23456789ABCDEFGHJKMNPQRSTVWXYZ")
        let s = "N-" + String((0..<4).map { _ in a[Int.random(in: 0..<a.count)] })
        UserDefaults.standard.set(s, forKey: "mesh.id"); return s
    }()
    @ObservationIgnored private var link: MeshLink?
    /// The second link (Network.framework). Both run; a message that arrives twice is dropped by its id.
    @ObservationIgnored private var net: NetLink?
    @ObservationIgnored private var mpcPeers: [String] = []
    @ObservationIgnored private var netPeers: [String] = []
    /// The third link (Bluetooth LE): the one radio that is on in every offline state.
    @ObservationIgnored private var ble: BLELink?
    @ObservationIgnored private var blePeers: [String] = []
    @ObservationIgnored private var seen: Set<String> = []
    @ObservationIgnored private var lastAsk = Date.distantPast
    @ObservationIgnored private var uplinked: Set<String> = []

    func start() {
        guard link == nil else { return }
        let l = MeshLink(name: myId)
        l.onPeers = { names in Task { @MainActor in Mesh.shared.mpcPeers = names; Mesh.shared.peersChanged() } }
        l.onData = { data, from in Task { @MainActor in await Mesh.shared.received(data, from: from) } }
        l.start(); link = l
        let n = NetLink(name: myId)
        n.log = { line in flog.notice("[Flood] mesh \(line, privacy: .public)") }
        n.onPeers = { names in Task { @MainActor in Mesh.shared.netPeers = names; Mesh.shared.peersChanged() } }
        n.onData = { data, from in Task { @MainActor in await Mesh.shared.received(data, from: from) } }
        n.start(); net = n
        let b = BLELink(name: myId)
        b.log = { line in flog.notice("[Flood] mesh \(line, privacy: .public)") }
        b.onPeers = { names in Task { @MainActor in Mesh.shared.blePeers = names; Mesh.shared.peersChanged() } }
        b.onData = { data, from in Task { @MainActor in await Mesh.shared.received(data, from: from) } }
        b.start(); ble = b
        flog.notice("[Flood] mesh started id=\(self.myId, privacy: .public)")
    }
    func stop() { link?.stop(); link = nil; net?.stop(); net = nil; ble?.stop(); ble = nil; mpcPeers = []; netPeers = []; blePeers = []; peers = []; flog.notice("[Flood] mesh stopped") }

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
    func post(_ text: String, store: Store, logged: Bool = false) async {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard on, !raw.isEmpty else { return }
        let clean = await PrivacyGuard.scrub(raw)
        if !logged {
            say(.owner, raw)
            if !clean.removed.isEmpty { say(.tool, "privacy · removed \(clean.removed.joined(separator: ", ")) on this phone before sending") }
        }
        let t = clean.text
        if !clean.removed.isEmpty { lastScrub = "Removed on this phone: \(clean.removed.joined(separator: ", "))" } else { lastScrub = nil }
        flog.notice("[Flood] mesh privacy by=\(clean.by, privacy: .public) removed=\(clean.removed.joined(separator: ","), privacy: .public)")
        var tag = "info", engine = "", ms = 0
        if let d = await think(PostTag.self, "You label short neighborhood messages sent during a flood.", "Message: \"\(t)\"", store: store) { tag = d.value.tag; engine = d.engine; ms = d.ms }
        var m = MeshMsg(id: UUID().uuidString, kind: "post", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970, text: String(t.prefix(280)))
        m.tag = tag
        if let p = store.point { m.lat = Self.coarse(p.y); m.lon = Self.coarse(p.x) }
        seen.insert(m.id); send(m)
        posts.insert(MeshPost(id: m.id, from: myId, text: m.text ?? t, tag: tag, at: Date(), lat: m.lat, lon: m.lon, hops: 0, mine: true), at: 0)
        say(.mine, "To all agents: [\(tag)] \(m.text ?? t)", engine, ms)
        flog.notice("[Flood] mesh post id=\(m.id.prefix(8), privacy: .public) tag=\(tag, privacy: .public) chars=\(t.count) peers=\(self.peers.count)")
        refreshBrief(store: store)
    }

    private func peersChanged() {
        let names = Array(Set(mpcPeers + netPeers + blePeers))
        if names.count > peers.count {
            hello(store: Store.shared)
            if meet == nil { for m in openNeeds.suffix(3) where Date().timeIntervalSince1970 - m.at < 900 { send(m); flog.notice("[Flood] mesh need re-sent to a new agent id=\(m.id.prefix(8), privacy: .public)") } }
        }
        peers = names.sorted()
        viaBluetooth = !names.isEmpty && mpcPeers.isEmpty && netPeers.isEmpty
        flog.notice("[Flood] mesh peers=\(names.count) \(names.sorted().joined(separator: ","), privacy: .public) (multipeer=\(self.mpcPeers.count) net=\(self.netPeers.count) ble=\(self.blePeers.count))")
    }

    private func put(_ c: MeshCard) { if let i = cards.firstIndex(where: { $0.id == c.id }) { cards[i] = c } else { cards.insert(c, at: 0) } }
    private func send(_ m: MeshMsg, except: String? = nil) {
        guard let d = try? JSONEncoder().encode(m) else { return }
        link?.send(d, except: except)
        net?.send(d, except: except)
        ble?.send(d, except: except)
    }

    // MARK: Requester

    /// True for a line that asks: ends in a question mark or opens with a question word.
    static func isQuestion(_ t: String) -> Bool {
        let s = t.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasSuffix("?") { return true }
        let first = s.split(separator: " ").first.map(String.init) ?? ""
        return ["is", "are", "can", "could", "does", "do", "did", "where", "who", "what", "when", "how", "which", "anyone", "anybody", "has", "have", "will", "should"].contains(first)
    }

    /// "My son needs an asthma inhaler" -> a typed need, sent to every phone in reach. `sos`: rescue, with the exact spot.
    func ask(_ text: String, sos: Bool = false, store: Store) async {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard on, !raw.isEmpty, !busy else { return }
        // Privacy first: personal details come out on the phone, before the request is parsed, sent or saved anywhere.
        let clean = await PrivacyGuard.scrub(raw)
        let t = clean.text
        if !clean.removed.isEmpty { lastScrub = "Removed on this phone: \(clean.removed.joined(separator: ", "))" } else { lastScrub = nil }
        flog.notice("[Flood] mesh privacy by=\(clean.by, privacy: .public) removed=\(clean.removed.joined(separator: ","), privacy: .public)")
        guard Date().timeIntervalSince(lastAsk) > 5 else { return }
        lastAsk = Date(); busy = true
        defer { busy = false }
        let t0 = Date()
        say(.owner, raw)
        if !clean.removed.isEmpty { say(.tool, "privacy · removed \(clean.removed.joined(separator: ", ")) on this phone before sending") }
        // An SOS goes out in the owner's own words: a model does not get to reinterpret a call for rescue.
        var need = MeshNeed(category: sos ? "rescue" : "other", item: sos ? "rescue" : String(t.prefix(40)), urgency: sos ? "now" : "today", summary: t)
        var by = "rules", engine = "", ms = 0
        let prompt = "Your owner, in a flood, told you: \"\(t)\". Decide whether it is a need or a report, and write it so another agent can act on it."
        let instructions = "You are a person's agent on a phone-to-phone network between neighbors in a flood. You turn what your owner tells you into a short typed message for the other agents. Keep their meaning and the facts that matter (who it is for, age, condition). No names, no street names or addresses (the area is sent separately), no medical advice, no invented details."
        // Only the text the privacy step already cleaned goes to a model; online that model is Gemini, offline the phone's own.
        if !sos, let d = await think(NeedDraft.self, instructions, prompt, store: store) {
            // A question to the neighbors is never a report, whatever the model called it (measured Nov 29: the phone's
            // model filed "Is Jefferson St passable?" as a road report and nobody was asked).
            if d.value.kind == "report", !Self.isQuestion(t) {
                busy = false; lastAsk = .distantPast
                await post(t, store: store, logged: true); return
            }
            // backstop: a street never rides along in the need, whatever the model wrote
            let sum = d.value.summary.replacingOccurrences(of: #"\s+(at|on|in|near)\s+(\d+\s+)?[A-Z][a-z]+(\s[A-Z][a-z]+)?\s+(St|Street|Ave|Avenue|Rd|Road|Blvd|Dr|Drive|Ln|Lane|Pl|Place|Ct|Court)\b\.?"#, with: "", options: .regularExpression)
            // a question goes out in the owner's own words: the model may sort it, it may not turn it into a statement
            // (measured Nov 29: a question about a street went out as "Road blocked by flood.")
            need = MeshNeed(category: d.value.category, item: d.value.item, urgency: d.value.urgency, summary: Self.isQuestion(t) ? t : sum)
            by = d.engine; engine = d.engine; ms = d.ms
        }
        var m = MeshMsg(id: UUID().uuidString, kind: "need", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970, need: need)
        if let p = store.point {
            // Area only (about half a mile) until a helper is confirmed; a rescue call carries the exact spot.
            m.lat = sos ? p.y : (p.y * 100).rounded() / 100
            m.lon = sos ? p.x : (p.x * 100).rounded() / 100
        }
        if sos, let d = store.report?.scenario(.now)?.depthFt ?? store.report?.scenario(.forecast)?.depthFt, d >= 0.1 { m.text = String(format: "water at the spot: %.1f ft", d) }
        seen.insert(m.id)
        send(m)
        // what the agent may repeat to other agents: never the street
        told[m.id] = t.replacingOccurrences(of: #"^(This is|I am|I'm) a neighbor[,.]?\s*"#, with: "", options: .regularExpression).replacingOccurrences(of: #"\s*\b(at|on|in|near)\s+(\d+\s+)?[A-Z][a-z]+(\s[A-Z][a-z]+)?\s+(St|Street|Ave|Avenue|Rd|Road|Blvd|Dr|Drive|Ln|Lane|Pl|Place|Ct|Court)\b\.?,?"#, with: "", options: .regularExpression)
        openNeeds.append(m)
        if sos { sosIds.insert(m.id) }
        let asks = !sos && Self.isQuestion(need.summary)
        say(.mine, asks ? "To all agents: my owner asks: \(need.summary)" : "To all agents: \(sos ? "SOS · " : "")need \(need.item) · \(need.urgency). \(need.summary)" + (m.text.map { " · " + $0 } ?? ""), engine, ms)
        if peers.isEmpty { say(.tool, "no agent in reach yet") }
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
        // FLOOD_DEMO_MESH_PACE=3: hold each incoming agent message this many seconds before acting on it, so a
        // recording can be read at real speed. Off (0) outside a demo launch.
        if pace > 0, m.kind == "agent", m.to == myId { try? await Task.sleep(for: .seconds(pace)) }
        switch m.kind {
        case "hello":
            if m.from != myId { flog.notice("[Flood] mesh hello from=\(m.from, privacy: .public) hops=\(m.hops)") }
        case "post":
            guard m.from != myId, let t = m.text else { return }
            posts.insert(MeshPost(id: m.id, from: m.from, text: t, tag: m.tag ?? "info", at: Date(timeIntervalSince1970: m.at), lat: m.lat, lon: m.lon, hops: m.hops), at: 0)
            if posts.count > 200 { posts.removeLast(posts.count - 200) }
            say(.other(m.from), "[\(m.tag ?? "info")] \(t)")
            flog.notice("[Flood] mesh post received from=\(m.from, privacy: .public) tag=\(m.tag ?? "info", privacy: .public) hops=\(m.hops)")
            refreshBrief(store: store)
        case "need":
            guard m.from != myId, let need = m.need else { return }
            flog.notice("[Flood] mesh need received id=\(m.id.prefix(8), privacy: .public) cat=\(need.category, privacy: .public) hops=\(m.hops) from=\(m.from, privacy: .public)")
            uplink(m, store: store)
            say(.other(m.from), Self.isQuestion(need.summary) ? "Asks: \(need.summary)" : "Need \(need.item) · \(need.urgency). \(need.summary)" + (m.text.map { " · " + $0 } ?? ""))
            if need.category == "rescue" {
                // A rescue call is carried, never answered with a guess.
                var r = MeshMsg(id: UUID().uuidString, kind: "agent", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970, replyTo: m.id, to: m.from,
                                text: store.online ? "I have your SOS and a connection: it is saved for responders now." : "I have your SOS. No connection here yet: I carry it and pass it to every agent I reach.")
                r.tag = "ack"
                seen.insert(r.id); send(r)
                say(.mine, "To \(m.from): " + (r.text ?? ""))
                return
            }
            // Answer from what my own owner reported, or from what this phone heard from other agents (marked as
            // second-hand), if any of it helps. The owner is not interrupted.
            guard shareReports else { say(.tool, "my owner switched answering off · passed along"); return }
            let own = posts.filter(\.mine).prefix(8).map { "- [\($0.tag)] my owner reported: \($0.text)" }
            let heard = posts.filter { !$0.mine && $0.from != m.from }.prefix(6).map { "- [\($0.tag)] another phone reported: \($0.text)" }
            let notes = own + heard
            guard !notes.isEmpty else { say(.tool, "check_my_owner's_reports → nothing to add · passed along"); return }
            guard let d = await think(KnowReply.self, "You are a person's agent on a phone-to-phone network between neighbors in a flood. Another agent asks for help. Answer only from the notes: what your own owner reported, and what other phones reported to you. If you use a note from another phone, begin with \"Another phone reported\". If none helps, say so.",
                                      "The other agent's need: \(need.item). \(need.summary)\nNotes:\n" + notes.joined(separator: "\n"), store: store),
                  d.value.helps, !d.value.answer.trimmingCharacters(in: .whitespaces).isEmpty else {
                say(.tool, "check_my_owner's_reports → nothing that helps · passed along"); return
            }
            var r = MeshMsg(id: UUID().uuidString, kind: "agent", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970, replyTo: m.id, to: nil, text: String(d.value.answer.prefix(240)))
            r.tag = "know"
            seen.insert(r.id); send(r)
            let secondHand = d.value.answer.lowercased().hasPrefix("another phone")
            say(.mine, "To all agents: " + (secondHand ? "" : "my owner knows: ") + d.value.answer, d.engine, d.ms)
            flog.notice("[Flood] mesh agent know sent for=\(m.id.prefix(8), privacy: .public) engine=\(d.engine, privacy: .public) ms=\(d.ms) own_notes=\(own.count) heard_notes=\(heard.count) second_hand=\(secondHand)")
        case "agent":
            guard let nid = m.replyTo, let t = m.text, m.from != myId else { return }
            switch m.tag {
            case "ask":
                guard m.to == myId, let mine = told[nid] else { return }
                say(.other(m.from), t)
                var a = "My owner did not say more than the request.", engine = "", ms = 0
                if let d = await think(AgentAnswer.self, "You are a person's agent on a phone-to-phone network between neighbors in a flood. Another agent asks you a question about your owner's request. Tell it the facts your owner gave you. Never invent anything.",
                                       "Your owner told you: \"\(mine)\"\nThe other agent asks: \(t)", store: store) {
                    a = d.value.facts.trimmingCharacters(in: .whitespaces) + (d.value.answersQuestion ? "" : " That is all my owner told me.")
                    engine = d.engine; ms = d.ms
                }
                a = await PrivacyGuard.scrub(a).text
                var r = MeshMsg(id: UUID().uuidString, kind: "agent", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970, replyTo: nid, to: m.from, text: String(a.prefix(200)))
                r.tag = "answer"
                seen.insert(r.id); send(r)
                say(.mine, "To \(m.from): \(a)", engine, ms)
                flog.notice("[Flood] mesh agent answer to=\(m.from, privacy: .public) engine=\(engine, privacy: .public) ms=\(ms)")
            case "know":
                // Knowledge is said to everyone: every agent in reach learns it. For my own need it also goes into the answer.
                say(.other(m.from), t)
                flog.notice("[Flood] mesh agent know from=\(m.from, privacy: .public) hops=\(m.hops) mine=\(self.told[nid] != nil)")
                guard told[nid] != nil else { return }
                answers[nid, default: []].append((m.from, t))
                settle[nid]?.cancel()
                // Conclude once the answers have gone quiet: agents answer several seconds apart (measured: 6 to 7 s).
                let wait = max(10, pace * 2.5)
                settle[nid] = Task { try? await Task.sleep(for: .seconds(wait)); if !Task.isCancelled { await self.conclude(nid, store: store) } }
            case "ack":
                guard m.to == myId else { return }
                say(.other(m.from), t)
                let n = (answers[nid]?.count ?? 0) + 1
                answers[nid, default: []].append((m.from, t))
                put(MeshCard(id: nid, kind: .info, title: "SOS carried by \(n) agent\(n == 1 ? "" : "s")", detail: "Each one passes it on to every phone it reaches, until one has a connection.", status: "Call 911 too if you can."))
            default: break
            }
        default: break
        }
    }

    /// The other agents have answered: put it together for my owner. Where to go is a public place, never a person.
    private func conclude(_ nid: String, store: Store) async {
        guard let got = answers[nid], !got.isEmpty, let mine = told[nid] else { return }
        let t0 = Date()
        var plan = SwarmPlan(summary: "", place: "", avoid: ""), engine = "", ms = 0
        let instructions = "You are a person's agent on a phone-to-phone network between neighbors in a flood. Other agents answered your owner's need with what their owners know. Tell your owner what that adds up to. Use only their replies. No medical advice."
        let prompt = "Your owner told you: \"\(mine)\"\nThe other agents replied:\n" + got.map { "- \($0.from): \($0.text)" }.joined(separator: "\n")
        // The summary is always a model's: one retry, and if no model answers the agents' own lines stay as they are.
        for attempt in 1...2 {
            if let d = await think(SwarmPlan.self, instructions, prompt, store: store) { plan = d.value; engine = d.engine; ms = d.ms; break }
            flog.error("[Flood] mesh conclude: no model answer, attempt \(attempt)")
        }
        guard answers[nid]?.count == got.count else { return }      // another answer came in meanwhile: its own timer concludes
        if engine.isEmpty {
            say(.tool, "no model available to sum up · the agents' answers are above")
            put(MeshCard(id: nid, kind: .info, title: "What \(got.count) agent\(got.count == 1 ? " knows" : "s know")", detail: got.map { "\($0.from): \($0.text)" }.joined(separator: "\n")))
            return
        }
        say(.mine, "For my owner: \(plan.summary)", engine, ms)
        var detail = plan.summary
        if !plan.avoid.trimmingCharacters(in: .whitespaces).isEmpty { detail += "\nAvoid: \(plan.avoid)" }
        var title = "What \(got.count) agent\(got.count == 1 ? " knows" : "s know")", status = ""
        // A place counts only if it is a public shelter this phone already knows: then the phone routes there itself.
        let want = plan.place.lowercased().trimmingCharacters(in: .whitespaces)
        if !want.isEmpty, let me = store.point,
           let sh = (store.shelters?.value.shelters ?? []).first(where: { let n = $0.title.lowercased(); return n.contains(want) || want.contains(n) || got.contains { $0.text.lowercased().contains(n) } }) {
            let spot = Pt(x: sh.lon, y: sh.lat)
            title = "Go to \(sh.title)"
            say(.tool, "check_shelter → \(sh.title) · " + (sh.inFloodZone ? "inside the flood zone" : "outside the flood zone"))
            if let r = await Router.shared.route(from: me, fromName: store.spotLabel, to: spot, toName: sh.title, mode: .walk) {
                status = Say.mi(r.meters) + " on foot, around the water"
                say(.tool, "route → " + status)
            }
            meet = MeshMeet(name: sh.title, lat: sh.lat, lon: sh.lon)
        }
        put(MeshCard(id: nid, kind: .meetup, title: title, detail: detail, status: status))
        // FLOOD_DEMO_MESH_ROUTE=1: after the card has been read, open the Map on the route (same as tapping the button)
        if showRoute, status.contains("on foot") {
            Task { try? await Task.sleep(for: .seconds(12)); flog.notice("[Flood] mesh route flag: opening the Map 12 s after the answer card"); MapUI.shared.goTab = 0; MapUI.shared.refitRoute(seconds: 1.0) }
        }
        flog.notice("[Flood] mesh concluded need=\(nid.prefix(8), privacy: .public) agents=\(got.count) place=\(plan.place, privacy: .public) engine=\(engine, privacy: .public) ms=\(ms) total_ms=\(When.ms(since: t0))")
    }


    /// The connection is back: requests made while offline are saved to Firestore now.
    func cameOnline(store: Store) {
        guard on else { return }
        for m in openNeeds.suffix(5) { uplink(m, store: store) }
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
            else {
                flog.notice("[Flood] mesh uplink firestore ok id=\(m.id.prefix(8), privacy: .public) hops=\(m.hops)")
                Task { @MainActor in Mesh.shared.say(.tool, "saved to Firestore · this phone has a connection") }
            }
        }
    }
}

// MARK: - Neighbors tab

struct NeighborsView: View {
    let store: Store
    @State private var mesh = Mesh.shared
    @State private var router = Router.shared
    @State private var text = ""
    @State private var showSettings = false

    /// Other agents are shown as Agent A, B, C… in the order they first speak (the raw ids stay in Settings and logs).
    var letters: [String: Int] {
        var m: [String: Int] = [:]
        for l in mesh.log { if case .other(let id) = l.who, m[id] == nil { m[id] = m.count } }
        for id in mesh.peers where m[id] == nil { m[id] = m.count }
        return m
    }
    func letter(_ id: String) -> String { let i = letters[id] ?? 0; return String(UnicodeScalar(UInt8(65 + i % 26))) }
    func color(_ id: String) -> Color { Theme.agents[(letters[id] ?? 0) % Theme.agents.count] }
    /// Replace raw agent ids in a line with "Agent A".
    func named(_ t: String) -> String { var s = t; for id in letters.keys { s = s.replacingOccurrences(of: id, with: "Agent " + letter(id)) }; return s }

    func badge(_ id: String, size: CGFloat = 26) -> some View {
        Text(letter(id)).font(.system(size: size * 0.46, weight: .heavy)).foregroundStyle(.white)
            .frame(width: size, height: size).background(color(id), in: .circle)
    }

    /// "On this phone · Firebase AI Logic · 1.6 s" under a line a model produced.
    func engineTag(_ l: AgentLine, onDark: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: l.engine == "Gemini" ? "cloud.fill" : "bolt.fill").font(.system(size: 10, weight: .bold))
            Text((l.engine == "Gemini" ? "Gemini" : "On this phone") + " · Firebase AI Logic · " + String(format: "%.1f s", Double(l.ms) / 1000)).font(.caption2.weight(.medium))
        }
        .foregroundStyle(.secondary)
    }

    /// A tool step as a small pill with an icon, in words.
    func pill(_ l: AgentLine) -> (icon: String, text: String) {
        let t = named(l.text)
        if t.hasPrefix("check_shelter → ") { let r = t.dropFirst(16).split(separator: "·").map { $0.trimmingCharacters(in: .whitespaces) }; return ("house.fill", "Shelter checked" + (r.count > 1 ? " · " + r[1] : "")) }
        if t.hasPrefix("route → ") { return ("figure.walk", "Route found · " + t.dropFirst(8)) }
        if t.hasPrefix("check_my_owner's_reports → ") { return ("doc.text.magnifyingglass", "Checked my reports · " + t.dropFirst(27)) }
        if t.hasPrefix("privacy") { return ("lock.fill", t.replacingOccurrences(of: "privacy · ", with: "").capitalizedFirst) }
        if t.contains("Firestore") { return ("icloud.and.arrow.up.fill", t.capitalizedFirst) }
        if t.hasPrefix("SOS carried") { return ("dot.radiowaves.left.and.right", t) }
        return ("checkmark.circle.fill", t.capitalizedFirst)
    }

    @ViewBuilder func line(_ l: AgentLine) -> some View {
        switch l.who {
        case .tool:
            let p = pill(l)
            Label(p.text, systemImage: p.icon).font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 1)
        case .owner:
            Text(l.text).font(.body).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Theme.orange, in: .rect(cornerRadius: 20))
                .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 56)
        case .mine:
            VStack(alignment: .trailing, spacing: 3) {
                Text("My agent").font(.caption).foregroundStyle(.secondary)
                Text(named(l.text)).font(.body).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(Theme.surface, in: .rect(cornerRadius: 20))
                if !l.engine.isEmpty { engineTag(l, onDark: false) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 44)
        case .other(let id):
            HStack(alignment: .bottom, spacing: 8) {
                badge(id)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Agent " + letter(id)).font(.caption).foregroundStyle(.secondary)
                    Text(named(l.text)).font(.body).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(color(id).opacity(0.18), in: .rect(cornerRadius: 20))      // each other agent has its own tint, never this phone's bubble colour
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 36)
        }
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Agents").font(.largeTitle.bold()).foregroundStyle(Theme.text)
                Spacer()
                Toggle("Agent mesh", isOn: Bindable(mesh).on).labelsHidden().tint(Theme.orange)
            }
            HStack(spacing: 6) {
                if mesh.on, !mesh.peers.isEmpty {
                    ForEach(mesh.peers.sorted { (letters[$0] ?? 99) < (letters[$1] ?? 99) }, id: \.self) { badge($0, size: 24) }
                    Text("\(mesh.peers.count) agent\(mesh.peers.count == 1 ? "" : "s") nearby" + (mesh.viaBluetooth ? " · over Bluetooth" : "")).font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.safe)
                } else {
                    Text(!mesh.on ? "Off. Switch on to talk to agents on phones nearby." : "Looking for agents nearby…").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.muted)
                }
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        header
                        if mesh.on {
                            if let hero = mesh.cards.first(where: { $0.kind == .meetup }) { card(hero).id("hero") }
                            else {
                                NeighborMap(me: store.point, neighbors: mesh.neighbors.values.sorted { $0.id < $1.id }, posts: Array(mesh.posts.prefix(8)), meet: mesh.meet)
                                    .frame(height: 170).clipShape(.rect(cornerRadius: 22))
                            }
                            if let b = mesh.brief {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Around you").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.orange)
                                    Text(b.headline).font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                                    ForEach(Array(b.points.prefix(3).enumerated()), id: \.offset) { _, pt in Text("• " + pt).font(.system(size: 14)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true) }
                                }
                                .padding(14).frame(maxWidth: .infinity, alignment: .leading).background(Theme.surface, in: .rect(cornerRadius: 20))
                            }
                            if mesh.log.isEmpty {
                                Text("Tell your agent what is going on. It talks to the other agents for you.")
                                    .font(.system(size: 16)).foregroundStyle(Theme.muted).frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 18)
                            }
                            ForEach(mesh.log) { l in line(l).id(l.id) }
                            ForEach(mesh.cards.filter { $0.kind == .info }) { c in card(c) }
                            Color.clear.frame(height: 1).id("end")
                        }
                    }
                    .padding(16)
                }
                .onChange(of: mesh.log.count) { withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
                // the answer is pinned at the top: scroll up to it when it arrives (the Map opens ~8 s later with the route flag)
                .onChange(of: mesh.cards) { withAnimation { if mesh.cards.contains(where: { $0.kind == .meetup }) { proxy.scrollTo("hero", anchor: .top) } else { proxy.scrollTo("end", anchor: .bottom) } } }
            }
            .background(Theme.bg)
            .safeAreaInset(edge: .bottom) {
                if mesh.on {
                    HStack(spacing: 10) {
                        HStack {
                            TextField("Tell your agent…", text: $text, axis: .vertical).lineLimit(1...3).foregroundStyle(Theme.text)
                            Button { let t = text; text = ""; Task { await mesh.ask(t, store: store) } } label: {
                                Image(systemName: mesh.busy ? "ellipsis.circle.fill" : "arrow.up.circle.fill").font(.system(size: 30)).foregroundStyle(Theme.orange)
                            }
                            .disabled(mesh.busy || text.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        .padding(.leading, 16).padding(.trailing, 6).padding(.vertical, 6).background(Theme.fill, in: .capsule)
                        Button { let t = text; text = ""; Task { await mesh.ask(t.isEmpty ? "I am stuck and the water is rising. I need help getting out." : t, sos: true, store: store) } } label: {
                            Text("SOS").font(.subheadline.weight(.bold)).foregroundStyle(.white)
                                .frame(width: 52, height: 52).background(Color.red, in: .circle)
                        }
                        .disabled(mesh.busy).accessibilityLabel("SOS")
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10).background(.bar)
                }
            }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { showSettings = true } label: { Image(systemName: "gearshape.fill").foregroundStyle(Theme.text) }.accessibilityLabel("Settings") } }
            .sheet(isPresented: $showSettings) { SettingsView(store: store) }
            .onChange(of: mesh.demoShowSettings) { _, v in showSettings = v }
        }
    }

    /// The answer is the hero: a solid card, the place in big type, one line why, the walk on a small map. Tap opens the map.
    @ViewBuilder func card(_ c: MeshCard) -> some View {
        let hero = c.kind == .meetup
        let walk = hero && c.status.contains("on foot")
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(hero ? "Your agent's answer" : "Your agent").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.orange)
                Text(c.title).font(hero ? .title.bold() : .title3.bold()).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                Text(named(c.detail)).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if walk, let r = router.current { RouteThumb(route: r).frame(height: 170).clipShape(.rect(cornerRadius: 14)) }
            if !c.status.isEmpty {
                HStack {
                    Text(c.status).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if walk { Text("Route").font(.subheadline.weight(.semibold)).foregroundStyle(.white).padding(.horizontal, 18).padding(.vertical, 8).background(Theme.orange, in: .capsule) }
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.hero, in: .rect(cornerRadius: 20))
        // the whole card is the button: "Go to <shelter>" opens the Map on the route around the water
        .contentShape(.rect(cornerRadius: 20))
        .onTapGesture { if walk { MapUI.shared.goTab = 0; MapUI.shared.refitRoute(seconds: 1.0) } }
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}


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
            let cyan = UIColor(red: 1, green: 0.353, blue: 0.122, alpha: 1), amber = UIColor(red: 1, green: 0.75, blue: 0.2, alpha: 1), green = UIColor(red: 0.3, green: 0.95, blue: 0.5, alpha: 1)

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
                style.addLayer(label("nb-label", ns, .white, dy: -1.8))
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
            let ms = source(style, "nb-meet", p.meet.map { [point($0.lat, $0.lon, "Go: " + $0.name)] } ?? [])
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
