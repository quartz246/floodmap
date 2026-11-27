import SwiftUI
import MapKit

/// A -> B directions that avoid flooding, computed on the phone (works in Airplane Mode).
struct RouteSheet: View {
    let store: Store
    var presetTo: SearchItem? = nil
    var openShelters = false
    @State private var router = Router.shared
    @State private var search = SearchModel()
    @State private var from: SearchItem?
    @State private var to: SearchItem?
    @State private var editing: Field?
    @State private var query = ""
    @State private var picking = false
    @AppStorage("routeMode") private var modeRaw = RouteMode.drive.rawValue
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    enum Field { case from, to }
    var mode: RouteMode { RouteMode(rawValue: modeRaw) ?? .drive }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    endpoint("From", from?.name ?? store.spotLabel, .from)
                    endpoint("To", to?.name ?? "Choose a destination", .to)
                    if let t = to { ZoneLine(label: "Destination", p: t.p) }
                    Picker("Mode", selection: $modeRaw) { ForEach(RouteMode.allCases) { Text($0.label).tag($0.rawValue) } }.pickerStyle(.segmented)
                    HStack {
                        Button { Task { await go() } } label: { Label("Safe route", systemImage: "arrow.triangle.turn.up.right.diamond.fill").font(.headline) }
                            .disabled(to == nil || router.busy)
                        Spacer()
                        Button { picking = true } label: { Label("Shelters", systemImage: "house.fill").font(.headline) }
                            .disabled(router.busy)
                    }
                }
                if let e = editing { searchSection(e) }
                if router.busy { Section { ProgressView("Finding a route around flooded roads…") } }
                if let err = router.lastError { Section { Text(err).foregroundStyle(.orange) } }
                if let r = router.current { RouteDetails(route: r, online: store.online, open: { openURL($0) }) }
                Section {
                    Text("Road map © OpenStreetMap contributors, ODbL. Routes avoid FEMA flood zones and roads below the latest gauge water level; they cannot see closures, debris or water that no gauge reports. Never drive into water.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Directions")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $picking) {
                ShelterPicker(store: store, start: from?.p ?? store.point, mode: mode) { s in
                    to = SearchItem(name: s.title, kind: s.open ? "open shelter" : "designated shelter", p: Pt(x: s.lon, y: s.lat))
                    picking = false
                    Task { await go() }
                }
            }
            .onAppear {
                if let presetTo { to = presetTo; Task { await go() } }
                if openShelters { picking = true }
            }
        }
    }

    @ViewBuilder func searchSection(_ e: Field) -> some View {
        Section(e == .from ? "Start" : "Destination") {
            TextField("Address, place, street, or lat,lon", text: $query).font(.title3)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onChange(of: query) { _, q in search.update(q, near: from?.p ?? store.point) }
            if e == .from, let p = store.point {
                Button { from = SearchItem(name: store.spotLabel, kind: "spot", p: p); close() } label: { Label("Current spot: \(store.spotLabel)", systemImage: "location.fill") }
            }
        }
        if !search.online.isEmpty {
            Section("Online (Apple Maps search)") {
                ForEach(search.online, id: \.self) { c in
                    Button {
                        Task { if let item = await OnlineSearch.resolve(c) { pick(item, e) } }
                    } label: {
                        VStack(alignment: .leading) { Text(c.title).font(.headline); Text(c.subtitle).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
        }
        if !query.isEmpty {
            Section("Offline results from saved area") {
                ForEach(search.offline) { r in
                    Button { pick(r, e) } label: {
                        VStack(alignment: .leading) { Text(r.name).font(.headline); Text(r.kind).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                if search.offline.isEmpty { Text("No match on the saved maps.").foregroundStyle(.secondary) }
            }
        }
    }

    func pick(_ r: SearchItem, _ e: Field) {
        if e == .from { from = r } else { to = r }
        flog.notice("[Flood] search picked \(e == .from ? "start" : "destination", privacy: .public) \(r.name, privacy: .public) [\(r.kind, privacy: .public)]")
        close()
    }

    func close() { editing = nil; query = "" }

    func endpoint(_ label: String, _ value: String, _ f: Field) -> some View {
        Button { editing = f; query = "" } label: {
            HStack { Text(label).font(.headline).frame(width: 56, alignment: .leading); Text(value).font(.title3).lineLimit(2); Spacer(); Image(systemName: "magnifyingglass") }
        }.buttonStyle(.plain)
    }

    func go() async {
        guard let to else { return }
        let f = from ?? store.point.map { SearchItem(name: store.spotLabel, kind: "spot", p: $0) }
        guard let f else { return }
        await router.route(from: f.p, fromName: f.name, to: to.p, toName: to.name, mode: mode)
    }
}

/// "Destination: zone AE (high risk)" from the saved FEMA zones.
struct ZoneLine: View {
    let label: String
    let p: Pt
    var body: some View {
        let z = Store.shared.zoneAt(p)
        HStack {
            Circle().fill(z.map { Color(uiColor: Palette.risk($0.risk)) } ?? .gray).frame(width: 12, height: 12)
            Text(z.map { "\(label): FEMA zone \($0.zone) · \($0.risk.title.lowercased())" } ?? "\(label): no saved FEMA zone data here")
                .font(.subheadline.weight(.semibold))
        }
    }
}

/// Shelters sorted by safe-route time, with by-road distance, flood zone, status and facilities.
struct ShelterPicker: View {
    let store: Store
    let start: Pt?
    let mode: RouteMode
    var onPick: (Shelter) -> Void
    @State private var rows: [Router.RankedShelter] = []
    @State private var loading = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if loading { ProgressView("Routing to the nearest shelters…") }
                if !loading && rows.isEmpty { Text("No shelter reachable on the saved road map.").foregroundStyle(.secondary) }
                ForEach(rows) { r in
                    Button { onPick(r.shelter) } label: { ShelterPickRow(row: r) }.buttonStyle(.plain)
                }
                Section { Text("Order: open shelters first, then designated sites, then full ones; then safe-route time. Sites in a FEMA flood zone are skipped under an active warning when another is reachable. Not reported open = call 211 to confirm before you go.").font(.caption).foregroundStyle(.secondary) }
            }
            .navigationTitle("Choose a shelter")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .task {
                guard let p = start else { loading = false; return }
                rows = await Router.shared.rankShelters(from: p, mode: mode, limit: 8)
                loading = false
            }
        }
    }
}

struct ShelterPickRow: View {
    let row: Router.RankedShelter
    var body: some View {
        let s = row.shelter, r = row.route
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "house.fill").foregroundStyle(s.open ? .green : .gray)
                Text(s.title).font(.headline)
                Spacer()
                Text("\(Say.mi(r.meters)) · \(Say.minutes(r.seconds))").font(.subheadline.weight(.semibold))
            }
            Text(s.open ? "OPEN (FEMA)" : "Not reported open by FEMA · call 211 to confirm").font(.caption.weight(.bold)).foregroundStyle(s.open ? .green : .secondary)
            if let w = s.zoneWarning { Text(w).font(.caption.weight(.bold)).foregroundStyle(.orange) }
            if r.blockedUsed > 0 { Text("Route passes \(r.blockedUsed) road segment\(r.blockedUsed == 1 ? "" : "s") that may be flooded").font(.caption).foregroundStyle(.orange) }
            Text(facilities(s)).font(.caption).foregroundStyle(.secondary)
        }
    }
    func facilities(_ s: Shelter) -> String {
        func yes(_ v: String?) -> Bool { (v ?? "").trimmingCharacters(in: .whitespaces).uppercased() == "YES" }
        var f: [String] = []
        if let c = s.capacity, c > 0 { f.append("capacity \(c)") }
        if yes(s.wheelchair) || yes(s.ada) { f.append("wheelchair/ADA") }
        if yes(s.generator) { f.append("generator") }
        if let p = s.pets?.trimmingCharacters(in: .whitespaces), !p.isEmpty, p.uppercased() != "NONE" { f.append("pets: \(p.lowercased())") }
        if let o = s.orgName { f.append(o) }
        return f.isEmpty ? "Facilities not listed" : f.joined(separator: " · ")
    }
}

struct RouteDetails: View {
    let route: RouteResult
    let online: Bool
    let open: (URL) -> Void
    var body: some View {
        Section("Route to \(route.toName)") {
            Text(route.summary).font(.title3.weight(.bold)).fixedSize(horizontal: false, vertical: true)
            ZoneLine(label: "Destination", p: route.to)
            if !route.note.isEmpty { Label(route.note, systemImage: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(.orange) }
            Text("Computed on this phone in \(route.ms) ms").font(.caption).foregroundStyle(.secondary)
            if online {
                Button { if let u = route.googleURL { open(u) } } label: {
                    Label("Open in Google Maps", systemImage: "arrow.up.forward.app.fill")
                        .font(.title3.weight(.bold)).frame(maxWidth: .infinity).padding(14)
                        .background(Color.blue, in: .rect(cornerRadius: 14)).foregroundStyle(.white)
                }.buttonStyle(.plain)
                Text(route.divergences > 0 ? "Google gets \(route.handoffWaypoints.count) waypoints where this route turns away from the direct way (\(route.divergences) detour\(route.divergences == 1 ? "" : "s")). Its routing may still differ between them." : "Google gets the safe route's streets as waypoints. Its routing may still differ.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Offline: follow the steps below. Google Maps hand-off needs a connection.").font(.caption).foregroundStyle(.secondary)
            }
        }
        Section("Turn by turn") {
            ForEach(route.steps) { s in
                HStack { Text(s.text).font(.body); Spacer(); if s.meters > 0 { Text(Say.mi(s.meters)).font(.callout).foregroundStyle(.secondary) } }
            }
        }
    }
}
