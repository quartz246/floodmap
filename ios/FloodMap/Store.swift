import Foundation
import CoreLocation
import Network
import Observation

/// Where the app thinks the user is: real GPS, or a demo preset (for showing NJ / Philadelphia from anywhere).
enum Spot: Equatable {
    case gps
    case preset(Preset)
    case pinned(CLLocationCoordinate2D)
    static func == (a: Spot, b: Spot) -> Bool {
        switch (a, b) {
        case (.gps, .gps): true
        case let (.preset(x), .preset(y)): x.id == y.id
        case let (.pinned(x), .pinned(y)): x.latitude == y.latitude && x.longitude == y.longitude
        default: false
        }
    }
}

/// A feed value plus where it came from: the bundled pack snapshot, the on-phone cache, or a live fetch.
struct Fed<T: Sendable>: Sendable {
    var value: T
    var fetched: Date?
    var origin: Origin
    enum Origin: String, Sendable { case pack = "pack snapshot", cache = "saved on phone", live = "live" }
}

@MainActor
@Observable
final class Store {
    static let shared = Store()

    let manifest: Manifest?
    /// Downloaded county packs first (bigger, newer), then the bundled demo regions.
    var regions: [Region] { PackManager.shared.regions + (manifest?.regions ?? []) + AreaManager.shared.regions }

    /// An area was downloaded or removed on this phone: load it and recompute the report for the spot.
    func areaChanged(_ id: String) {
        regionData[id] = nil
        refreshReport(reason: "area changed", force: true)
    }
    var presets: [Preset] { manifest?.presets ?? [] }

    /// Name for a pinned spot (e.g. the safety demo start), shown instead of "Dropped pin".
    /// The name of the place that was picked (kept on the phone, so an offline relaunch still shows it).
    var pinName: String? = UserDefaults.standard.string(forKey: "pinName") { didSet { UserDefaults.standard.set(pinName, forKey: "pinName") } }
    var spot: Spot = .gps { didSet { Priv.note(spot); persistSpot(); refreshReport(reason: "spot") } }
    private(set) var gpsCoord: CLLocationCoordinate2D?
    private(set) var gpsDenied = false
    private(set) var regionData: [String: RegionData] = [:]
    private(set) var loading: Set<String> = []
    private(set) var report: FloodReport?
    var scenario: ScenarioKind = .base

    private(set) var online = false
    private(set) var networkKnown = false

    var gauges: Fed<GaugeFile>?
    var tides: Fed<TideFile>?
    var alerts: Fed<AlertFile>?
    var shelters: Fed<ShelterFile>?
    var national: Fed<NationalFile>?
    let states: [[Pt]]
    var liveGround: [String: GroundElev] = [:]
    let guidance: Guidance?

    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private let locator = CLLocationManager()
    @ObservationIgnored private var gpsTask: Task<Void, Never>?
    @ObservationIgnored private var lastReportPoint: Pt?

    init() {
        let t0 = Date()
        manifest = Pack.manifest()
        guidance = Pack.decode(Guidance.self, "guidance.json")
        if let g = Pack.decode(GaugeFile.self, "gauges.json") { gauges = Fed(value: g, fetched: When.parse(g.fetched), origin: .pack) }
        if let t = Pack.decode(TideFile.self, "tides.json") { tides = Fed(value: t, fetched: When.parse(t.fetched), origin: .pack) }
        if let a = Pack.decode(AlertFile.self, "alerts.json") { alerts = Fed(value: a, fetched: When.parse(a.fetched), origin: .pack) }
        if let s = Pack.decode(ShelterFile.self, "shelters.json") { shelters = Fed(value: s, fetched: When.parse(s.fetched), origin: .pack) }
        if let n = Pack.decode(NationalFile.self, "national.json") { national = Fed(value: n, fetched: When.parse(n.fetched), origin: .pack) }
        states = (Pack.decode(StatesFile.self, "us_states.json")?.rings ?? []).map { $0.compactMap { $0.count >= 2 ? Pt(x: $0[0], y: $0[1]) : nil } }
        flog.notice("[Flood] pack manifest \(self.manifest?.files.count ?? 0) files \(self.manifest?.total_mb ?? 0, format: .fixed(precision: 1)) MB, \(self.manifest?.regions.count ?? 0) regions; gauges \(self.gauges?.value.gauges.count ?? 0) tides \(self.tides?.value.stations.count ?? 0) alerts \(self.alerts?.value.alerts.count ?? 0) shelters \(self.shelters?.value.shelters.count ?? 0) in \(When.ms(since: t0)) ms")
        Live.loadCache(into: self)
        mergeShelterFlood(from: Pack.decode(ShelterFile.self, "shelters.json")?.shelters ?? [], source: "bundled")
        restoreSpot()
    }

    // MARK: lifecycle

    func start() {
        monitor.pathUpdateHandler = { path in
            let up = path.status == .satisfied
            let how = path.availableInterfaces.map { "\($0.type)" }.joined(separator: ",")
            Task { @MainActor in
                let was = Store.shared.online
                Store.shared.online = up
                if up && !was { Mesh.shared.cameOnline(store: Store.shared) }
                Store.shared.networkKnown = true
                flog.notice("[Flood] network \(up ? "ONLINE" : "OFFLINE", privacy: .public) via [\(how, privacy: .public)]")
                if !up { Store.shared.logOfflineAges() }
                if up && !was { Live.refreshAll(Store.shared, reason: "network back") }
            }
        }
        monitor.start(queue: DispatchQueue(label: "net"))
        startGPS()
        refreshReport(reason: "start")
        RemoteSettings.start()
        CloudStore.shared.listenPlaces()
        PackManager.shared.refresh(reason: "launch")
    }

    private func startGPS() {
        guard gpsTask == nil else { return }
        let st = locator.authorizationStatus
        flog.notice("[Flood] location auth status \(st.rawValue)")
        if st == .notDetermined { locator.requestWhenInUseAuthorization() }
        gpsTask = Task { [weak self] in
            do {
                for try await u in CLLocationUpdate.liveUpdates() {
                    guard let self else { return }
                    if u.authorizationDenied || u.authorizationDeniedGlobally {
                        if !self.gpsDenied { flog.notice("[Flood] location denied: use a demo place") }
                        self.gpsDenied = true
                        continue
                    }
                    guard let loc = u.location, loc.horizontalAccuracy >= 0, loc.horizontalAccuracy < 200 else { continue }
                    let first = self.gpsCoord == nil
                    self.gpsCoord = loc.coordinate
                    self.gpsDenied = false
                    if first { flog.notice("[Flood] gps fix \(loc.coordinate.latitude, format: .fixed(precision: 4)),\(loc.coordinate.longitude, format: .fixed(precision: 4)) ±\(Int(loc.horizontalAccuracy)) m") }
                    if self.spot == .gps { self.refreshReport(reason: "gps") }
                }
            } catch {
                flog.error("[Flood] location updates failed: \(String(reflecting: error), privacy: .public)")
            }
        }
    }

    // MARK: where am I

    var point: Pt? {
        switch spot {
        case .gps: gpsCoord.map { Pt(x: $0.longitude, y: $0.latitude) }
        case .preset(let p): Pt(x: p.lon, y: p.lat)
        case .pinned(let c): Pt(x: c.longitude, y: c.latitude)
        }
    }

    var spotLabel: String {
        switch spot {
        case .gps: gpsCoord == nil ? (gpsDenied ? "Location off" : "Finding you…") : "My location"
        case .preset(let p): p.name
        case .pinned: pinName ?? "Dropped pin"
        }
    }

    var isSimulated: Bool { spot != .gps }

    func region(for p: Pt) -> Region? {
        regions.first { $0.contains(lon: p.x, lat: p.y) } ?? regions.first { $0.contains(lon: p.x, lat: p.y, pad: 0.01) }
    }

    var currentRegion: Region? { point.flatMap(region(for:)) }

    func ensureLoaded(_ r: Region) {
        guard regionData[r.id] == nil, !loading.contains(r.id) else { return }
        loading.insert(r.id)
        Task.detached(priority: .userInitiated) {
            let d = Pack.loadRegion(r)
            await MainActor.run {
                Store.shared.regionData[r.id] = d
                Store.shared.loading.remove(r.id)
                Store.shared.computeShelterZones(in: d)
                Store.shared.refreshReport(reason: "region loaded", force: true)
            }
        }
    }

    func refreshReport(reason: String, force: Bool = false) {
        guard let p = point else { report = nil; return }
        if !force, let last = lastReportPoint, Geo.dist(last, p) < 15, report != nil, reason == "gps" { return }
        let reg = region(for: p)
        if let reg, regionData[reg.id] == nil { ensureLoaded(reg) }
        let data = reg.flatMap { regionData[$0.id] }
        let key = Live.groundKey(p)
        // Ground: a pinned 1 m lidar value (demo places, saved places) is used online AND offline, unchanged.
        // Other spots: a 1 m lidar lookup (online, then saved on the phone) or the offline grid; when the lidar
        // value replaces the grid it is shown as "updated", never silently.
        let pinned = pinnedGround(p)
        var ground = pinned ?? liveGround[key]
        if pinned == nil, var g = ground, let grid = data?.elev?.sample(lon: p.x, lat: p.y), abs(g.ft - grid) >= 0.3 { g.updatedFrom = grid; ground = g }
        report = Flood.report(at: p, label: spotLabel, data: data, gauges: gauges?.value, liveGround: ground)
        lastReportPoint = p
        if online, pinned == nil, liveGround[key] == nil { Live.fetchGround(self, p) }
    }

    /// Copy the build-time flood check (zone, ground, BFE, depth) onto the shelters in use. The live/saved
    /// shelter list can predate the check, so pack data always wins for these fields.
    func mergeShelterFlood(from src: [Shelter], source: String) {
        guard var cur = shelters, !src.isEmpty else { return }
        let byId = Dictionary(src.filter { $0.fld_zone != nil || $0.ground_1m != nil }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var n = 0
        for i in cur.value.shelters.indices {
            guard let f = byId[cur.value.shelters[i].id] else { continue }
            cur.value.shelters[i].fld_zone = f.fld_zone; cur.value.shelters[i].zone_sub = f.zone_sub; cur.value.shelters[i].zone_risk = f.zone_risk
            cur.value.shelters[i].ground_1m = f.ground_1m; cur.value.shelters[i].bfe = f.bfe; cur.value.shelters[i].depth100 = f.depth100
            n += 1
        }
        shelters = cur
        let inZone = cur.value.shelters.filter(\.inFloodZone).count
        flog.notice("[Flood] shelter zone check n=\(n) in_zone=\(inZone) source=\(source, privacy: .public)")
    }

    /// Shelters still without zone data inside a loaded region: point-in-polygon against its zones, ground from
    /// its grid and BFE by the FEMA rule, so ranking never relies on a missing check.
    func computeShelterZones(in d: RegionData) {
        guard var cur = shelters else { return }
        var n = 0
        for i in cur.value.shelters.indices {
            let s = cur.value.shelters[i]
            guard s.fld_zone == nil, d.region.contains(lon: s.lon, lat: s.lat) else { continue }
            let p = Pt(x: s.lon, y: s.lat)
            guard let z = d.zone(at: p) else { continue }
            cur.value.shelters[i].fld_zone = z.zone; cur.value.shelters[i].zone_sub = z.subtype; cur.value.shelters[i].zone_risk = z.risk.rawValue
            let g = s.ground_1m ?? d.elev?.sample(lon: p.x, lat: p.y)
            cur.value.shelters[i].ground_1m = g
            if let b = Flood.bfe(at: p, zone: z, lines: d.bfe)?.ft {
                cur.value.shelters[i].bfe = b
                if let g { cur.value.shelters[i].depth100 = b - g }
            }
            n += 1
        }
        guard n > 0 else { return }
        shelters = cur
        flog.notice("[Flood] shelter zone check n=\(n) in_zone=\(cur.value.shelters.filter(\.inFloodZone).count) source=computed(\(d.region.id, privacy: .public))")
    }

    /// Active NWS flood warnings/advisories for a county, by hazard: "coastal" (Coastal/Lakeshore Flood …) or
    /// "river" (Flood Warning, Flash Flood Warning, Flood Advisory, …). Matched by county UGC or county name.
    func floodHazards(_ c: CountyInfo) -> Set<String> {
        var out = Set<String>()
        let word = c.name.components(separatedBy: " County").first ?? c.name
        for a in activeAlerts where a.isFlood && (a.event.localizedCaseInsensitiveContains("warning") || a.event.localizedCaseInsensitiveContains("advisory")) {
            guard a.ugc.contains(c.ugc) || a.area.localizedCaseInsensitiveContains(word) else { continue }
            out.insert(a.event.localizedCaseInsensitiveContains("coastal") || a.event.localizedCaseInsensitiveContains("lakeshore") ? "coastal" : "river")
        }
        return out
    }

    /// FEMA zone at any point covered by a loaded region (destinations, shelters without a pack check).
    func zoneAt(_ p: Pt) -> Zone? {
        for r in regions where r.contains(lon: p.x, lat: p.y) {
            if let d = regionData[r.id], let z = d.zone(at: p) { return z }
        }
        return nil
    }

    func pinnedGround(_ p: Pt) -> GroundElev? {
        if case .preset(let pr) = spot, let g = pr.ground_1m {
            let at = When.parse(pr.ground_at)
            return GroundElev(ft: g, source: "USGS 1 m lidar (EPQS), pinned \(at.map { When.short($0) } ?? "")", live: false, fetched: at, note: "same value online and offline")
        }
        if let sp = CloudStore.shared.place(at: p), let g = sp.ground1m {
            return GroundElev(ft: g, source: "USGS 1 m lidar (EPQS), pinned for this saved place", live: false, fetched: sp.groundAt, note: "same value online and offline")
        }
        return nil
    }

    // MARK: alerts / shelters near me

    /// Alerts whose NWS county or forecast-zone codes cover the spot (presets carry their codes;
    /// a GPS spot is matched through its region's preset codes).
    var alertsHere: [NWSAlert] {
        guard let a = alerts?.value.alerts else { return [] }
        var codes = Set<String>()
        if case .preset(let p) = spot { [p.zone, p.county].compactMap { $0 }.forEach { codes.insert($0) } }
        if let r = currentRegion { presets.filter { $0.region == r.id }.forEach { p in [p.zone, p.county].compactMap { $0 }.forEach { codes.insert($0) } } }
        if let z = Live.pointCodes { z.forEach { codes.insert($0) } }
        if let p = point, let c = Counties.at(p) { codes.insert(c.ugc) }
        return a.filter { $0.active && !Set($0.ugc).isDisjoint(with: codes) }
    }

    var activeAlerts: [NWSAlert] { (alerts?.value.alerts ?? []).filter(\.active) }

    func nearestShelters(_ n: Int = 5) -> [(Shelter, Double)] {
        guard let p = point, let s = shelters?.value.shelters else { return [] }
        return s.map { ($0, Geo.dist(p, Pt(x: $0.lon, y: $0.lat))) }.sorted { a, b in
            // Open shelters first, then shelters outside the floodplain, then distance.
            if a.0.open != b.0.open { return a.0.open }
            return a.1 < b.1
        }.prefix(n).map { $0 }
    }

    // MARK: persistence

    private func persistSpot() {
        let ud = UserDefaults.standard
        switch spot {
        case .gps: ud.set("gps", forKey: "spot")
        case .preset(let p): ud.set("preset:\(p.id)", forKey: "spot")
        case .pinned(let c): ud.set("pin:\(c.latitude),\(c.longitude)", forKey: "spot")
        }
        flog.notice("[Flood] spot = \(Priv.place(self.spotLabel), privacy: .public)")
    }

    private func restoreSpot() {
        guard let s = UserDefaults.standard.string(forKey: "spot") else { return }
        if s.hasPrefix("preset:"), let p = presets.first(where: { $0.id == String(s.dropFirst(7)) }) { spot = .preset(p) }
        else if s.hasPrefix("pin:") {
            let parts = s.dropFirst(4).split(separator: ",").compactMap { Double($0) }
            if parts.count == 2 { spot = .pinned(.init(latitude: parts[0], longitude: parts[1])) }
        }
    }

    // MARK: data ages for the OFFLINE banner

    struct Age: Identifiable { let id: String; let what: String; let date: Date?; let origin: String }
    var ages: [Age] {
        var out: [Age] = []
        if let a = alerts { out.append(Age(id: "alerts", what: "NWS alerts", date: a.fetched, origin: a.origin.rawValue)) }
        if let g = gauges { out.append(Age(id: "gauges", what: "River & tide gauges", date: g.fetched, origin: g.origin.rawValue)) }
        if let t = tides { out.append(Age(id: "tides", what: "Tide stations", date: t.fetched, origin: t.origin.rawValue)) }
        if let s = shelters { out.append(Age(id: "shelters", what: "Shelters", date: s.fetched, origin: s.origin.rawValue)) }
        if let n = national { out.append(Age(id: "national", what: "US flood alerts & gauges", date: n.fetched, origin: n.origin.rawValue)) }
        if let r = report { out.append(Age(id: "zones", what: "FEMA flood zones", date: r.zonesFetched, origin: "pack")) }
        return out
    }

    func loadAllRegions() { regions.forEach(ensureLoaded) }

    var gpsPoint: Pt? { gpsCoord.map { Pt(x: $0.longitude, y: $0.latitude) } }

    /// Counties (FIPS) under an active NWS flood warning (county UGC codes or the county's name in the alert area).
    var warningCounties: Set<String> {
        var out = Set<String>()
        for a in activeAlerts where a.isFlood && a.event.localizedCaseInsensitiveContains("warning") {
            for c in Counties.list where a.ugc.contains(c.ugc) || a.area.localizedCaseInsensitiveContains(c.name.components(separatedBy: " County").first ?? c.name) { out.insert(c.fips) }
        }
        return out
    }

    /// A county pack arrived: add its gauges and shelters, and recompute the spot (it may now be covered).
    func packInstalled(_ m: PackManifest) {
        if let g = Pack.decode(GaugeFile.self, "gauges_\(m.rid).json"), var cur = gauges {
            for (k, v) in g.gauges where cur.value.gauges[k] == nil { cur.value.gauges[k] = v }
            cur.value.regions[m.rid] = Array(g.gauges.keys)
            gauges = cur
        }
        if let sf = Pack.decode(ShelterFile.self, "shelters_\(m.rid).json"), var cur = shelters {
            let have = Set(cur.value.shelters.map(\.id))
            cur.value.shelters += sf.shelters.filter { !have.contains($0.id) }
            shelters = cur
            mergeShelterFlood(from: sf.shelters, source: "pack \(m.rid) v\(m.version)")
        }
        regionData[m.rid] = nil
        refreshReport(reason: "pack installed", force: true)
    }

    var locationAuth: CLAuthorizationStatus { locator.authorizationStatus }
    /// GPS can't be used: denied/restricted, or never asked while on a demo place.
    var locationOff: Bool { gpsDenied || [.denied, .restricted].contains(locationAuth) || (locationAuth == .notDetermined && gpsCoord == nil && isSimulated) }
    var locationAsked: Bool { gpsDenied || locationAuth != .notDetermined }
    func requestLocation() {
        flog.notice("[Flood] location request, status \(self.locator.authorizationStatus.rawValue)")
        locator.requestWhenInUseAuthorization()
        spot = .gps
    }

    func logOfflineAges() {
        let now = Date()
        let parts = ages.map { "\($0.what)=\($0.date.map { When.age($0, now: now) } ?? "?")(\($0.origin))" }
        flog.notice("[Flood] offline: working from saved data; data ages \(parts.joined(separator: "; "), privacy: .public)")
    }

    /// Oldest live-feed time (alerts, gauges) — what the banner leads with.
    var feedsAsOf: Date? { [alerts?.fetched, gauges?.fetched].compactMap { $0 }.min() }
}
