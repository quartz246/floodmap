// A second agent on the Flood Map agent mesh, for testing with one iPhone: a Mac speaking the same
// MultipeerConnectivity protocol (service "floodmesh", the same JSON messages as ios/FloodMap/Mesh.swift).
// It is a real peer on the real radio link, not a simulation inside the app. The person at the Mac is this
// peer's owner. Like the phone's agent, this one first asks the other agent a question (written by the Mac's
// on-device model when it has one, else a fixed question), reads the answer, and only then asks its owner y/n.
//
//   swift tools/mesh_peer.swift --id N-MAC1 --knows "note one|note two" [--asks] [--after 4] --lat 40.7505 --lon -74.0275
//
// --knows: what this agent's owner has reported; the agent answers other agents' needs from it. --asks: it asks one
// question back first. --after: seconds before it answers. Run several with different --id for a swarm
// (give all but one --no-ble: one Mac is one Bluetooth device). Ctrl-C to stop.
import Foundation
import MultipeerConnectivity
import Network
import CoreBluetooth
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
/// What this agent's owner has reported or knows, "a|b|c": the agent answers other agents' needs from these notes.
let knows = (arg("--knows") ?? "").split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
/// Seconds before this agent answers (several agents on one Mac answer one after the other).
let after = Double(arg("--after") ?? "2") ?? 2
/// This agent asks the requester one question back before it answers.
let asks = CommandLine.arguments.contains("--asks")
let myId = arg("--id") ?? "N-MAC1"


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
    static let service = CBUUID(string: "8C5D0001-6F2A-4B1E-9D3C-48474D455348")
    static let rxID = CBUUID(string: "8C5D0002-6F2A-4B1E-9D3C-48474D455348")
    static let txID = CBUUID(string: "8C5D0003-6F2A-4B1E-9D3C-48474D455348")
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
        net.log = { line in print("[peer] " + line) }
        net.onPeers = { names in DispatchQueue.main.async {
            self.netPeers = names
            print("[peer] net peers=\(names.count) \(names.joined(separator: ","))")
            self.prune(); for n in names { self.greet(n) }
        } }
        net.onData = { data, from in DispatchQueue.main.async { self.handle(data, from: from, via: nil) } }
        net.start()
        ble?.log = { line in print("[peer] " + line) }
        ble?.onPeers = { names in DispatchQueue.main.async {
            self.blePeers = names
            print("[peer] ble peers=\(names.count) \(names.joined(separator: ","))")
            self.prune(); for n in names { self.greet(n) }
        } }
        ble?.onData = { data, from in DispatchQueue.main.async { self.handle(data, from: from, via: nil) } }
        ble?.start()
        print("[peer] \(myId) on the mesh · knows \(knows.count) note\(knows.count == 1 ? "" : "s")\(asks ? " · asks back" : "") · at \(lat),\(lon)")
    }
    let net = NetLink(name: myId)
    var netPeers: [String] = []
    /// Bluetooth LE link; --no-ble switches it off (the terminal app needs Bluetooth permission on this Mac).
    let ble: BLELink? = CommandLine.arguments.contains("--no-ble") ? nil : BLELink(name: myId)
    var blePeers: [String] = []
    var helloSent = Set<String>()
    var needSent = false
    func send(_ m: MeshMsg, except: MCPeerID? = nil) { send(m, exceptName: except?.displayName) }
    /// Out on both links; the receiver drops the second copy by its id.
    func send(_ m: MeshMsg, exceptName: String?) {
        guard let d = try? JSONEncoder().encode(m) else { return }
        let to = session.connectedPeers.filter { $0.displayName != exceptName }
        if !to.isEmpty { try? session.send(d, toPeers: to, with: .reliable) }
        net.send(d, except: exceptName)
        ble?.send(d, except: exceptName)
    }
    /// A device became reachable on either link: presence with the area only, then the optional post.
    func greet(_ who: String) {
        guard !helloSent.contains(who) else { return }
        helloSent.insert(who)
        var h = MeshMsg(id: UUID().uuidString, kind: "hello", from: myId, ttl: 3, hops: 0, at: Date().timeIntervalSince1970)
        h.lat = (lat * 100).rounded() / 100; h.lon = (lon * 100).rounded() / 100
        seen.insert(h.id); send(h)
        // --need "Is 5th St passable?": this agent asks the others on its owner's behalf (--need-after seconds after linking)
        if let q = arg("--need"), !needSent {
            needSent = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (Double(arg("--need-after") ?? "8") ?? 8)) {
                var n = MeshMsg(id: UUID().uuidString, kind: "need", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970)
                n.need = MeshNeed(category: "other", item: String(q.prefix(40)), urgency: "today", summary: q)
                n.lat = (lat * 100).rounded() / 100; n.lon = (lon * 100).rounded() / 100
                self.seen.insert(n.id); self.send(n); print("[peer] NEED sent: \(q)")
            }
        }
        if let text = arg("--post"), !posted {
            posted = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (Double(arg("--post-after") ?? "6") ?? 6)) {
                var p = MeshMsg(id: UUID().uuidString, kind: "post", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970)
                p.text = text; p.tag = arg("--tag") ?? "road"; p.lat = h.lat; p.lon = h.lon
                self.seen.insert(p.id); self.send(p); print("[peer] posted: \(text)")
            }
        }
    }
    func handle(_ data: Data, from name: String, via: MCPeerID?) {
        guard let m = try? JSONDecoder().decode(MeshMsg.self, from: data), !seen.contains(m.id) else { return }
        seen.insert(m.id)
        if m.ttl > 0, m.from != myId { var r = m; r.ttl -= 1; r.hops += 1; send(r, exceptName: name) }
        act(m)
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
        let who = peerID.displayName
        DispatchQueue.main.async { if state == .connected { self.greet(who) } else { self.prune() } }
    }
    /// Forget the greeting for a device that is no longer reachable on either link, so it is greeted again when it returns.
    func prune() {
        let here = Set(session.connectedPeers.map(\.displayName) + netPeers + blePeers)
        helloSent = helloSent.filter { here.contains($0) }
    }
    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        let who = peerID.displayName
        DispatchQueue.main.async { self.handle(data, from: who, via: peerID) }
    }
    func act(_ m: MeshMsg) {
        switch m.kind {
        case "need":
            guard let n = m.need, m.from != myId else { return }
            print("[peer] NEED from \(m.from) hops=\(m.hops): \(n.item) · \(n.summary) [\(n.category), \(n.urgency)]\(m.text.map { " · " + $0 } ?? "")")
            if n.category == "rescue" {
                // a rescue call is carried, not answered with a guess; one agent also asks for the details
                DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                    self.reply(m, tag: "ack", to: m.from, "I have your SOS. No connection here yet: I carry it and pass it to every agent I reach.")
                    if asks { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.reply(m, tag: "ask", to: m.from, "How many people are with you, and can you move?") } }
                }
                return
            }
            guard !knows.isEmpty else { print("[peer] my owner has reported nothing; passed along"); return }
            if asks, n.category == "medical" {
                // for a medical need this agent asks one thing back first, then answers once it has the reply
                waiting[m.id] = m
                Task {
                    let (q, by) = await agentQuestion(item: n.item, summary: n.summary, have: "notes that may help")
                    DispatchQueue.main.asyncAfter(deadline: .now() + after) { self.reply(m, tag: "ask", to: m.from, q); print("[peer] (question by \(by))") }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + after) { self.tellWhatIKnow(m) }
            }
        case "agent":
            guard m.from != myId, let nid = m.replyTo else { return }
            if m.tag == "answer", m.to == myId {
                print("[peer] AGENT <- \(m.from): \(m.text ?? "")")
                if let need = waiting[nid] { waiting[nid] = nil; DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.tellWhatIKnow(need) } }
            } else if m.tag == "know" {
                print("[peer] HEARD \(m.from) tell everyone: \(m.text ?? "")")
            }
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
    var waiting: [String: MeshMsg] = [:]
    func reply(_ need: MeshMsg, tag: String, to: String?, _ text: String) {
        var r = MeshMsg(id: UUID().uuidString, kind: "agent", from: myId, ttl: 4, hops: 0, at: Date().timeIntervalSince1970)
        r.replyTo = need.id; r.to = to; r.text = text; r.tag = tag
        seen.insert(r.id); send(r)
        print("[peer] AGENT -> \(to ?? "all agents") [\(tag)]: \(text)")
    }
    /// Answer a need with what this agent's owner has reported (--knows), said to every agent so all of them learn it.
    func tellWhatIKnow(_ need: MeshMsg) {
        for (i, k) in knows.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 3) { self.reply(need, tag: "know", to: nil, k) }
        }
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
