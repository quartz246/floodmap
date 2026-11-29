import SwiftUI
import MapKit

extension Color {
    static let card = Theme.card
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
                Tab("Map", systemImage: "map.fill", value: 0) { MapScreen(store: store, picking: $picking) }
                Tab("Depth", systemImage: "water.waves", value: 1) { HereView(store: store, picking: $picking, goMap: { tab = 0 }) }
                Tab("Ask", systemImage: "bubble.left.and.text.bubble.right.fill", value: 2) { AskView(store: store) }
                Tab("Live", systemImage: "dot.radiowaves.left.and.right", value: 3) { LiveView(store: store) }
                Tab("Agents", systemImage: "point.3.connected.trianglepath.dotted", value: 4) { NeighborsView(store: store) }
            }
        }
        .background(Theme.bg)
        .overlay(alignment: .top) { DemoOverlay(online: store.online).padding(.top, store.online ? 52 : 70) }
        .sheet(isPresented: $picking) { PlacePicker(store: store) }
        .onChange(of: MapUI.shared.demoDepthSearch) { _, q in if q != nil { tab = 1; picking = true } }
        .sheet(isPresented: Binding(get: { DemoPrompt.shared.showSaved }, set: { DemoPrompt.shared.showSaved = $0 })) { SavedOfflineView(store: store) }
        .task {
            store.start()
            await Demo.run(store: store, tab: { tab = $0 })
        }
        .onChange(of: MapUI.shared.goTab) { _, t in if let t { tab = t; MapUI.shared.goTab = nil } }
        .onChange(of: tab) { _, t in flog.notice("[Flood] tab \(["map", "depth", "ask", "live", "neighbors"][min(t, 4)], privacy: .public)") }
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
                Label("No connection", systemImage: "antenna.radiowaves.left.and.right.slash").font(.caption.weight(.bold)).foregroundStyle(.white)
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

/// "Nov 27 · data 2:19 PM" (offline: "Nov 27 · saved 2:19 PM"; older data adds its day). Eastern time.
enum MapDate {
    nonisolated static let et = TimeZone(identifier: "America/New_York") ?? .current
    static func line(now: Date, asOf: Date?, online: Bool) -> String {
        let day = DateFormatter(), time = DateFormatter()
        for f in [day, time] { f.timeZone = et; f.locale = Locale(identifier: "en_US_POSIX") }
        day.dateFormat = "MMM d"; time.dateFormat = "h:mm a"
        let today = day.string(from: now)
        guard let a = asOf else { return "\(today) · no data yet" }
        let when = day.string(from: a) == today ? time.string(from: a) : "\(day.string(from: a)) \(time.string(from: a))"
        return "\(today) · \(online ? "data" : "saved") \(when)"
    }
}

// MARK: - OFFLINE / ONLINE banner with data ages

struct StatusBanner: View {
    let store: Store
    var body: some View {
        // One quiet line, the same on every tab: a dot and the data's age online; a clear "Offline" when there is no connection.
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            HStack(spacing: 8) {
                Image(systemName: store.online ? "circle.fill" : "wifi.slash")
                    .font(store.online ? .system(size: 8) : .subheadline.weight(.semibold))
                    .foregroundStyle(store.online ? Color.green : Color.orange)
                Text(store.online ? "Online" : "Offline").font(.subheadline.weight(.semibold))
                Text(subtitle(ctx.date)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                Spacer()
            }
            .padding(.horizontal, 20).padding(.vertical, 8)
            .background(Theme.bg)
        }
    }
    func subtitle(_ now: Date) -> String {
        guard let d = store.feedsAsOf else { return "No data yet" }
        return "\(store.online ? "Data" : "Saved data") \(When.short(d)) · \(When.age(d, now: now))"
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
                        // a place outside the saved areas: one tap saves its FEMA flood zones on the phone
                        if r.region == nil || AreaManager.shared.needsUpdate(r.point) { AreaDownloadButton(store: store) }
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
                            Text("\(store.online ? "Data" : "Saved data") \(When.short(d)) · \(When.age(d))").font(.subheadline).foregroundStyle(.secondary)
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
            .background(Theme.bg)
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
            Label(store.locationAsked ? "Location is off for HighGround" : "HighGround can use your location", systemImage: "location.slash.fill").font(.title3.weight(.bold))
            Text("Your location stays on this iPhone. Demo places below keep working either way.").font(.subheadline).foregroundStyle(.secondary)
            Button {
                if store.locationAsked, let u = URL(string: UIApplication.openSettingsURLString) {
                    flog.notice("[Flood] location: opening Settings")
                    UIApplication.shared.open(u)
                } else { store.requestLocation() }
            } label: {
                Label(store.locationAsked ? "Use my location (open Settings)" : "Use my location", systemImage: "location.fill")
                    .font(.title3.weight(.bold)).frame(maxWidth: .infinity).padding(14)
                    .background(Theme.orange, in: .rect(cornerRadius: 14)).foregroundStyle(.white)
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
                Text("Change").font(.headline).padding(.horizontal, 14).padding(.vertical, 10).background(Theme.orange, in: .capsule).foregroundStyle(.white)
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
                Text(shelter.open ? "OPEN SHELTER" : "SHELTER · NOT REPORTED OPEN").font(.caption.weight(.heavy)).foregroundStyle(shelter.open ? .green : .secondary)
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
    @State private var text = ""
    @State private var model = SearchModel()
    @FocusState private var typing: Bool

    /// Same search as the Map tab: the offline pack index first, then Apple's completer when online.
    func use(_ item: SearchItem, tier: String) {
        store.pinName = item.name
        store.spot = .pinned(.init(latitude: item.p.y, longitude: item.p.x))
        flog.notice("[Flood] place search q=\(Priv.q(text), privacy: .public) tier=\(tier, privacy: .public) picked=\(Priv.q(item.name), privacy: .public)")
        dismiss()
    }
    func useTop() async {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        let off = await Router.shared.find(q, limit: 5)
        let tier = Router.shared.lastTier
        if let f = off.first, tier == "full" || tier == "street" || !store.online { use(f, tier: tier); return }
        if store.online, let on = await OnlineSearch.first(q, near: store.point) { use(on, tier: "online"); return }
        if let f = off.first { use(f, tier: tier) }
    }

    var body: some View {
        NavigationStack {
            List {
                Group {
                Section("Enter an address") {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Street address", text: $text)
                            .focused($typing).submitLabel(.search)
                            .textInputAutocapitalization(.words).autocorrectionDisabled()
                            .onSubmit { Task { await useTop() } }
                            .onChange(of: text) { _, q in if !q.isEmpty { model.update(q, near: store.point) } }
                    }
                    if !text.isEmpty {
                        ForEach(model.offline.prefix(4)) { r in
                            Button { use(r, tier: Router.shared.lastTier) } label: {
                                HStack { Text(r.name).lineLimit(1); Spacer(); Text("offline").font(.caption2.weight(.bold)).padding(.horizontal, 5).padding(.vertical, 1).background(.gray.opacity(0.35), in: .capsule) }
                            }
                        }
                        ForEach(Array(model.online.prefix(4)), id: \.self) { c in
                            Button { Task { if let item = await OnlineSearch.resolve(c) { use(item, tier: "online") } } } label: {
                                VStack(alignment: .leading) { Text(c.title).lineLimit(1); if !c.subtitle.isEmpty { Text(c.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) } }
                            }
                        }
                    }
                }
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
                Section("Demo places") {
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
                Section { Text("Long-press the map to check a spot.").font(.callout).foregroundStyle(.secondary) }
                            }
                .listRowBackground(Color.card)
            }
            .scrollContentBackground(.hidden).background(Theme.bg)
            .navigationTitle("Check a place")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                // FLOOD_DEMO_DEPTH_SEARCH: type the address letter by letter, then take the top result
                guard let q = MapUI.shared.demoDepthSearch, !q.isEmpty else { return }
                MapUI.shared.demoDepthSearch = nil
                try? await Task.sleep(for: .milliseconds(800))
                typing = true
                for ch in q { text.append(ch); try? await Task.sleep(for: .milliseconds(90)) }
                try? await Task.sleep(for: .milliseconds(1200))
                await useTop()
            }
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
    @State private var mapSize = CGSize(width: 390, height: 700)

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

    /// "Hoboken NJ · Zone AE · Nov 27 · data 2:19 PM" (offline: "saved 2:19 PM")
    var statusText: String {
        let place = store.spotLabel.components(separatedBy: ":").first ?? store.spotLabel
        let zone = store.report?.zone.map { "Zone \($0.zone)" } ?? "No zone"
        return "\(place) · \(zone) · \(MapDate.line(now: Date(), asOf: store.feedsAsOf, online: store.online))"
    }

    var body: some View {
        let loaded = store.regions.compactMap { store.regionData[$0.id] }
        let gs = (store.gauges?.value.gauges.values).map { Array($0) } ?? []
        let sh = store.shelters?.value.shelters ?? []
        ZStack(alignment: .top) {
            if engine == "osm" {
                MapLibreFloodMap(areaTick: Int(AreaManager.shared.progress * 50) + (AreaManager.shared.box == nil ? 0 : 1000),
                                 regions: loaded, femaTiles: fema, national: store.national?.value, spot: store.report?.coord,
                                 gauges: gs, shelters: sh, route: Router.shared.current, recenterToken: recenter, inund: Router.shared.inundStates(),
                                 hiddenLayers: LayerPrefs.shared.hidden, zoom: Demo.zoom,
                                 onLongPress: { c in store.pinName = nil; store.spot = .pinned(c) },
                                 onSelectGauge: { gauge = $0 }, onSelectShelter: { shelter = $0 },
                                 onZoom: { z in if abs(z - zoom) > 0.25 { zoom = z } })
                    .ignoresSafeArea(edges: .horizontal)
                    .overlay(alignment: .bottomTrailing) {
                        // licence credit: required, kept small and plain
                        Text(Basemap.attribution).font(.system(size: 9)).foregroundStyle(Theme.text.opacity(0.6))
                            .padding(.trailing, 8).padding(.bottom, 4).allowsHitTesting(false)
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
                HStack(alignment: .top, spacing: 8) {
                    LegendChip(fema: fema).padding(.top, 8)
                    MapSearchBar(store: store).frame(maxWidth: .infinity)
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
                if MapUI.shared.legendOpen {
                    HStack {
                        LegendAccordion(maxW: mapSize.width * MapUI.paneShare, maxH: mapSize.height * 0.40)
                        Spacer()
                    }
                    .padding(.top, -4)
                }
                if fema && zoom < 10.5 && Router.shared.current == nil && !TileStats.shared.recentlyDrawn {
                    Text("Zoom in to see flood zones").font(.subheadline.weight(.semibold)).padding(10).background(.ultraThinMaterial, in: .capsule)
                } else if !fema && zoom < 9 && Router.shared.current == nil {
                    Text("Zoom in to see flood zones").font(.subheadline.weight(.semibold)).multilineTextAlignment(.center).padding(10).background(.ultraThinMaterial, in: .rect(cornerRadius: 14))
                }
                if !store.loading.isEmpty { ProgressView("Loading zones…").padding(10).background(.ultraThinMaterial, in: .capsule) }
            }
            .padding(12)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                // Map view stays clean (owner): no safety buttons and no status line; the route card shows only once a route exists.
                if let r = Router.shared.current { RouteCard(route: r, online: store.online, steps: { directions = true }) }
                else if !AreaManager.shared.flying { AreaSaveCard(store: store) }
            }
            .padding(.horizontal, 10).padding(.bottom, 6)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { mapSize = $0 }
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
    var body: some View {
        let ui = MapUI.shared
        VStack(alignment: .leading, spacing: 6) {
            Button { ui.setLegend(!ui.legendOpen, why: "chip tap") } label: {
                Label("Legend", systemImage: ui.legendOpen ? "chevron.up" : "list.bullet").font(.caption.weight(.bold))
                    .padding(.horizontal, 10).padding(.vertical, 6).background(.ultraThinMaterial, in: .capsule)
            }.buttonStyle(.plain)
        }
        .onAppear { ui.legendOpen = false }      // starts collapsed
        .onChange(of: Router.shared.current?.id) { _, _ in if ui.activeLayer == nil { ui.legendOpen = false } }   // a new route never opens it
    }
}

/// Map-tab UI state shared with the demo shots (legend open/closed).
@MainActor @Observable final class MapUI {
    static let shared = MapUI()
    var legendOpen = false
    /// Demo shots: the one layer being shown (small highlighted chip instead of the open legend).
    var activeLayer: String?
    /// Search bar: the picked place's name (shows the result chip), a tab to switch to, keyboard dismiss ticks,
    /// and FLOOD_DEMO_SEARCH text to type.
    var searchPicked: String?
    var goTab: Int?
    var dismissKeyboard = 0
    var demoSearch: String?
    var demoDepthSearch: String?
    /// Open accordion group ("FORECAST" | "FEMA" | "LIVE"), nil = all collapsed.
    var legendGroup: String?
    /// Legend pane width as a share of the map; a shown route is refitted to the right of it.
    static let paneShare: CGFloat = 0.44
    static func group(of id: String) -> String? { LegendSpec.sections.first { s in s.items.contains { $0.id == id } }?.cap }

    func setLegend(_ open: Bool, why: String) {
        guard legendOpen != open else { return }
        legendOpen = open
        flog.notice("[Flood] legend \(open ? "opened" : "closed", privacy: .public) (\(why, privacy: .public))")
        refitRoute()
    }

    /// With the pane open, a shown route is fitted to the right of it (pane width + 24 pt left padding).
    func refitRoute(seconds: Double = 0.6) {
        guard let r = Router.shared.current, let w = MapCamera.shared.view?.bounds.width else { return }
        MapCamera.shared.tiltRoute(r, seconds: seconds, left: legendOpen ? w * Self.paneShare + 24 : 40)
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
                    Text(extra).font(.headline.weight(.heavy)).foregroundStyle(Theme.text)
                    Spacer()
                    Text("shortest \(Say.mi(route.plainMeters))").font(.subheadline).foregroundStyle(.red)
                }
            }
            RouteCheckRow(route: route, store: Store.shared)
            if online {
                BigButton(title: "Open in Google Maps", icon: "arrow.up.forward.app.fill") { if let u = route.googleURL { UIApplication.shared.open(u) } }
            } else {
                Text("Offline · use Steps").font(.subheadline.weight(.semibold))
            }
            HStack(spacing: 10) {
                SecondButton(title: "Steps", icon: "list.number") { steps() }
                SecondButton(title: expanded ? "Less" : "Why", icon: expanded ? "chevron.down" : "info.circle") { expanded.toggle() }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading).background(Color.card, in: .rect(cornerRadius: 20))
        .shadow(color: .black.opacity(0.14), radius: 14, y: 4)
    }
}

/// One legend row: layer id, 1-2 word label, the demo chip text, and its real swatch.
struct LegendItem: Identifiable {
    let id: String
    let label: String
    let chip: String
    var indent = false
}

struct LegendSection: Identifiable {
    let cap: String
    let items: [LegendItem]
    var id: String { cap }
}

enum LegendSpec {
    static let sections: [LegendSection] = [
        LegendSection(cap: "FORECAST", items: [LegendItem(id: "forecast", label: "Forecast water", chip: "Forecast water")]),
        LegendSection(cap: "FEMA", items: [LegendItem(id: "fema.ae", label: "AE 1%", chip: "AE · 1% a year"),
                  LegendItem(id: "fema.ve", label: "VE waves", chip: "VE · coastal waves"),
                  LegendItem(id: "fema.floodway", label: "Floodway", chip: "Floodway"),
                  LegendItem(id: "fema.x02", label: "0.2%", chip: "0.2% · 500-year")]),
        LegendSection(cap: "LIVE", items: [LegendItem(id: "alerts", label: "Alerts", chip: "NWS alerts"),
                  LegendItem(id: "alerts.warning", label: "Warnings", chip: "Warnings", indent: true),
                  LegendItem(id: "alerts.advisory", label: "Advisories", chip: "Advisories", indent: true),
                  LegendItem(id: "alerts.watch", label: "Watches", chip: "Watches", indent: true),
                  LegendItem(id: "gauges", label: "Gauges", chip: "Gauges"),
                  LegendItem(id: "shelters", label: "Shelters", chip: "Shelters"),
                  LegendItem(id: "route", label: "Route", chip: "Route")]),
    ]
    static func item(_ id: String) -> LegendItem? { sections.flatMap(\.items).first { $0.id == id } }
    static let rowH: CGFloat = 28, capH: CGFloat = 14
    static var contentHeight: CGFloat { CGFloat(sections.flatMap(\.items).count) * rowH + CGFloat(sections.count) * capH + 12 }

    /// Swatch with the map's real pattern / colour, `w` points wide.
    @MainActor @ViewBuilder static func swatch(_ id: String, w: CGFloat = 16) -> some View {
        let h = w * 0.7
        switch id {
        case "forecast": RoundedRectangle(cornerRadius: 3).fill(Color(uiColor: Palette.forecastBlue).opacity(0.6)).frame(width: w, height: h)
        case "fema.ae": pattern("hatch", Palette.amber, w)
        case "fema.ve": pattern("hatch", Palette.magenta, w)
        case "fema.floodway": pattern("cross", Palette.redOrange, w)
        case "fema.x02": pattern("dots", Palette.tan, w)
        case "alerts", "alerts.warning": RoundedRectangle(cornerRadius: 3).stroke(Color(uiColor: Palette.alert(sig: "W")), lineWidth: 2).frame(width: w, height: h)
        case "alerts.advisory": RoundedRectangle(cornerRadius: 3).stroke(Color(uiColor: Palette.alert(sig: "Y")), lineWidth: 2).frame(width: w, height: h)
        case "alerts.watch": RoundedRectangle(cornerRadius: 3).stroke(Color(uiColor: Palette.alert(sig: "A")), lineWidth: 2).frame(width: w, height: h)
        case "gauges":   // the map colours each gauge by its flood category: green normal, amber/orange rising, red flooding
            HStack(spacing: 1) { ForEach([FloodCategory.none, .minor, .moderate], id: \.self) { c in Circle().fill(Color(uiColor: Palette.category(c))).frame(width: h * 0.6, height: h * 0.6) } }.frame(width: w, height: h)
        case "shelters": Circle().fill(Color(uiColor: UIColor(red: 0.1, green: 0.75, blue: 0.35, alpha: 1))).frame(width: h, height: h).frame(width: w)
        case "route": Capsule().fill(Color(uiColor: UIColor(red: 0.2, green: 0.95, blue: 1, alpha: 1))).frame(width: w, height: w * 0.25).frame(height: h)
        default: Color.clear.frame(width: w, height: h)
        }
    }
    @MainActor static func pattern(_ kind: String, _ c: UIColor, _ w: CGFloat) -> some View {
        Image(uiImage: Palette.pattern(kind, c)).resizable(resizingMode: .tile).frame(width: w, height: w * 0.7)
            .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color(uiColor: c), lineWidth: 1))
    }
}

/// The legend pane (top-left, under the search bar): an accordion of 3 group headers (FORECAST · FEMA ZONES ·
/// LIVE), each with its swatches inline, a group eye and a chevron. Tapping a header opens only that group.
/// Max 44% of the map's width and 40% of its height, scrolls inside, translucent.
struct LegendAccordion: View {
    let maxW: CGFloat
    let maxH: CGFloat
    @State private var prefs = LayerPrefs.shared
    static let headerH: CGFloat = 32, rowH: CGFloat = 27
    static func title(_ cap: String) -> String { cap == "FEMA" ? "FEMA ZONES" : cap }

    var body: some View {
        let ui = MapUI.shared
        let open = LegendSpec.sections.first { $0.cap == ui.legendGroup }
        let est = CGFloat(LegendSpec.sections.count) * (Self.headerH + 2) + CGFloat(open?.items.count ?? 0) * Self.rowH + 12
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(LegendSpec.sections) { sec in
                    header(sec, expanded: ui.legendGroup == sec.cap)
                    if ui.legendGroup == sec.cap {
                        ForEach(sec.items) { it in row(it, hot: ui.activeLayer == it.id) }
                    }
                }
            }
            .padding(6)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: maxW, height: min(maxH, est))
        .background(.thinMaterial, in: .rect(cornerRadius: 12))
        .animation(.easeInOut(duration: 0.2), value: ui.legendGroup)
    }

    func header(_ sec: LegendSection, expanded: Bool) -> some View {
        let allOn = sec.items.allSatisfy { prefs.isOn($0.id) }
        return HStack(spacing: 5) {
            Text(Self.title(sec.cap)).font(.system(size: 10, weight: .heavy)).lineLimit(1).fixedSize()
            HStack(spacing: 3) { ForEach(sec.items.filter { !$0.indent }) { LegendSpec.swatch($0.id, w: 13) } }
                .opacity(allOn ? 1 : 0.45)
            Spacer(minLength: 2)
            Button { for it in sec.items { prefs.set(it.id, visible: !allOn) } } label: {
                Image(systemName: allOn ? "eye" : "eye.slash").font(.caption2).frame(width: 22, height: Self.headerH)
            }.buttonStyle(.plain).accessibilityLabel("\(Self.title(sec.cap)) \(allOn ? "shown" : "hidden")")
            Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 6).frame(height: Self.headerH)
        .background(expanded ? Theme.text.opacity(0.06) : .clear, in: .rect(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { MapUI.shared.legendGroup = expanded ? nil : sec.cap }
    }

    func row(_ it: LegendItem, hot: Bool) -> some View {
        let on = prefs.isOn(it.id)
        return Button { prefs.toggle(it.id) } label: {
            HStack(spacing: 6) {
                LegendSpec.swatch(it.id)
                Text(it.label).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 2)
                Image(systemName: on ? "eye" : "eye.slash").font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.leading, it.indent ? 18 : 8).padding(.trailing, 6)
            .frame(height: Self.rowH)
            .background(hot ? Theme.orange.opacity(0.18) : .clear, in: .rect(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(hot ? Theme.orange : .clear, lineWidth: 1.2))
            .opacity(on ? 1 : 0.4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(it.label), \(on ? "shown" : "hidden")")
    }
}

struct GaugeSheet: View {
    let gauge: Gauge
    var body: some View {
        NavigationStack {
            List {
                Group {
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
                .listRowBackground(Color.card)
            }
            .scrollContentBackground(.hidden).background(Theme.bg)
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
                Group {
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
                .listRowBackground(Color.card)
            }
            .scrollContentBackground(.hidden).background(Theme.bg)
            .navigationTitle(shelter.title)
        }
    }
    func yn(_ s: String?) -> String {
        switch (s ?? "").trimmingCharacters(in: .whitespaces).uppercased() { case "YES": "Yes"; case "NO": "No"; default: "Unknown" }
    }
}
