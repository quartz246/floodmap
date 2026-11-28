import Foundation
import SwiftUI
import CoreLocation
import MultipeerConnectivity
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
    var kind: String          // need | offer | meetup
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

    private func peersChanged(_ names: [String]) {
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
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard on, !t.isEmpty, !busy else { return }
        guard Date().timeIntervalSince(lastAsk) > 15 else { put(MeshCard(id: "rate", kind: .info, title: "One request at a time", detail: "Wait a few seconds before sending another.")); return }
        lastAsk = Date(); busy = true
        defer { busy = false }
        let t0 = Date()
        var need = MeshNeed(category: sos ? "rescue" : "other", item: String(t.prefix(40)), urgency: sos ? "now" : "today", summary: t)
        var by = "rules"
        let prompt = "Someone in a flood wrote this to their neighbors: \"\(t)\". Turn it into a need a stranger can act on."
        let instructions = "You turn a person's message into a short, typed request for help between neighbors in a flood. Keep their meaning. No names, no medical advice, no invented details."
        if Cloud.enabled, store.online, let d = try? await Assistant.withTimeout(8, { try await LanguageModelSession(model: Cloud.gemini, instructions: instructions).respond(to: prompt, generating: NeedDraft.self).content }) {
            need = MeshNeed(category: sos ? "rescue" : d.category, item: d.item, urgency: sos ? "now" : d.urgency, summary: d.summary); by = "cloud"
        } else if SystemLanguageModel.default.isAvailable, let d = try? await LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions).respond(to: prompt, generating: NeedDraft.self).content {
            need = MeshNeed(category: sos ? "rescue" : d.category, item: d.item, urgency: sos ? "now" : d.urgency, summary: d.summary); by = "on-device"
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
        switch m.kind {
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

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Toggle(isOn: Bindable(mesh).on) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Join the neighbor mesh").font(.headline)
                            Text("Phone to phone over Bluetooth and Wi-Fi. No internet needed. You are \(mesh.myId), never your name.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(14).background(Color.card, in: .rect(cornerRadius: 16))

                    if mesh.on {
                        Label(mesh.peers.isEmpty ? "Looking for phones nearby…" : "\(mesh.peers.count) phone\(mesh.peers.count == 1 ? "" : "s") in reach: \(mesh.peers.joined(separator: ", "))",
                              systemImage: "point.3.connected.trianglepath.dotted").font(.subheadline.weight(.semibold)).foregroundStyle(mesh.peers.isEmpty ? Color.secondary : Color.green)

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
