import Foundation

/// NWPS /stageflow response (only the fields the app uses).
struct SF: Decodable, Sendable {
    struct S: Decodable, Sendable { let issuedTime: String?; let data: [P]? }
    struct P: Decodable, Sendable { let validTime: String; let primary: Double? }
    let observed: S?
    let forecast: S?
}

/// Live NOAA / FEMA / USGS feeds. Every refresh is saved on the phone with its fetch time, so when the
/// network drops the app shows the newest copy it has ("as of 2:14 AM, offline"). The bundled pack
/// snapshot is the floor: the app is never empty.
@MainActor
enum Live {
    nonisolated static let ua = "floodmap-demo/1.0"
    static var pointCodes: [String]? = nil
    private static var refreshing = false
    private static var groundInFlight: Set<String> = []
    static private(set) var lastRefresh: Date?
    static private(set) var lastResult = ""

    static func groundKey(_ p: Pt) -> String { String(format: "%.4f,%.4f", p.y, p.x) }

    // MARK: cache on the phone

    private static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("live", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private struct Saved<T: Codable>: Codable { let fetched: Date; let value: T }

    private static func save<T: Codable>(_ name: String, _ v: T, _ at: Date) {
        do { try JSONEncoder().encode(Saved(fetched: at, value: v)).write(to: dir.appendingPathComponent("\(name).json"), options: .atomic) }
        catch { flog.error("[Flood] cache write \(name, privacy: .public) failed: \(String(reflecting: error), privacy: .public)") }
    }

    private static func load<T: Codable>(_ name: String, _ t: T.Type) -> (T, Date)? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("\(name).json")), let s = try? JSONDecoder().decode(Saved<T>.self, from: d) else { return nil }
        return (s.value, s.fetched)
    }

    /// At launch: use the phone's saved copy when it is newer than the bundled snapshot.
    static func loadCache(into s: Store) {
        func pick<T: Sendable & Codable>(_ name: String, _ cur: Fed<T>?) -> Fed<T>? {
            guard let got = load(name, T.self) else { return cur }
            let (v, at) = got
            if let c = cur, let cf = c.fetched, cf >= at { return cur }
            flog.notice("[Flood] cache \(name, privacy: .public) from phone, fetched \(When.short(at), privacy: .public) (\(When.age(at), privacy: .public))")
            return Fed(value: v, fetched: at, origin: .cache)
        }
        s.alerts = pick("alerts", s.alerts)
        s.gauges = pick("gauges", s.gauges)
        s.tides = pick("tides", s.tides)
        s.shelters = pick("shelters", s.shelters)
        s.national = pick("national", s.national)
        if let got = load("ground", [String: Double].self) {
            for (k, v) in got.0 { s.liveGround[k] = GroundElev(ft: v, source: "USGS 1 m lidar (EPQS, saved on this phone)", live: true, fetched: nil, note: "point value from the 1 m 3DEP model") }
        }
        if let got = load("pointcodes", [String].self) { pointCodes = got.0 }
    }

    // MARK: refresh

    static func refreshAll(_ s: Store, reason: String) {
        guard !refreshing else { return }
        refreshing = true
        let t0 = Date()
        flog.notice("[Flood] live refresh start (\(reason, privacy: .public))")
        Task {
            async let a = fetchAlerts()
            async let g = fetchGauges(s.gauges?.value)
            async let t = fetchTides(s.tides?.value)
            async let sh = fetchOpenShelters(s.shelters?.value, regions: s.regions)
            async let na = fetchNational()
            let (alerts, gauges, tides, shelters, national) = await (a, g, t, sh, na)
            let now = Date()
            var ok: [String] = [], bad: [String] = []
            if let alerts { s.alerts = Fed(value: alerts, fetched: now, origin: .live); save("alerts", alerts, now); ok.append("alerts \(alerts.alerts.count)") } else { bad.append("alerts") }
            if let gauges { s.gauges = Fed(value: gauges.0, fetched: now, origin: .live); save("gauges", gauges.0, now); ok.append("gauges \(gauges.1)/\(gauges.0.gauges.count)") } else { bad.append("gauges") }
            if let tides { s.tides = Fed(value: tides.0, fetched: now, origin: .live); save("tides", tides.0, now); ok.append("tides \(tides.1)/\(tides.0.stations.count)") } else { bad.append("tides") }
            if let national {
                if national.alerts.isEmpty, let prev = s.national, !prev.value.alerts.isEmpty {
                    // The NOAA service answers 0 features for a few seconds while it updates (seen 2026-11-27):
                    // keep the last good list with its own age instead of blanking the map.
                    flog.notice("[Flood] national alerts empty (HTTP 200, 0 features): keeping last good list of \(prev.value.alerts.count) from \(prev.fetched.map { When.short($0) } ?? "?", privacy: .public)")
                    ok.append("US alerts kept \(prev.value.alerts.count) (fetch returned 0)")
                } else {
                    s.national = Fed(value: national, fetched: now, origin: .live); save("national", national, now)
                    ok.append("US alerts \(national.alerts.count) gauges \(national.gauges.count)")
                }
            } else { bad.append("national") }
            if let shelters { s.shelters = Fed(value: shelters, fetched: now, origin: .live); save("shelters", shelters, now); ok.append("shelters open \(shelters.open_now)") } else { bad.append("shelters") }
            if let p = s.point, s.spot == .gps { await fetchPointCodes(p) }
            lastRefresh = now
            lastResult = bad.isEmpty ? "All feeds updated" : "Updated: \(ok.joined(separator: ", ")). Failed: \(bad.joined(separator: ", "))"
            flog.notice("[Flood] live refresh done in \(When.ms(since: t0)) ms ok=[\(ok.joined(separator: "; "), privacy: .public)] failed=[\(bad.joined(separator: ","), privacy: .public)]")
            refreshing = false
            s.refreshReport(reason: "live refresh", force: true)
            PackManager.shared.refresh(reason: "after live refresh")
        }
    }

    // MARK: HTTP

    nonisolated static func get(_ url: String, _ q: [String: String] = [:], timeout: TimeInterval = 12) async -> Data? {
        guard var c = URLComponents(string: url) else { return nil }
        if !q.isEmpty { c.queryItems = q.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let u = c.url else { return nil }
        var r = URLRequest(url: u, timeoutInterval: timeout)
        r.setValue(ua, forHTTPHeaderField: "User-Agent")
        r.setValue("application/geo+json, application/json", forHTTPHeaderField: "Accept")
        do {
            let (d, resp) = try await URLSession.shared.data(for: r)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { flog.error("[Flood] http \(code) \(u.host ?? "", privacy: .public)\(u.path, privacy: .public)"); return nil }
            return d
        } catch {
            flog.error("[Flood] fetch failed \(u.host ?? "", privacy: .public)\(u.path, privacy: .public): \((error as NSError).localizedDescription, privacy: .public)")
            return nil
        }
    }

    nonisolated static func json(_ d: Data?) -> [String: Any]? { d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }

    // MARK: NWS alerts

    nonisolated static func fetchAlerts() async -> AlertFile? {
        let t0 = Date()
        var out: [NWSAlert] = [], seen = Set<String>()
        for area in ["NJ", "PA"] {
            guard let j = json(await get("https://api.weather.gov/alerts/active", ["area": area])), let fs = j["features"] as? [[String: Any]] else { return nil }
            for f in fs {
                guard let p = f["properties"] as? [String: Any], let id = p["id"] as? String, !seen.contains(id) else { continue }
                seen.insert(id)
                func s(_ k: String) -> String? { p[k] as? String }
                out.append(NWSAlert(id: id, event: s("event") ?? "", severity: s("severity"), urgency: s("urgency"), headline: s("headline") ?? "",
                                    area: s("areaDesc") ?? "", ugc: ((p["geocode"] as? [String: Any])?["UGC"] as? [String]) ?? [],
                                    sent: s("sent"), effective: s("effective"), onset: s("onset"), expires: s("expires"), ends: s("ends"),
                                    sender: s("senderName") ?? "", description: String((s("description") ?? "").prefix(2500)),
                                    instruction: String((s("instruction") ?? "").prefix(1200))))
            }
        }
        let flood = out.filter(\.isFlood).count
        flog.notice("[Flood] alerts live: \(out.count) active NJ+PA, \(flood) flood-related, in \(When.ms(since: t0)) ms")
        return AlertFile(fetched: ISO8601DateFormatter().string(from: Date()), source: "NWS api.weather.gov/alerts/active (live)", alerts: out)
    }

    static func fetchPointCodes(_ p: Pt) async {
        guard let j = json(await get(String(format: "https://api.weather.gov/points/%.4f,%.4f", p.y, p.x))), let pr = j["properties"] as? [String: Any] else { return }
        let codes = ["forecastZone", "county", "fireWeatherZone"].compactMap { (pr[$0] as? String)?.split(separator: "/").last.map(String.init) }
        pointCodes = codes
        save("pointcodes", codes, Date())
        flog.notice("[Flood] nws point codes \(codes.joined(separator: ","), privacy: .public)")
    }

    // MARK: NWPS gauges (observed + forecast; flood stages and impacts come from the pack)

    nonisolated static func fetchGauges(_ base: GaugeFile?) async -> (GaugeFile, Int)? {
        guard var file = base else { return nil }
        let t0 = Date()
        let lids = Array(file.gauges.keys)
        let results = await withTaskGroup(of: (String, SF?).self) { g in
            for lid in lids { g.addTask { (lid, (await get("https://api.water.noaa.gov/nwps/v1/gauges/\(lid)/stageflow")).flatMap { try? JSONDecoder().decode(SF.self, from: $0) }) } }
            var out: [(String, SF?)] = []
            for await r in g { out.append(r) }
            return out
        }
        var n = 0
        for (lid, sf) in results {
            guard let sf, var gauge = file.gauges[lid] else { continue }
            let obs = (sf.observed?.data ?? []).compactMap { p in p.primary.flatMap { $0 > -999 ? TV(t: p.validTime, v: $0) : nil } }
            let fc = (sf.forecast?.data ?? []).compactMap { p in p.primary.flatMap { $0 > -999 ? TV(t: p.validTime, v: $0) : nil } }
            let thin = Array(obs.suffix(192).enumerated().filter { $0.offset % 4 == 0 }.map(\.element)) + (obs.last.map { [$0] } ?? [])
            gauge.observed = Series(issued: sf.observed?.issuedTime, data: thin)
            gauge.forecast = Series(issued: sf.forecast?.issuedTime, data: fc)
            file.gauges[lid] = gauge
            n += 1
        }
        guard n > 0 else { return nil }
        file.fetched = ISO8601DateFormatter().string(from: Date())
        file.source = "NOAA NWPS api.water.noaa.gov (live)"
        let worst = file.gauges.values.map { ($0.lid, $0.worst) }.filter { $0.1 >= .minor }.map { "\($0.0)=\($0.1.rawValue)" }
        flog.notice("[Flood] gauges live: \(n)/\(lids.count) updated in \(When.ms(since: t0)) ms; at/forecast minor+: \(worst.joined(separator: " "), privacy: .public)")
        return (file, n)
    }

    // MARK: CO-OPS tides (NAVD88)

    nonisolated static func fetchTides(_ base: TideFile?) async -> (TideFile, Int)? {
        guard var file = base else { return nil }
        let t0 = Date()
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMdd HH:mm"
        let now = Date()
        let beg = f.string(from: now.addingTimeInterval(-36 * 3600)), end = f.string(from: now.addingTimeInterval(48 * 3600)), nowS = f.string(from: now)
        var n = 0
        for i in file.stations.indices {
            let sid = file.stations[i].id
            let q = ["station": sid, "datum": "NAVD", "units": "english", "time_zone": "gmt", "format": "json", "application": "floodmap-demo"]
            let api = "https://api.tidesandcurrents.noaa.gov/api/prod/datagetter"
            var q1 = q; q1["product"] = "water_level"; q1["begin_date"] = beg; q1["end_date"] = nowS
            var q2 = q; q2["product"] = "predictions"; q2["interval"] = "hilo"; q2["begin_date"] = beg; q2["end_date"] = end
            if let wl = json(await get(api, q1))?["data"] as? [[String: Any]] {
                let obs = wl.compactMap { d -> TV? in guard let t = d["t"] as? String, let v = Double(d["v"] as? String ?? "") else { return nil }; return TV(t: t, v: v) }
                if !obs.isEmpty { file.stations[i].observed = Array(obs.enumerated().filter { $0.offset % 10 == 0 }.map(\.element)) + [obs.last!]; n += 1 }
            }
            if let pr = json(await get(api, q2))?["predictions"] as? [[String: Any]] {
                file.stations[i].hilo = pr.compactMap { d in guard let t = d["t"] as? String, let v = Double(d["v"] as? String ?? "") else { return nil }; return HiLo(t: t, v: v, type: d["type"] as? String ?? "") }
            }
        }
        guard n > 0 else { return nil }
        file.fetched = ISO8601DateFormatter().string(from: Date())
        file.source = "NOAA CO-OPS api.tidesandcurrents.noaa.gov (live)"
        flog.notice("[Flood] tides live: \(n)/\(file.stations.count) stations in \(When.ms(since: t0)) ms")
        return (file, n)
    }

    // MARK: FEMA open shelters

    nonisolated static func fetchOpenShelters(_ base: ShelterFile?, regions: [Region]) async -> ShelterFile? {
        guard var file = base, !regions.isEmpty else { return nil }
        let t0 = Date()
        let w = regions.map { $0.bbox[0] }.min()! - 0.15, s = regions.map { $0.bbox[1] }.min()! - 0.15
        let e = regions.map { $0.bbox[2] }.max()! + 0.15, n = regions.map { $0.bbox[3] }.max()! + 0.15
        guard let j = json(await get("https://gis.fema.gov/arcgis/rest/services/NSS/FEMA_NSS/MapServer/0/query", [
            "where": "1=1", "geometry": "\(w),\(s),\(e),\(n)", "geometryType": "esriGeometryEnvelope", "inSR": "4326", "outSR": "4326",
            "outFields": "*", "returnGeometry": "true", "f": "json"])), let fs = j["features"] as? [[String: Any]] else { return nil }
        var openIds = Set<Int>()
        for f in fs {
            guard let raw = f["attributes"] as? [String: Any] else { continue }
            var a: [String: Any] = [:]
            for (k, v) in raw { a[k.lowercased()] = v }
            guard let id = (a["shelter_id"] as? NSNumber)?.intValue else { continue }
            openIds.insert(id)
            if !file.shelters.contains(where: { $0.id == id }) {
                let g = f["geometry"] as? [String: Any]
                guard let lon = (g?["x"] as? NSNumber)?.doubleValue ?? (a["longitude"] as? NSNumber)?.doubleValue,
                      let lat = (g?["y"] as? NSNumber)?.doubleValue ?? (a["latitude"] as? NSNumber)?.doubleValue else { continue }
                func s(_ k: String) -> String? { a[k] as? String }
                file.shelters.append(Shelter(id: id, name: s("shelter_name") ?? "Shelter", address: s("address") ?? s("address_1") ?? "", city: s("city") ?? "",
                                             state: s("state"), zip: s("zip"), lat: lat, lon: lon, open: true, status: s("shelter_status") ?? "OPEN",
                                             capacity: (a["evacuation_capacity"] as? NSNumber)?.intValue, ada: s("ada_compliant"), wheelchair: s("wheelchair_accessible"),
                                             pets: s("pet_accommodations_code"), generator: nil, fp100: nil, fp500: nil, surge: nil,
                                             org: s("org_name") ?? "", region: ""))
            }
        }
        for i in file.shelters.indices { file.shelters[i].open = openIds.contains(file.shelters[i].id) }
        file.open_now = openIds.count
        file.fetched = ISO8601DateFormatter().string(from: Date())
        file.source = "FEMA ESF#6 Shelter System, open shelters layer (live)"
        flog.notice("[Flood] shelters live: \(openIds.count) open in NJ/PA demo areas (\(fs.count) features) in \(When.ms(since: t0)) ms")
        return file
    }

    // MARK: National flood layers (NOAA eventdriven map services)

    nonisolated static func fetchNational() async -> NationalFile? {
        let t0 = Date()
        let base = "https://mapservices.weather.noaa.gov/eventdriven/rest/services"
        func features(_ url: String, _ q: [String: String]) async -> [[String: Any]]? {
            for attempt in 0..<2 {
                if let f = json(await get(url, q, timeout: 20))?["features"] as? [[String: Any]] {
                    flog.notice("[Flood] national fetch \(url.components(separatedBy: "/services/").last ?? url, privacy: .public) http=200 features=\(f.count) attempt=\(attempt + 1)")
                    if !f.isEmpty || attempt == 1 { return f }
                }
                try? await Task.sleep(for: .seconds(2))   // the service sometimes answers empty mid-update
            }
            return nil
        }
        async let w = features("\(base)/WWA/watch_warn_adv/MapServer/1/query", [
            "where": "phenom in ('FL','FA','FF','CF','LS') and sig in ('W','A','Y')", "outFields": "prod_type,phenom,sig,wfo,ends,expiration,issuance",
            "returnGeometry": "true", "outSR": "4326", "maxAllowableOffset": "0.01", "geometryPrecision": "3", "f": "json"])
        async let g = features("\(base)/water/riv_gauges/MapServer/0/query", [
            "where": "status in ('action','minor','moderate','major')", "outFields": "gaugelid,status,location,waterbody,state,obstime,observed,units,flood,moderate,major",
            "returnGeometry": "true", "outSR": "4326", "f": "json"])
        guard let wf = await w, let gf = await g else { return nil }
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? Double(v as? String ?? "") }
        let alerts: [NatAlert] = wf.compactMap { f in
            guard let a = f["attributes"] as? [String: Any], let rings = (f["geometry"] as? [String: Any])?["rings"] as? [[[Double]]] else { return nil }
            return NatAlert(event: a["prod_type"] as? String ?? "", sig: a["sig"] as? String ?? "", wfo: a["wfo"] as? String,
                            ends: (a["ends"] as? String) ?? (a["expiration"] as? String), issued: a["issuance"] as? String, rings: rings.filter { $0.count >= 4 })
        }
        let gauges: [NatGauge] = gf.compactMap { f in
            guard let a = f["attributes"] as? [String: Any], let geo = f["geometry"] as? [String: Any], let x = num(geo["x"]), let y = num(geo["y"]) else { return nil }
            let name = "\(a["waterbody"] as? String ?? "") at \(a["location"] as? String ?? "")"
            return NatGauge(lid: a["gaugelid"] as? String ?? "", status: a["status"] as? String ?? "", name: name, state: a["state"] as? String,
                            obstime: a["obstime"] as? String, observed: num(a["observed"]), units: a["units"] as? String,
                            flood: num(a["flood"]), moderate: num(a["moderate"]), major: num(a["major"]), lat: y, lon: x)
        }
        flog.notice("[Flood] national live: \(alerts.count) flood alert polygons, \(gauges.count) gauges at action+ in \(When.ms(since: t0)) ms")
        return NationalFile(fetched: ISO8601DateFormatter().string(from: Date()), source: "NOAA NWS eventdriven map services (live)", alerts: alerts, gauges: gauges)
    }

    // MARK: USGS EPQS ground elevation (1 m lidar point query), cached per spot

    static func fetchGround(_ s: Store, _ p: Pt) {
        let key = groundKey(p)
        guard !groundInFlight.contains(key) else { return }
        groundInFlight.insert(key)
        Task {
            let t0 = Date()
            let d = json(await get("https://epqs.nationalmap.gov/v1/json", ["x": String(format: "%.6f", p.x), "y": String(format: "%.6f", p.y), "units": "Feet", "wkid": "4326"], timeout: 15))
            groundInFlight.remove(key)
            let v = (d?["value"] as? NSNumber)?.doubleValue ?? Double(d?["value"] as? String ?? "")
            guard let v, v > -1000 else { flog.error("[Flood] epqs no value for \(Priv.open ? key : "(not logged)", privacy: .public)"); return }
            s.liveGround[key] = GroundElev(ft: v, source: "USGS 1 m lidar (EPQS, looked up online)", live: true, fetched: Date(), note: "point value from the 1 m 3DEP model")
            CloudStore.shared.pinGround(near: p, ft: v)
            save("ground", s.liveGround.compactMapValues { $0.live ? $0.ft : nil }, Date())
            flog.notice("[Flood] epqs ground \(Priv.open ? key : "(not logged)", privacy: .public) = \(v, format: .fixed(precision: 1)) ft in \(When.ms(since: t0)) ms")
            s.refreshReport(reason: "epqs", force: true)
        }
    }
}
