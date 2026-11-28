// A second device on the Flood Map neighbor mesh, for testing with one iPhone: a Mac speaking the same
// MultipeerConnectivity protocol (service "floodmesh", the same JSON messages as ios/FloodMap/Mesh.swift).
// It is a real peer on the real radio link, not a simulation inside the app. The person at the Mac is this
// peer's owner: when a need fits what they offer, it asks y/n before answering, like the phone does.
//
//   swift tools/mesh_peer.swift --offers "inhaler,drinking water" --lat 40.7505 --lon -74.0275 [--yes] [--id N-MAC1]
//
// --yes answers "I can help" without asking (unattended runs only). Ctrl-C to stop.
import Foundation
import MultipeerConnectivity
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
    let me = MCPeerID(displayName: myId)
    lazy var session = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
    lazy var advertiser = MCNearbyServiceAdvertiser(peer: me, discoveryInfo: nil, serviceType: "floodmesh")
    lazy var browser = MCNearbyServiceBrowser(peer: me, serviceType: "floodmesh")
    var seen = Set<String>()
    var posted = false

    func start() {
        session.delegate = self; advertiser.delegate = self; browser.delegate = self
        advertiser.startAdvertisingPeer(); browser.startBrowsingForPeers()
        print("[peer] \(myId) on the mesh · offers: \(offers.joined(separator: ", ")) · at \(lat),\(lon)")
    }
    func send(_ m: MeshMsg, except: MCPeerID? = nil) {
        let to = session.connectedPeers.filter { $0 != except }
        guard !to.isEmpty, let d = try? JSONEncoder().encode(m) else { return }
        try? session.send(d, toPeers: to, with: .reliable)
    }
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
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
            guard let fit = offers.first(where: { text.contains($0) || $0.split(separator: " ").contains { text.contains($0) && $0.count > 3 } }) else {
                print("[peer] nothing on the list fits; not answering"); return
            }
            var yes = autoYes
            if !autoYes {
                print("[peer] You said you can help with '\(fit)'. Offer help and share this location? (y/n) ", terminator: "")
                yes = (readLine() ?? "").lowercased().hasPrefix("y")
            }
            guard yes else { print("[peer] passed"); return }
            var o = MeshMsg(id: UUID().uuidString, kind: "offer", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970)
            o.replyTo = m.id; o.to = m.from; o.text = "has: \(fit)"; o.lat = lat; o.lon = lon
            seen.insert(o.id); send(o)
            print("[peer] offer sent to \(m.from): has \(fit)")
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
    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?,
                    invitationHandler: @escaping (Bool, MCSession?) -> Void) { invitationHandler(true, session) }
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        if me.displayName < peerID.displayName { browser.invitePeer(peerID, to: session, withContext: nil, timeout: 20) }
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}
}

let peer = Peer()
peer.start()
RunLoop.main.run()
