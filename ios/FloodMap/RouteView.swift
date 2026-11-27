import SwiftUI

/// A -> B directions that avoid flooding, computed on the phone (works in Airplane Mode).
struct RouteSheet: View {
    let store: Store
    var presetTo: SearchItem? = nil
    @State private var router = Router.shared
    @State private var from: SearchItem?
    @State private var to: SearchItem?
    @State private var editing: Field?
    @State private var query = ""
    @State private var results: [SearchItem] = []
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
                    Picker("Mode", selection: $modeRaw) { ForEach(RouteMode.allCases) { Text($0.label).tag($0.rawValue) } }.pickerStyle(.segmented)
                    HStack {
                        Button { Task { await go() } } label: { Label("Safe route", systemImage: "arrow.triangle.turn.up.right.diamond.fill").font(.headline) }
                            .disabled(to == nil || router.busy)
                        Spacer()
                        Button { Task { await nearestShelter() } } label: { Label("Nearest shelter", systemImage: "house.fill").font(.headline) }
                            .disabled(router.busy)
                    }
                }
                if let e = editing {
                    Section(e == .from ? "Start" : "Destination") {
                        TextField("Address, place, street, or lat,lon", text: $query).font(.title3)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .onChange(of: query) { _, q in Task { results = await router.find(q) } }
                        if e == .from, let p = store.point {
                            Button { from = SearchItem(name: store.spotLabel, kind: "spot", p: p); editing = nil } label: { Label("Current spot: \(store.spotLabel)", systemImage: "location.fill") }
                        }
                        ForEach(results) { r in
                            Button {
                                if e == .from { from = r } else { to = r }
                                editing = nil; query = ""; results = []
                            } label: {
                                VStack(alignment: .leading) { Text(r.name).font(.headline); Text(r.kind).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                        if !query.isEmpty && results.isEmpty { Text("No match on the saved maps.").foregroundStyle(.secondary) }
                    }
                }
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
            .onAppear { if let presetTo { to = presetTo; Task { await go() } } }
        }
    }

    func endpoint(_ label: String, _ value: String, _ f: Field) -> some View {
        Button { editing = f; query = ""; results = [] } label: {
            HStack { Text(label).font(.headline).frame(width: 56, alignment: .leading); Text(value).font(.title3).lineLimit(1); Spacer(); Image(systemName: "magnifyingglass") }
        }.buttonStyle(.plain)
    }

    func go() async {
        guard let to else { return }
        let f = from ?? store.point.map { SearchItem(name: store.spotLabel, kind: "spot", p: $0) }
        guard let f else { return }
        await router.route(from: f.p, fromName: f.name, to: to.p, toName: to.name, mode: mode)
    }

    func nearestShelter() async {
        guard let p = from?.p ?? store.point else { return }
        await router.routeToNearestShelter(from: p, fromName: from?.name ?? store.spotLabel, mode: mode)
    }
}

struct RouteDetails: View {
    let route: RouteResult
    let online: Bool
    let open: (URL) -> Void
    var body: some View {
        Section("Route to \(route.toName)") {
            Text(route.summary).font(.title3.weight(.bold))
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
                HStack { Text(s.text).font(.body); Spacer(); if s.meters > 0 { Text(Geo.miles(s.meters)).font(.callout).foregroundStyle(.secondary) } }
            }
        }
    }
}
