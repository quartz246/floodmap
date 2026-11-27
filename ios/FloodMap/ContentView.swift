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
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(spacing: 0) {
            StatusBanner(store: store)
            if let b = Watcher.shared.banner {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.title2)
                    Text(b).font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                    Button { Watcher.shared.dismissBanner() } label: { Image(systemName: "xmark.circle.fill").font(.title2) }
                }
                .padding(12).foregroundStyle(.white).background(Color.warn)
            }
            TabView(selection: $tab) {
                Tab("Here", systemImage: "figure.stand", value: 0) { HereView(store: store, picking: $picking, goMap: { tab = 1 }) }
                Tab("Map", systemImage: "map.fill", value: 1) { MapScreen(store: store, picking: $picking) }
                Tab("Ask", systemImage: "bubble.left.and.text.bubble.right.fill", value: 2) { AskView(store: store) }
                Tab("Live", systemImage: "dot.radiowaves.left.and.right", value: 3) { LiveView(store: store) }
            }
        }
        .background(Color.black)
        .overlay(alignment: .top) { DemoOverlay(online: store.online).padding(.top, store.online ? 52 : 70) }
        .sheet(isPresented: $picking) { PlacePicker(store: store) }
        .sheet(isPresented: Binding(get: { DemoPrompt.shared.showSaved }, set: { DemoPrompt.shared.showSaved = $0 })) { SavedOfflineView(store: store) }
        .task {
            store.start()
            await Demo.run(store: store, tab: { tab = $0 })
        }
        .onChange(of: tab) { _, t in flog.notice("[Flood] tab \(["here", "map", "ask", "live"][t], privacy: .public)") }
        .onChange(of: phase) { _, p in
            if p == .active, store.online { Live.refreshAll(store, reason: "foreground") }
            if p == .active { Task { await Watcher.shared.check(reason: "foreground") } }
        }
        .task {
            // Keep live data fresh while the app is open and online: every 10 minutes.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(600))
                if store.online { Live.refreshAll(store, reason: "timer") }
            }
        }
    }
}


// MARK: - Recorded-take overlays (FLOOD_DEMO_*): small strip, "Airplane Mode" tag, caption card. Never block touches.

struct DemoOverlay: View {
    let online: Bool
    var body: some View {
        let d = DemoPrompt.shared
        VStack(spacing: 6) {
            if let cue = d.text {
                Text(cue).font(.title3.bold()).multilineTextAlignment(.center).foregroundStyle(.black)
                    .padding(12).frame(maxWidth: .infinity).background(Color.yellow)
            }
            if let s = d.strip {
                Text(s).font(.subheadline.weight(.bold)).foregroundStyle(.black).lineLimit(1).minimumScaleFactor(0.8)
                    .padding(.horizontal, 12).padding(.vertical, 5).background(Color.yellow, in: .capsule)
            }
            if d.offlineTag && !online {
                Label("Airplane Mode · no network", systemImage: "airplane").font(.caption.weight(.bold)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4).background(.black.opacity(0.7), in: .capsule)
            }
            if let c = d.caption {
                Text(c).font(.headline).multilineTextAlignment(.center).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.black.opacity(0.72), in: .rect(cornerRadius: 14))
                    .padding(.horizontal, 70)   // clear of the map's side buttons
            }
        }
        .allowsHitTesting(false)
    }
}

/// "Nov 27, 2026 · live data as of 2:19 PM ET" on the map (offline: "saved data as of").
struct MapDateTag: View {
    let store: Store
    nonisolated static let et = TimeZone(identifier: "America/New_York") ?? .current
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            Text(Self.text(now: ctx.date, asOf: store.feedsAsOf, online: store.online))
                .font(.caption.weight(.semibold)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.8)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(.black.opacity(0.55), in: .capsule)
        }
        .allowsHitTesting(false)
    }
    static func text(now: Date, asOf: Date?, online: Bool) -> String {
        let day = DateFormatter(), time = DateFormatter()
        for f in [day, time] { f.timeZone = et; f.locale = Locale(identifier: "en_US_POSIX") }
        day.dateFormat = "MMM d, yyyy"; time.dateFormat = "h:mm a"
        let today = day.string(from: now)
        guard let a = asOf else { return "\(today) · no live data yet" }
        let when = day.string(from: a) == today ? time.string(from: a) : "\(day.string(from: a)) \(time.string(from: a))"
        return "\(today) · \(online ? "live" : "saved") data as of \(when) ET"
    }
}

// MARK: - OFFLINE / ONLINE banner with data ages

struct StatusBanner: View {
    let store: Store
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            HStack(spacing: 10) {
                Image(systemName: store.online ? "wifi" : "wifi.slash").font(.headline.weight(.bold))
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.online ? "ONLINE" : "OFFLINE").font(store.online ? .headline.weight(.heavy) : .title2.weight(.black))
                    Text(subtitle(ctx.date)).font(store.online ? .caption.weight(.semibold) : .subheadline.weight(.bold)).lineLimit(2).minimumScaleFactor(0.7)
                }
                Spacer()
                if store.isSimulated { Text("SIMULATED\nLOCATION").font(.caption2.weight(.heavy)).multilineTextAlignment(.trailing) }
            }
            .padding(.horizontal, 16).padding(.vertical, store.online ? 8 : 12)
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
    var goMap: () -> Void = {}
    @State private var scrolled = false
    @State private var zoneOpen = false

    var body: some View {
        ScrollViewReader { sv in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    PlaceButton(store: store, picking: $picking)
                    if let r = store.report {
                        // 1. the answer: how deep, on a person
                        DepthHero(report: r, kind: Binding(get: { store.scenario }, set: { store.scenario = $0 })).id("person")
                        if store.locationOff { LocationChip(store: store) }
                        // 2. zone + alerts + data age, short; details one tap away (the action is the sticky bar below)
                        ForEach(store.alertsHere) { AlertCard(alert: $0) }
                        Button { zoneOpen.toggle() } label: {
                            HStack {
                                Circle().fill(r.risk.map { Color(uiColor: Palette.risk($0)) } ?? .gray).frame(width: 18, height: 18)
                                Text(r.zone.map { "Zone \($0.zone) · \($0.risk.title.lowercased())" } ?? "No FEMA zone data").font(.title3.weight(.bold))
                                Spacer()
                                Image(systemName: zoneOpen ? "chevron.up" : "chevron.down")
                            }
                            .frame(minHeight: 52).padding(.horizontal, 14).background(Color.card, in: .rect(cornerRadius: 14)).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if zoneOpen { ZoneCard(report: r) }
                        if let d = store.feedsAsOf {
                            Text("Data as of \(When.short(d)) (\(When.age(d)))\(store.online ? "" : " · saved on this phone")").font(.subheadline).foregroundStyle(.secondary)
                        }
                        if let p = store.point, !CloudStore.shared.places.contains(where: { Geo.dist($0.point, p) < 30 }) {
                            SecondButton(title: "Save this place", icon: "star") { CloudStore.shared.save(name: store.spotLabel, at: p) }
                        }
                    } else if store.locationOff {
                        LocationChip(store: store)
                    } else {
                        Text("Finding your location…")
                            .font(.title3).padding().frame(maxWidth: .infinity, alignment: .leading).background(Color.card, in: .rect(cornerRadius: 16))
                    }
                    Text(Flood.disclaimer).font(.footnote).foregroundStyle(.secondary)
                }
                .padding(16)
            }
            .background(Color.black)
            // "Get me to safety" always fully visible above the tab bar
            .safeAreaInset(edge: .bottom) {
                if store.report != nil {
                    SafetyActions(store: store, afterRoute: goMap)
                        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 6)
                        .background(.bar)
                }
            }
            .onChange(of: store.report?.label) { _, _ in scrollIfAsked(sv) }
            .onAppear { scrollIfAsked(sv) }
        }
    }

    private func scrollIfAsked(_ sv: ScrollViewProxy) {
        guard Demo.scrollPerson, !scrolled, store.report != nil else { return }
        scrolled = true
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            withAnimation { sv.scrollTo("person", anchor: .top) }
            flog.notice("[Flood] demo scrolled to water-vs-person")
        }
    }
}

/// One-line location notice: tap to allow / open Settings (demo places keep working).
struct LocationChip: View {
    let store: Store
    var body: some View {
        Button {
            if store.locationAsked, let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            else { store.requestLocation() }
        } label: {
            Label(store.locationAsked ? "Location is off · tap to turn on in Settings" : "Use my location", systemImage: "location.slash")
                .font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(.horizontal, 12)
                .background(Color.card, in: .capsule).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

/// Shown when the app may not use GPS: one big button that fixes it, demo places still work.
struct LocationCard: View {
    let store: Store
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(store.locationAsked ? "Location is off for Flood Map" : "Flood Map can use your location", systemImage: "location.slash.fill").font(.title3.weight(.bold))
            Text("Your location stays on this iPhone. Demo places below keep working either way.").font(.subheadline).foregroundStyle(.secondary)
            Button {
                if store.locationAsked, let u = URL(string: UIApplication.openSettingsURLString) {
                    flog.notice("[Flood] location: opening Settings")
                    UIApplication.shared.open(u)
                } else { store.requestLocation() }
            } label: {
                Label(store.locationAsked ? "Use my location (open Settings)" : "Use my location", systemImage: "location.fill")
                    .font(.title3.weight(.bold)).frame(maxWidth: .infinity).padding(14)
                    .background(Color.blue, in: .rect(cornerRadius: 14)).foregroundStyle(.white)
            }
        }
        .padding(14).background(Color.card, in: .rect(cornerRadius: 16))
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
                if let was = g.updatedFrom {
                    Label("Updated online: 1 m lidar replaced the offline grid (\(String(format: "%.1f", was)) ft)", systemImage: "arrow.triangle.2.circlepath").font(.footnote.weight(.semibold)).foregroundStyle(.yellow)
                }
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
            Text("\(Geo.miles(meters)) away (straight line) \(Geo.bearing(from: from, to: Pt(x: shelter.lon, y: shelter.lat))) · \(shelter.addressLine)").font(.subheadline)
            if let w = shelter.zoneWarning { Label(w, systemImage: "exclamationmark.triangle.fill").font(.subheadline.weight(.semibold)).foregroundStyle(.orange) }
            if let o = shelter.orgName { Text(o).font(.caption).foregroundStyle(.secondary) }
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
                    Button {
                        if store.locationOff, store.locationAsked, let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                        else { store.requestLocation() }
                        dismiss()
                    } label: {
                        Label(store.locationOff ? "Use my location (turn on in Settings)" : "My location (GPS)", systemImage: "location.fill").font(.title3.weight(.semibold))
                    }
                }
                if !CloudStore.shared.places.isEmpty {
                    Section("Saved places") {
                        ForEach(CloudStore.shared.places) { sp in
                            Button {
                                store.pinName = sp.name; store.spot = .pinned(.init(latitude: sp.lat, longitude: sp.lon)); dismiss()
                            } label: { Label(sp.name, systemImage: "star.fill").font(.title3) }
                            .swipeActions { Button("Remove", role: .destructive) { CloudStore.shared.remove(sp) } }
                        }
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

// MARK: - Map tab: whole USA, zoom to street

struct MapScreen: View {
    let store: Store
    @Binding var picking: Bool
    @AppStorage("baseMode") private var baseRaw = BaseMode.auto.rawValue
    @AppStorage("zoneMode") private var zoneRaw = ZoneMode.auto.rawValue
    @AppStorage("mapEngine") private var engine = Demo.osmMap ? "osm" : "apple"
    @State private var recenter = 0
    @State private var zoom = 3.0
    @State private var gauge: Gauge?
    @State private var shelter: Shelter?
    @State private var directions = false
    @State private var roads: RoadGraph?

    var base: BaseMode { BaseMode(rawValue: baseRaw) ?? .auto }
    var zoneMode: ZoneMode { ZoneMode(rawValue: zoneRaw) ?? .auto }
    var outline: Bool { base == .outline || (base == .auto && !store.online) }
    /// FEMA raster only when asked, or online where no saved county pack covers the spot (pack polygons
    /// carry the hatch style; the raster's own colours are FEMA's).
    var fema: Bool {
        if zoneMode == .fema { return true }
        if zoneMode == .pack { return false }
        let covered = store.point.map { p in store.regions.contains { $0.contains(lon: p.x, lat: p.y) } } ?? false
        return store.online && !covered
    }

    /// "Hoboken NJ … · Zone AE · as of 8:41"
    var statusText: String {
        let place = store.spotLabel.components(separatedBy: ":").first ?? store.spotLabel
        let zone = store.report?.zone.map { "Zone \($0.zone)" } ?? "No zone data"
        let age = store.feedsAsOf.map { "as of \(When.short($0))" } ?? "no live data"
        return "\(place) · \(zone) · \(age)"
    }

    var body: some View {
        let loaded = store.regions.compactMap { store.regionData[$0.id] }
        let gs = (store.gauges?.value.gauges.values).map { Array($0) } ?? []
        let sh = store.shelters?.value.shelters ?? []
        ZStack(alignment: .top) {
            if engine == "osm" {
                MapLibreFloodMap(regions: loaded, femaTiles: fema, national: store.national?.value, spot: store.report?.coord,
                                 gauges: gs, shelters: sh, route: Router.shared.current, recenterToken: recenter, inund: Router.shared.inundStates(),
                                 hiddenLayers: LayerPrefs.shared.hidden, zoom: Demo.zoom,
                                 onLongPress: { c in store.pinName = nil; store.spot = .pinned(c) },
                                 onSelectGauge: { gauge = $0 }, onSelectShelter: { shelter = $0 },
                                 onZoom: { z in if abs(z - zoom) > 0.25 { zoom = z } })
                    .ignoresSafeArea(edges: .horizontal)
                    .overlay(alignment: .bottomLeading) {
                        Text(Basemap.attribution).font(.caption2.weight(.semibold)).padding(6)
                            .background(.ultraThinMaterial, in: .rect(cornerRadius: 6)).padding(.leading, 8).padding(.bottom, 200)
                    }
            } else {
            FloodMapView(regions: loaded, showOutline: outline, femaTiles: fema, states: store.states, national: store.national?.value,
                         spot: store.report?.coord, simulated: store.isSimulated, gauges: gs, shelters: sh, recenterToken: recenter,
                         route: Router.shared.current, roads: roads,
                         onLongPress: { c in store.pinName = nil; store.spot = .pinned(c) },
                         onSelectGauge: { gauge = $0 }, onSelectShelter: { shelter = $0 },
                         onZoom: { z in if abs(z - zoom) > 0.25 { zoom = z } })
                .ignoresSafeArea(edges: .horizontal)
            }
            VStack(spacing: 8) {
                HStack(alignment: .top) {
                    LegendChip(fema: fema)
                    Spacer()
                    VStack(spacing: 8) {
                        Menu {
                            Picker("Flood zones", selection: $zoneRaw) { ForEach(ZoneMode.allCases) { Text($0.label).tag($0.rawValue) } }
                            Picker("Base map", selection: $baseRaw) { ForEach(BaseMode.allCases) { Text($0.label).tag($0.rawValue) } }
                            Menu("Show / hide layers") {
                                Button("Show all") { LayerPrefs.shared.showAll() }
                                ForEach(LayerPrefs.all, id: \.id) { l in
                                    Button { LayerPrefs.shared.toggle(l.id) } label: {
                                        Label(l.label, systemImage: LayerPrefs.shared.isOn(l.id) ? "eye" : "eye.slash")
                                    }
                                }
                            }
                            Picker("Map engine", selection: $engine) {
                                Text("Apple Maps (current)").tag("apple")
                                Text("OpenStreetMap (MapLibre)").tag("osm")
                            }
                            Button { picking = true } label: { Label("Change place", systemImage: "mappin.and.ellipse") }
                            Button { directions = true } label: { Label("Directions", systemImage: "arrow.triangle.turn.up.right.diamond") }
                        } label: { Image(systemName: "square.3.layers.3d").font(.title2).frame(width: 56, height: 56).background(.ultraThinMaterial, in: .circle) }
                        .accessibilityLabel("Layers and options")
                        Button { recenter += 1 } label: { Image(systemName: "location.fill").font(.title2).frame(width: 56, height: 56).background(.ultraThinMaterial, in: .circle) }
                        .accessibilityLabel("Locate me")
                    }
                }
                if fema && zoom < 10.5 && Router.shared.current == nil && !TileStats.shared.recentlyDrawn {
                    Text("Zoom in to a city to see FEMA flood zones").font(.headline).padding(10).background(.ultraThinMaterial, in: .capsule)
                } else if !fema && zoom < 9 && Router.shared.current == nil {
                    Text("Saved flood zones: Philadelphia, Hoboken, Ocean City, Manville. Zoom in.").font(.headline).multilineTextAlignment(.center).padding(10).background(.ultraThinMaterial, in: .rect(cornerRadius: 14))
                }
                if !store.loading.isEmpty { ProgressView("Loading saved flood zones…").padding(10).background(.ultraThinMaterial, in: .capsule) }
            }
            .padding(12)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                if let r = Router.shared.current { RouteCard(route: r, online: store.online, steps: { directions = true }) }
                else if store.report != nil { SafetyActions(store: store) }
                HStack { MapDateTag(store: store); Spacer() }
                StatusLine(text: statusText) {
                    MapFooter(store: store, fema: fema, outline: outline, osm: engine == "osm", zoom: zoom)
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 6)
        }
        .onAppear { store.loadAllRegions() }
        .task { roads = await Router.shared.graphForMap() }
        .sheet(item: $gauge) { GaugeSheet(gauge: $0) }
        .sheet(item: $shelter) { s in ShelterSheet(shelter: s, from: store.point) }
        .sheet(isPresented: $directions) { RouteSheet(store: store) }
    }
}

struct MapFooter: View {
    let store: Store
    let fema: Bool
    let outline: Bool
    var osm = false
    var zoom: Double = 14
    var zonesLine: String {
        if fema { return osm ? "Flood zones: FEMA NFHL live (online raster)" : "Flood zones: FEMA NFHL live tiles · \(TileStats.shared.summaryShort)" }
        let rid = store.currentRegion?.id ?? "-"
        let ver = PackManager.shared.installed.values.first { $0.rid == rid }.map { " v\($0.version)" } ?? " (built in)"
        return "Flood zones: FEMA (saved pack \(rid)\(ver), downloaded \(store.report?.zonesFetched.map(When.short) ?? "?"))"
    }
    var baseLine: String {
        if osm {
            // the archive actually drawn at the current zoom (county layers start at z6)
            let src = store.point.map { Basemap.sourceLabel(center: .init(latitude: $0.y, longitude: $0.x), zoom: zoom) } ?? "national"
            return "Base: OpenStreetMap (" + (src == "national" ? "national overview" : "offline pack " + src.replacingOccurrences(of: "pmtiles(", with: "").replacingOccurrences(of: ")", with: "")) + ")"
        }
        return outline ? "Base: offline outline (US states, saved streets)" : "Base: Apple Maps"
    }
    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { ctx in
            VStack(alignment: .leading, spacing: 4) {
                if let r = store.report {
                    HStack {
                        Circle().fill(r.risk.map { Color(uiColor: Palette.risk($0)) } ?? .gray).frame(width: 16, height: 16)
                        Text(r.zone.map { "\(store.spotLabel): zone \($0.zone)" } ?? "\(store.spotLabel): no saved zone").font(.headline).lineLimit(1)
                    }
                }
                Text(nationalLine(ctx.date)).font(.caption.weight(.semibold))
                Text(zonesLine)
                    .font(.caption).foregroundStyle(.secondary)
                Text(baseLine).font(.caption).foregroundStyle(.secondary)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(.ultraThinMaterial, in: .rect(cornerRadius: 14)).padding(10)
        }
    }
    func nationalLine(_ now: Date) -> String {
        guard let n = store.national else { return "No US alert data" }
        let a = n.value.alerts.count, g = n.value.gauges.count
        return "US: \(a) flood alert areas, \(g) gauges at action+ · as of \(n.fetched.map { "\(When.short($0)) (\(When.age($0, now: now)))" } ?? "?") · \(n.origin.rawValue)"
    }
}

/// Small "Legend" chip; tap to open the full legend.
struct LegendChip: View {
    let fema: Bool
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { open.toggle(); flog.notice("[Flood] legend \(open ? "opened" : "closed", privacy: .public) by tap") } label: {
                Label("Legend", systemImage: open ? "chevron.up" : "list.bullet").font(.caption.weight(.bold))
                    .padding(.horizontal, 10).padding(.vertical, 6).background(.ultraThinMaterial, in: .capsule)
            }.buttonStyle(.plain)
            if open { Legend(fema: fema) }
        }
        .onAppear { open = false; flog.notice("[Flood] legend shown collapsed") }   // always starts collapsed
        .onChange(of: Router.shared.current?.id) { _, _ in open = false }   // a new route never opens it
    }
}

/// Two-line route card above the status card; tap to expand the explanation.
struct RouteCard: View {
    let route: RouteResult
    let online: Bool
    var steps: () -> Void
    @State private var expanded = false
    var short: String {
        let risk: String
        if !route.inundNote.isEmpty {
            risk = route.underwaterUsed > 0 ? "⚠ \(route.underwaterUsed) segment\(route.underwaterUsed == 1 ? "" : "s") forecast underwater (no dry way)"
                : route.underwaterAvoided > 0 ? "avoids \(route.underwaterAvoided) underwater" : "none forecast underwater"
        } else {
            risk = route.blockedUsed > 0 ? "⚠ \(route.blockedUsed) risky segment\(route.blockedUsed == 1 ? "" : "s")"
                : route.avoided > 0 ? "avoids \(route.avoided) flooded" : route.zoneUsed > 0 ? "\(route.zoneUsed) in flood zone" : "no flooded segments"
        }
        let name = route.toName.components(separatedBy: " (").first ?? route.toName
        return "\(name) · \(Say.mi(route.meters)) · \(Say.minutes(route.seconds).replacingOccurrences(of: "about ", with: "")) \(route.mode == .drive ? "drive" : "walk") · \(risk)"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                Image(systemName: route.mode.icon).font(.title2).frame(width: 32).accessibilityLabel(route.mode == .drive ? "Driving" : "Walking")
                Text(expanded ? route.summary : short).font(.title3.weight(.bold)).lineLimit(expanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button { Router.shared.clear() } label: { Image(systemName: "xmark.circle.fill").font(.title).frame(width: 44, height: 44) }
                    .accessibilityLabel("Close route")
            }
            .contentShape(Rectangle()).onTapGesture { expanded.toggle() }
            if let extra = route.extraLine {
                HStack(spacing: 8) {
                    Text(extra).font(.headline.weight(.heavy)).foregroundStyle(Color(red: 0.6, green: 1, blue: 1))
                    Spacer()
                    Text("shortest \(Say.mi(route.plainMeters))").font(.subheadline).foregroundStyle(Color(red: 1, green: 0.6, blue: 0.6))
                }
            }
            if online {
                BigButton(title: "Open in Google Maps", icon: "arrow.up.forward.app.fill") { if let u = route.googleURL { UIApplication.shared.open(u) } }
            } else {
                Text("Offline: follow the steps; Google Maps needs a connection.").font(.subheadline.weight(.semibold))
            }
            HStack(spacing: 10) {
                SecondButton(title: "Steps", icon: "list.number") { steps() }
                SecondButton(title: expanded ? "Less" : "Why this route", icon: expanded ? "chevron.down" : "info.circle") { expanded.toggle() }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(.ultraThinMaterial, in: .rect(cornerRadius: 16))
    }
}

struct Legend: View {
    let fema: Bool
    @State private var prefs = LayerPrefs.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Tap a row to show / hide").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if !prefs.hidden.isEmpty { Button("Show all") { prefs.showAll() }.font(.caption2.weight(.bold)) }
            }
            Text("WATER FORECAST NOW (NOAA)").font(.caption2.weight(.heavy)).foregroundStyle(.secondary)
            row("forecast") {
                RoundedRectangle(cornerRadius: 3).fill(Color(uiColor: Palette.forecastBlue).opacity(0.6)).frame(width: 18, height: 12)
                Text(Router.shared.inundNote.isEmpty ? "where an inundation map exists" : Router.shared.inundNote)
            }
            Text("FLOOD RISK ZONES (FEMA, long-term)").font(.caption2.weight(.heavy)).foregroundStyle(.secondary).padding(.top, 2)
            row("fema.ae") { swatch("hatch", Palette.amber); Text("A / AE: 1%-a-year (hatched)") }
            row("fema.ve") { swatch("hatch", Palette.magenta); Text("VE: coastal waves (hatched)") }
            row("fema.floodway") { swatch("cross", Palette.redOrange); Text("Floodway (cross-hatched)") }
            row("fema.x02") { swatch("dots", Palette.tan); Text("0.2% / 500-yr (dots, dashed edge)") }
            if fema { Text("FEMA raster online: its colours rotated away from blue").font(.caption2).foregroundStyle(.secondary) }
            Text("NWS ALERTS · GAUGES · SHELTERS · ROUTE").font(.caption2.weight(.heavy)).foregroundStyle(.secondary).padding(.top, 2)
            row("alerts") { RoundedRectangle(cornerRadius: 3).stroke(Color(uiColor: Palette.alert(sig: "W")), lineWidth: 2).frame(width: 18, height: 12); Text("NWS alerts (all)") }
            row("alerts.warning", indent: true) { Text("warnings") }
            row("alerts.advisory", indent: true) { Text("advisories") }
            row("alerts.watch", indent: true) { Text("watches") }
            row("gauges") {
                ForEach([FloodCategory.action, .minor, .moderate, .major], id: \.self) { c in Circle().fill(Color(uiColor: Palette.category(c))).frame(width: 9, height: 9) }
                Text("gauges: action → major")
            }
            row("shelters") { Circle().fill(Color(uiColor: UIColor(red: 0.1, green: 0.75, blue: 0.35, alpha: 1))).frame(width: 10, height: 10); Text("shelters (green = open)") }
            row("route") { Capsule().fill(Color(uiColor: UIColor(red: 0.2, green: 0.95, blue: 1, alpha: 1))).frame(width: 18, height: 5); Text("route") }
        }
        .font(.caption.weight(.semibold)).padding(8).background(.ultraThinMaterial, in: .rect(cornerRadius: 10))
    }

    func row<C: View>(_ id: String, indent: Bool = false, @ViewBuilder _ content: () -> C) -> some View {
        let on = prefs.isOn(id)
        return Button { prefs.toggle(id) } label: {
            HStack(spacing: 6) {
                Image(systemName: on ? "eye" : "eye.slash").font(.caption2).frame(width: 14)
                content()
            }
            .padding(.leading, indent ? 18 : 0)
            .opacity(on ? 1 : 0.4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(LayerPrefs.all.first { $0.id == id }?.label ?? id), \(on ? "shown" : "hidden")")
    }

    func swatch(_ kind: String, _ c: UIColor) -> some View {
        Image(uiImage: Palette.pattern(kind, c)).resizable(resizingMode: .tile).frame(width: 18, height: 12)
            .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color(uiColor: c), lineWidth: 1))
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
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(shelter.open ? "OPEN (FEMA shelter system)" : "Designated shelter facility. Not reported open.").font(.title3.weight(.heavy)).foregroundStyle(shelter.open ? .green : .secondary)
                    Text(shelter.addressLine).font(.title3)
                    if let f = from { Text("\(Geo.miles(Geo.dist(f, Pt(x: shelter.lon, y: shelter.lat)))) away (straight line) \(Geo.bearing(from: f, to: Pt(x: shelter.lon, y: shelter.lat)))") }
                    if let w = shelter.zoneWarning { Label(w, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    if let f = from {
                        Button {
                            Task { await Router.shared.route(from: f, fromName: Store.shared.spotLabel, to: Pt(x: shelter.lon, y: shelter.lat), toName: shelter.title, mode: .drive) }
                            dismiss()
                        } label: { Label("Safe route there", systemImage: "arrow.triangle.turn.up.right.diamond.fill").font(.headline) }
                    }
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
