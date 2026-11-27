import SwiftUI
import MapKit

extension Color {
    static let card = Color(white: 0.11)
    static let warn = Color(red: 1, green: 0.27, blue: 0.23)
}

struct ContentView: View {
    @State private var store = Store.shared
    @State private var tab = 0
    @State private var picking = false

    var body: some View {
        VStack(spacing: 0) {
            StatusBanner(store: store)
            TabView(selection: $tab) {
                Tab("Here", systemImage: "figure.stand", value: 0) { HereView(store: store, picking: $picking) }
                Tab("Map", systemImage: "map.fill", value: 1) { MapScreen(store: store, picking: $picking) }
                Tab("Ask", systemImage: "bubble.left.and.text.bubble.right.fill", value: 2) { AskPlaceholder() }
                Tab("Info", systemImage: "info.circle.fill", value: 3) { InfoView(store: store) }
            }
        }
        .background(Color.black)
        .sheet(isPresented: $picking) { PlacePicker(store: store) }
        .task { store.start() }
        .onChange(of: tab) { _, t in log.notice("[Flood] tab \(["here", "map", "ask", "info"][t], privacy: .public)") }
    }
}

struct AskPlaceholder: View {
    var body: some View { Text("Assistant arrives in stage (d).").font(.title3).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
}

// MARK: - OFFLINE / ONLINE banner with data ages

struct StatusBanner: View {
    let store: Store
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            HStack(spacing: 10) {
                Image(systemName: store.online ? "wifi" : "wifi.slash").font(.headline.weight(.bold))
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.online ? "ONLINE" : "OFFLINE").font(.headline.weight(.heavy))
                    Text(subtitle(ctx.date)).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                }
                Spacer()
                if store.isSimulated { Text("SIMULATED\nLOCATION").font(.caption2.weight(.heavy)).multilineTextAlignment(.trailing) }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .foregroundStyle(store.online ? Color.white : Color.black)
            .background(store.online ? Color(white: 0.16) : Color.yellow)
        }
    }
    func subtitle(_ now: Date) -> String {
        guard let d = store.feedsAsOf else { return "No live data yet" }
        let src = store.online ? "Data" : "Working from data saved on this phone"
        return "\(src) · as of \(When.short(d)) (\(When.age(d, now: now)))"
    }
}

// MARK: - Here: am I in a flood zone?

struct HereView: View {
    let store: Store
    @Binding var picking: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PlaceButton(store: store, picking: $picking)
                if let r = store.report {
                    ZoneCard(report: r)
                    ForEach(store.alertsHere) { AlertCard(alert: $0) }
                    WaterPlaceholder(report: r, store: store)
                    if let s = store.nearestShelters(1).first { ShelterRow(shelter: s.0, meters: s.1, from: r.point) }
                } else {
                    Text(store.gpsDenied ? "Location is off. Pick a place to check, or turn on Location in Settings." : "Finding your location…")
                        .font(.title3).padding().frame(maxWidth: .infinity, alignment: .leading).background(Color.card, in: .rect(cornerRadius: 16))
                }
                Text(Flood.disclaimer).font(.footnote).foregroundStyle(.secondary)
            }
            .padding(16)
        }
        .background(Color.black)
    }
}

struct PlaceButton: View {
    let store: Store
    @Binding var picking: Bool
    var body: some View {
        Button { picking = true } label: {
            HStack {
                Image(systemName: store.isSimulated ? "mappin.circle.fill" : "location.fill").font(.title2)
                VStack(alignment: .leading) {
                    Text(store.spotLabel).font(.title3.weight(.bold)).lineLimit(1)
                    Text(store.currentRegion?.name ?? (store.point == nil ? "Tap to choose a place" : "Outside the offline pack areas")).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Text("Change").font(.headline).padding(.horizontal, 14).padding(.vertical, 10).background(Color.blue, in: .capsule)
            }
            .padding(14).background(Color.card, in: .rect(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }
}

struct ZoneCard: View {
    let report: FloodReport
    var body: some View {
        let risk = report.risk
        let color = risk.map { Color(uiColor: Palette.risk($0)) } ?? .gray
        VStack(alignment: .leading, spacing: 10) {
            Text(risk == nil ? (report.region == nil ? "NO OFFLINE DATA HERE" : "NO FEMA ZONE") : risk!.title)
                .font(.system(size: 34, weight: .heavy)).foregroundStyle(color).minimumScaleFactor(0.6).lineLimit(2)
            if let z = report.zone {
                Text("FEMA flood zone \(z.zone)").font(.title2.weight(.bold))
            }
            Text(Flood.zoneMeaning(report.zone)).font(.title3)
            if let g = report.ground {
                Label("Ground \(String(format: "%.1f", g.ft)) ft above sea level (NAVD88)", systemImage: "mountain.2.fill").font(.headline)
                Text("\(g.source); \(g.note)").font(.footnote).foregroundStyle(.secondary)
            }
            if let b = report.bfe {
                Label("100-year flood level \(String(format: "%.1f", b.ft)) ft", systemImage: "water.waves").font(.headline)
                Text(b.method).font(.footnote).foregroundStyle(.secondary)
            }
            Text("Source: \(report.zonesSource) · fetched \(report.zonesFetched.map(When.short) ?? "?") · map data, not live")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.card, in: .rect(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(color, lineWidth: 3))
    }
}

struct WaterPlaceholder: View {
    let report: FloodReport
    let store: Store
    var body: some View {
        if let s = report.scenario(.base), let d = s.depthFt {
            VStack(alignment: .leading, spacing: 6) {
                Text("In a 100-year flood").font(.headline).foregroundStyle(.secondary)
                Text(Depth.phrase(d)).font(.system(size: 30, weight: .heavy))
                Text(s.method).font(.footnote).foregroundStyle(.secondary)
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading).background(Color.card, in: .rect(cornerRadius: 18))
        }
    }
}

struct AlertCard: View {
    let alert: NWSAlert
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(alert.event.uppercased(), systemImage: "exclamationmark.triangle.fill").font(.title3.weight(.heavy))
            if let e = alert.endDate { Text("Until \(When.short(e)) · \(alert.sender)").font(.subheadline.weight(.semibold)) }
            Text(alert.area).font(.subheadline).lineLimit(open ? nil : 2)
            if open {
                Text(alert.description).font(.body)
                if !alert.instruction.isEmpty { Text(alert.instruction).font(.body.weight(.semibold)) }
            }
            Text(open ? "Show less" : "Read the full alert").font(.subheadline.weight(.bold)).underline()
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.white).background(Color.warn.opacity(0.85), in: .rect(cornerRadius: 16))
        .onTapGesture { open.toggle() }
    }
}

struct ShelterRow: View {
    let shelter: Shelter
    let meters: Double
    let from: Pt
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "house.fill").foregroundStyle(shelter.open ? .green : .gray)
                Text(shelter.open ? "OPEN SHELTER" : "DESIGNATED SHELTER · NOT REPORTED OPEN").font(.caption.weight(.heavy)).foregroundStyle(shelter.open ? .green : .secondary)
            }
            Text(shelter.title).font(.title3.weight(.bold))
            Text("\(Geo.miles(meters)) \(Geo.bearing(from: from, to: Pt(x: shelter.lon, y: shelter.lat))) · \(shelter.addressLine)").font(.subheadline)
            if shelter.inFloodplain { Label("FEMA lists this site in a flood or surge area", systemImage: "exclamationmark.triangle.fill").font(.subheadline.weight(.semibold)).foregroundStyle(.orange) }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading).background(Color.card, in: .rect(cornerRadius: 16))
    }
}

// MARK: - Place picker (GPS or demo presets)

struct PlacePicker: View {
    let store: Store
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { store.spot = .gps; dismiss() } label: {
                        Label(store.gpsDenied ? "My location (Location is off)" : "My location (GPS)", systemImage: "location.fill").font(.title3.weight(.semibold))
                    }
                }
                Section("Demo places (simulated location)") {
                    ForEach(store.presets) { p in
                        Button { store.spot = .preset(p); dismiss() } label: {
                            HStack {
                                Label(p.name, systemImage: "mappin.circle.fill").font(.title3)
                                Spacer()
                                if case .preset(let cur) = store.spot, cur.id == p.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
                Section { Text("Tip: long-press anywhere on the Map to check that spot.").font(.callout).foregroundStyle(.secondary) }
            }
            .navigationTitle("Check a place")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

// MARK: - Map tab

struct MapScreen: View {
    let store: Store
    @Binding var picking: Bool
    @AppStorage("baseMode") private var baseRaw = BaseMode.auto.rawValue
    @State private var recenter = 0
    @State private var gauge: Gauge?
    @State private var shelter: Shelter?

    var base: BaseMode { BaseMode(rawValue: baseRaw) ?? .auto }
    var outline: Bool { base == .outline || (base == .auto && !store.online) }

    var body: some View {
        let reg = store.currentRegion
        let data = reg.flatMap { store.regionData[$0.id] }
        let lids = reg.flatMap { store.gauges?.value.regions[$0.id] } ?? []
        let gs = lids.compactMap { store.gauges?.value.gauges[$0] }
        let sh = (store.shelters?.value.shelters ?? []).filter { s in reg.map { $0.contains(lon: s.lon, lat: s.lat, pad: 0.05) } ?? false }
        ZStack(alignment: .top) {
            FloodMapView(data: data, showOutline: outline, spot: store.report?.coord, simulated: store.isSimulated, gauges: gs, shelters: sh,
                         recenterToken: recenter,
                         onLongPress: { c in store.spot = .pinned(c) },
                         onSelectGauge: { gauge = $0 }, onSelectShelter: { shelter = $0 })
                .ignoresSafeArea(edges: .horizontal)
            VStack(spacing: 8) {
                HStack {
                    Legend()
                    Spacer()
                    VStack(spacing: 8) {
                        Menu {
                            Picker("Base map", selection: $baseRaw) { ForEach(BaseMode.allCases) { Text($0.label).tag($0.rawValue) } }
                        } label: { Image(systemName: "square.3.layers.3d").font(.title2).padding(12).background(.ultraThinMaterial, in: .circle) }
                        Button { recenter += 1 } label: { Image(systemName: "scope").font(.title2).padding(12).background(.ultraThinMaterial, in: .circle) }
                        Button { picking = true } label: { Image(systemName: "mappin.and.ellipse").font(.title2).padding(12).background(.ultraThinMaterial, in: .circle) }
                    }
                }
                if let r = reg, store.loading.contains(r.id) { ProgressView("Loading \(r.name) flood zones…").padding(10).background(.ultraThinMaterial, in: .capsule) }
                if reg == nil { Text("No offline flood map here. Pick a demo place.").font(.headline).padding(10).background(.ultraThinMaterial, in: .capsule) }
            }
            .padding(12)
        }
        .overlay(alignment: .bottom) {
            if let r = store.report {
                HStack {
                    Circle().fill(r.risk.map { Color(uiColor: Palette.risk($0)) } ?? .gray).frame(width: 18, height: 18)
                    Text(r.zone.map { "Zone \($0.zone) · \($0.risk.title)" } ?? "No FEMA zone").font(.headline)
                    Spacer()
                    Text(outline ? "Offline base" : "Apple map").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                }
                .padding(12).background(.ultraThinMaterial, in: .rect(cornerRadius: 14)).padding(12)
            }
        }
        .sheet(item: $gauge) { GaugeSheet(gauge: $0) }
        .sheet(item: $shelter) { s in ShelterSheet(shelter: s, from: store.point) }
    }
}

struct Legend: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            row(.high_coastal, "VE coastal waves")
            row(.high, "A / AE high risk")
            row(.floodway, "Floodway")
            row(.moderate, "0.2% (500-yr)")
        }
        .font(.caption.weight(.semibold)).padding(8).background(.ultraThinMaterial, in: .rect(cornerRadius: 10))
    }
    func row(_ r: Risk, _ t: String) -> some View {
        HStack(spacing: 6) { RoundedRectangle(cornerRadius: 3).fill(Color(uiColor: Palette.risk(r)).opacity(0.8)).frame(width: 16, height: 12); Text(t) }
    }
}

struct GaugeSheet: View {
    let gauge: Gauge
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(gauge.worst.label).font(.title2.weight(.heavy)).foregroundStyle(Color(uiColor: Palette.category(gauge.worst)))
                    if let o = gauge.latest { Text("Now \(String(format: "%.2f", o.v)) ft · \(o.date.map { "\(When.short($0)) (\(When.age($0)))" } ?? o.t)").font(.title3) }
                    if let c = gauge.crest() { Text("Forecast crest \(String(format: "%.1f", c.v)) ft · \(c.date.map(When.short) ?? c.t)").font(.title3) }
                }
                Section("Flood stages (ft)") {
                    let c = gauge.categories
                    ForEach([("Action", c.action), ("Minor", c.minor), ("Moderate", c.moderate), ("Major", c.major)], id: \.0) { n, v in
                        HStack { Text(n); Spacer(); Text(v.map { String(format: "%.1f", $0) } ?? "not set") }
                    }
                }
                if !gauge.impacts.isEmpty {
                    Section("What happens at each level (NWS)") {
                        ForEach(gauge.impacts, id: \.self) { i in VStack(alignment: .leading) { Text("\(String(format: "%.1f", i.stage)) ft").font(.headline); Text(i.text).font(.callout) } }
                    }
                }
                if !gauge.crests.isEmpty {
                    Section("Historic crests") { ForEach(gauge.crests, id: \.self) { c in HStack { Text(String(c.time.prefix(10))); Spacer(); Text(String(format: "%.2f ft", c.stage)) } } }
                }
                Section { Text("NOAA National Water Prediction Service, gauge \(gauge.lid). Datum: \(gauge.datum_method.isEmpty ? "not tied to NAVD88" : gauge.datum_method).").font(.footnote) }
            }
            .navigationTitle(gauge.name)
        }
    }
}

struct ShelterSheet: View {
    let shelter: Shelter
    let from: Pt?
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(shelter.open ? "OPEN (FEMA shelter system)" : "Designated shelter facility. Not reported open.").font(.title3.weight(.heavy)).foregroundStyle(shelter.open ? .green : .secondary)
                    Text(shelter.addressLine).font(.title3)
                    if let f = from { Text("\(Geo.miles(Geo.dist(f, Pt(x: shelter.lon, y: shelter.lat)))) \(Geo.bearing(from: f, to: Pt(x: shelter.lon, y: shelter.lat)))") }
                }
                Section("Facility") {
                    if let c = shelter.capacity, c > 0 { HStack { Text("Evacuation capacity"); Spacer(); Text("\(c)") } }
                    HStack { Text("Wheelchair accessible"); Spacer(); Text(yn(shelter.wheelchair)) }
                    HStack { Text("Generator"); Spacer(); Text(yn(shelter.generator)) }
                    HStack { Text("In 100-year floodplain"); Spacer(); Text(yn(shelter.fp100)) }
                    HStack { Text("In storm-surge area"); Spacer(); Text(yn(shelter.surge)) }
                    if !shelter.org.isEmpty { HStack { Text("Operator"); Spacer(); Text(shelter.org.capitalized) } }
                }
                Section { Text("Source: FEMA ESF#6 Shelter System (formerly NSS). A designated shelter is a building on the list; only shelters FEMA reports OPEN are taking people. Check local news or call 211 before you go.").font(.footnote) }
            }
            .navigationTitle(shelter.title)
        }
    }
    func yn(_ s: String?) -> String {
        switch (s ?? "").trimmingCharacters(in: .whitespaces).uppercased() { case "YES": "Yes"; case "NO": "No"; default: "Unknown" }
    }
}

// MARK: - Info: data sources and ages

struct InfoView: View {
    let store: Store
    var body: some View {
        NavigationStack {
            List {
                Section("Data on this phone") {
                    ForEach(store.ages) { a in
                        VStack(alignment: .leading) {
                            Text(a.what).font(.headline)
                            Text("\(a.date.map { "\(When.short($0)) (\(When.age($0)))" } ?? "unknown") · \(a.origin)").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    if let m = store.manifest { Text("Offline pack: \(m.files.count) files, \(String(format: "%.1f", m.total_mb)) MB, \(m.regions.map(\.name).joined(separator: ", "))").font(.footnote) }
                }
                if let g = store.guidance {
                    Section("Flood safety") {
                        ForEach(g.now + g.facts, id: \.self) { Text($0).font(.body) }
                        Text(g.source).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Sources") {
                    Text("Flood zones + BFE: FEMA National Flood Hazard Layer").font(.callout)
                    Text("Ground: USGS 3D Elevation Program (EPQS when online)").font(.callout)
                    Text("Alerts: NWS api.weather.gov · Gauges: NOAA NWPS · Tides: NOAA CO-OPS").font(.callout)
                    Text("Shelters: FEMA ESF#6 Shelter System · Base map: US Census TIGERweb").font(.callout)
                }
            }
            .navigationTitle("Info")
        }
    }
}
