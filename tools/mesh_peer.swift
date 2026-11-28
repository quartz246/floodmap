// A second agent on the Flood Map agent mesh, for testing with one iPhone: a Mac speaking the same
// MultipeerConnectivity protocol (service "floodmesh", the same JSON messages as ios/FloodMap/Mesh.swift).
// It is a real peer on the real radio link, not a simulation inside the app. The person at the Mac is this
// peer's owner. Like the phone's agent, this one first asks the other agent a question (written by the Mac's
// on-device model when it has one, else a fixed question), reads the answer, and only then asks its owner y/n.
//
//   swift tools/mesh_peer.swift --offers "inhaler,drinking water" --lat 40.7505 --lon -74.0275 [--yes] [--id N-MAC1]
//
// --yes answers "I can help" without asking (unattended runs only). Ctrl-C to stop.
import Foundation
import MultipeerConnectivity
#if canImport(FoundationModels)
import FoundationModels
#endif

/// One short question for the other agent, from this Mac's on-device model if it has one.
func agentQuestion(item: String, summary: String, have: String) async -> (String, String) {
    #if canImport(FoundationModels)
    if #available(macOS 26.0, *), !CommandLine.arguments.contains("--fixed-question"), SystemLanguageModel.default.isAvailable {
        let s = LanguageModelSession(model: SystemLanguageModel.default, instructions: "You are a person's agent on a phone-to-phone network between neighbors in a flood. Another agent asked for something your owner has. Reply with one short question (under 15 words) to that agent about the person in need or the exact item: who it is for, their age, which kind, how urgent. Not about travel or location. Only the question.")
        if let r = try? await s.respond(to: "The other agent's need: \(item). \(summary)\nYour owner has: \(have)").content {
            let q = r.trimmingCharacters(in: .whitespacesAndNewlines)
            if !q.isEmpty { return (String(q.prefix(200)), "on-device model") }
        }
    }
    #endif
    return ("Who is it for, and how old are they?", "fixed question")
}
setvbuf(stdout, nil, _IONBF, 0)   // print at once, also when the output is a pipe or a file

struct MeshNeed: Codable { var category: String; var item: String; var urgency: String; var summary: String }
struct MeshMsg: Codable {
    var id: String; var kind: String; var from: String; var ttl: Int; var hops: Int; var at: Double
    var need: MeshNeed?; var replyTo: String?; var to: String?; var text: String?; var lat: Double?; var lon: Double?; var place: String?; var tag: String?
}

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}
let offers = (arg("--offers") ?? "inhaler").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
let lat = Double(arg("--lat") ?? "40.7505") ?? 40.7505, lon = Double(arg("--lon") ?? "-74.0275") ?? -74.0275
let autoYes = CommandLine.arguments.contains("--yes")
let myId = arg("--id") ?? "N-MAC1"

final class Peer: NSObject, MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate {
    // the same MCPeerID across runs (kept in ~/.floodmesh-<id>), so the phone does not collect stale peers
    let me: MCPeerID = {
        let f = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".floodmesh-\(myId)")
        if let d = try? Data(contentsOf: f), let p = try? NSKeyedUnarchiver.unarchivedObject(ofClass: MCPeerID.self, from: d), p.displayName == myId { return p }
        let p = MCPeerID(displayName: myId)
        if let d = try? NSKeyedArchiver.archivedData(withRootObject: p, requiringSecureCoding: true) { try? d.write(to: f) }
        return p
    }()
    lazy var session = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
    lazy var advertiser = MCNearbyServiceAdvertiser(peer: me, discoveryInfo: nil, serviceType: "floodmesh")
    lazy var browser = MCNearbyServiceBrowser(peer: me, serviceType: "floodmesh")
    var seen = Set<String>()
    var pending: [String: (MeshMsg, String)] = [:]     // need id -> (the need, what this owner has that fits)
    // link state (main queue): never restart discovery while a peer is found or a handshake is in flight
    var found: [String: (peer: MCPeerID, at: Date, invited: Date?)] = [:]
    var connecting: Date?
    var lastActivity = Date()
    let t0 = Date()
    func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }
    func invite(_ p: MCPeerID, why: String) {
        found[p.displayName]?.invited = Date()
        browser.invitePeer(p, to: session, withContext: nil, timeout: 30)
        print("[peer] link invite sent to=\(p.displayName) why=\(why) t=\(ms()) ms")
    }
    func tick() {
        guard session.connectedPeers.isEmpty else { return }
        let now = Date()
        if let c = connecting, now.timeIntervalSince(c) < 30 { return }
        connecting = nil
        if !found.isEmpty {
            for (_, f) in found {
                let mine = me.displayName < f.peer.displayName
                let since = f.invited.map { now.timeIntervalSince($0) } ?? .infinity
                if since > 10, mine || now.timeIntervalSince(f.at) > 6 { invite(f.peer, why: f.invited == nil ? (mine ? "found" : "no invitation in 6 s") : "retry") }
            }
            return
        }
        if now.timeIntervalSince(lastActivity) > 20 {
            lastActivity = now
            advertiser.stopAdvertisingPeer(); browser.stopBrowsingForPeers(); advertiser.startAdvertisingPeer(); browser.startBrowsingForPeers()
            print("[peer] link nothing found for 20 s, discovery restarted t=\(ms()) ms")
        }
    }
    var posted = false

    func start() {
        session.delegate = self; advertiser.delegate = self; browser.delegate = self
        advertiser.startAdvertisingPeer(); browser.startBrowsingForPeers()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in self.tick() }
        print("[peer] \(myId) on the mesh · offers: \(offers.joined(separator: ", ")) · at \(lat),\(lon)")
    }
    func send(_ m: MeshMsg, except: MCPeerID? = nil) {
        let to = session.connectedPeers.filter { $0 != except }
        guard !to.isEmpty, let d = try? JSONEncoder().encode(m) else { return }
        try? session.send(d, toPeers: to, with: .reliable)
    }
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        let name = state == .connected ? "connected" : state == .connecting ? "connecting" : "notConnected"
        print("[peer] link session \(name) peer=\(peerID.displayName) t=\(ms()) ms")
        DispatchQueue.main.async {
            self.lastActivity = Date()
            switch state {
            case .connecting: self.connecting = Date()
            case .connected: self.connecting = nil
            default: self.connecting = nil; if self.found[peerID.displayName] != nil { self.found[peerID.displayName]?.invited = Date().addingTimeInterval(-8) }
            }
        }
        print("[peer] peers=\(session.connectedPeers.count) \(session.connectedPeers.map(\.displayName).joined(separator: ","))")
        guard state == .connected else { return }
        // presence with the area only (0.01 degree, about half a mile), then an optional chat post (--post "text")
        var h = MeshMsg(id: UUID().uuidString, kind: "hello", from: myId, ttl: 3, hops: 0, at: Date().timeIntervalSince1970)
        h.lat = (lat * 100).rounded() / 100; h.lon = (lon * 100).rounded() / 100
        seen.insert(h.id); send(h)
        if let text = arg("--post"), !posted {
            posted = true   // once, also when the link drops and comes back
            DispatchQueue.main.asyncAfter(deadline: .now() + (Double(arg("--post-after") ?? "6") ?? 6)) {
                var p = MeshMsg(id: UUID().uuidString, kind: "post", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970)
                p.text = text; p.tag = arg("--tag") ?? "road"; p.lat = h.lat; p.lon = h.lon
                self.seen.insert(p.id); self.send(p); print("[peer] posted: \(text)")
            }
        }
    }
    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        guard let m = try? JSONDecoder().decode(MeshMsg.self, from: data), !seen.contains(m.id) else { return }
        seen.insert(m.id)
        if m.ttl > 0, m.from != myId { var r = m; r.ttl -= 1; r.hops += 1; send(r, except: peerID) }
        switch m.kind {
        case "need":
            guard let n = m.need, m.from != myId else { return }
            print("[peer] NEED from \(m.from) hops=\(m.hops): \(n.item) · \(n.summary) [\(n.category), \(n.urgency)]\(m.text.map { " · " + $0 } ?? "")")
            let text = (n.item + " " + n.summary).lowercased()
            guard let fit = offers.first(where: { text.contains($0) || $0.split(separator: " ").contains { text.contains($0) && $0.count > 3 } }) ?? (n.category == "rescue" ? "help" : nil) else {
                print("[peer] nothing on the list fits; not answering"); return
            }
            let rescue = n.category == "rescue"
            if !rescue { pending[m.id] = (m, fit) }
            Task {
                let (q, by) = rescue ? ("How many people are with you, and can you move?", "fixed question") : await agentQuestion(item: n.item, summary: n.summary, have: fit)
                var r = MeshMsg(id: UUID().uuidString, kind: "agent", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970)
                r.replyTo = m.id; r.to = m.from; r.text = q; r.tag = "ask"
                let msg = r
                DispatchQueue.main.async { self.seen.insert(msg.id); self.send(msg); print("[peer] AGENT -> \(m.from) (\(by)): \(rescue ? "asking my owner now" : "my owner has \(fit)"). \(q)") }
            }
            if rescue { decide(m, "help", answer: "") }     // a rescue call reaches the owner at once
        case "agent":
            guard m.to == myId, m.tag == "answer", let nid = m.replyTo else { return }
            print("[peer] AGENT <- \(m.from): \(m.text ?? "")")
            guard let p = pending[nid] else { return }
            pending[nid] = nil
            decide(p.0, p.1, answer: m.text ?? "")
        case "post":
            if m.from != myId { print("[peer] CHAT from \(m.from) [\(m.tag ?? "info")] hops=\(m.hops): \(m.text ?? "")") }
        case "hello":
            if m.from != myId { print("[peer] hello from \(m.from), area \(m.lat ?? 0),\(m.lon ?? 0)") }
        case "meetup":
            guard m.to == myId else { return }
            print("[peer] MEETUP with \(m.from): \(m.place ?? "meeting point") at \(m.lat ?? 0),\(m.lon ?? 0)")
        default: break
        }
    }
    /// The one time the owner is asked: everything is known, the answer is yes or no.
    func decide(_ m: MeshMsg, _ fit: String, answer: String) {
        var yes = autoYes
        if !autoYes {
            print("[peer] A neighbor needs your '\(fit)'\(answer.isEmpty ? "" : " (\(answer))"). Go, and share this location? (y/n) ", terminator: "")
            yes = (readLine() ?? "").lowercased().hasPrefix("y")
        }
        guard yes else { print("[peer] owner passed"); return }
        var o = MeshMsg(id: UUID().uuidString, kind: "offer", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970)
        o.replyTo = m.id; o.to = m.from; o.text = fit == "help" ? "can come and help" : "has \(fit)"; o.lat = lat; o.lon = lon
        seen.insert(o.id); send(o)
        print("[peer] owner said yes; offer sent to \(m.from): \(o.text ?? "")")
    }
    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?,
                    invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        print("[peer] link invitation received from=\(peerID.displayName), accepted t=\(ms()) ms")
        DispatchQueue.main.async { self.connecting = Date(); self.lastActivity = Date() }
        invitationHandler(true, session)
    }
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) { print("[peer] link advertise FAILED: \(error.localizedDescription)") }
    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) { print("[peer] link browse FAILED: \(error.localizedDescription)") }
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        print("[peer] link found peer=\(peerID.displayName) t=\(ms()) ms")
        DispatchQueue.main.async {
            self.lastActivity = Date()
            self.found[peerID.displayName] = (peerID, Date(), nil)
            if self.me.displayName < peerID.displayName, !self.session.connectedPeers.contains(peerID) { self.invite(peerID, why: "found") }
        }
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        print("[peer] link lost peer=\(peerID.displayName) t=\(ms()) ms")
        DispatchQueue.main.async { self.found[peerID.displayName] = nil }
    }
}

let peer = Peer()
peer.start()
RunLoop.main.run()
