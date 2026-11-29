import Foundation
import MapKit
import SwiftUI

/// Online place search with Apple's MapKit (no key; not Nominatim, not Google Places). Offline, the app uses the
/// pack's OSM index (Router.find) and labels those results "offline results from saved area".
enum OnlineSearch {
    /// Resolve free text to one place near the user.
    @MainActor static func first(_ q: String, near p: Pt?) async -> SearchItem? {
        let r = MKLocalSearch.Request()
        r.naturalLanguageQuery = q
        if let p { r.region = MKCoordinateRegion(center: .init(latitude: p.y, longitude: p.x), latitudinalMeters: 60_000, longitudinalMeters: 60_000) }
        guard let resp = try? await MKLocalSearch(request: r).start(), let item = resp.mapItems.first else { return nil }
        let c = item.location.coordinate
        return SearchItem(name: item.name ?? q, kind: "place (online)", p: Pt(x: c.longitude, y: c.latitude))
    }

    /// Resolve an autocomplete row to a place.
    @MainActor static func resolve(_ c: MKLocalSearchCompletion) async -> SearchItem? {
        guard let resp = try? await MKLocalSearch(request: MKLocalSearch.Request(completion: c)).start(), let item = resp.mapItems.first else { return nil }
        let co = item.location.coordinate
        let name = [c.title, c.subtitle].filter { !$0.isEmpty }.joined(separator: ", ")
        return SearchItem(name: name, kind: "place (online)", p: Pt(x: co.longitude, y: co.latitude))
    }
}

/// Autocomplete: MKLocalSearchCompleter when online, the offline pack index otherwise.
@MainActor
@Observable
final class SearchModel: NSObject, @preconcurrency MKLocalSearchCompleterDelegate {
    private(set) var online: [MKLocalSearchCompletion] = []
    private(set) var offline: [SearchItem] = []
    private(set) var query = ""
    @ObservationIgnored private let completer = MKLocalSearchCompleter()
    @ObservationIgnored private var task: Task<Void, Never>?

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func update(_ q: String, near p: Pt?) {
        query = q
        task?.cancel()
        task = Task {
            let found = await Router.shared.find(q)
            guard !Task.isCancelled else { return }
            offline = found
            flog.notice("[Flood] search q=\(Priv.q(q), privacy: .public) results=\(found.count) source=offline first=\(Priv.q(found.first?.name ?? "-"), privacy: .public)")
        }
        if Store.shared.online, q.count >= 3 {
            if let p { completer.region = MKCoordinateRegion(center: .init(latitude: p.y, longitude: p.x), latitudinalMeters: 60_000, longitudinalMeters: 60_000) }
            completer.queryFragment = q
        } else { online = [] }
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        online = Array(completer.results.prefix(8))
        flog.notice("[Flood] search q=\(Priv.q(self.query), privacy: .public) results=\(self.online.count) source=online first=\(Priv.q(self.online.first?.title ?? "-"), privacy: .public)")
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: any Error) {
        flog.error("[Flood] online search failed: \((error as NSError).localizedDescription, privacy: .public)")
        online = []
    }
}

// MARK: - Map tab search bar ("Search address")

/// Slim search field on the Map tab. Suggestions: the offline pack index first (tiered full address -> street ->
/// place, tagged "offline"), then Apple's completer when online. Picking sets a named pinned spot, flies there at
/// z16 with the usual tilt, and shows a one-line result chip that opens the Depth tab.
struct MapSearchBar: View {
    let store: Store
    @State private var text = ""
    @State private var model = SearchModel()
    @State private var t0 = Date()
    @FocusState private var focused: Bool

    var body: some View {
        let ui = MapUI.shared
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search address", text: $text)
                    .focused($focused)
                    .submitLabel(.search)
                    .textInputAutocapitalization(.words).autocorrectionDisabled()
                    .onSubmit { Task { await pickTop() } }
                    .onChange(of: text) { _, q in t0 = Date(); if !q.isEmpty { model.update(q, near: store.point) } }
                if !text.isEmpty {
                    Button { text = ""; ui.searchPicked = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 12).frame(height: 44)
            .background(.ultraThinMaterial, in: .capsule)

            if focused && !text.isEmpty { suggestions }
            else if ui.searchPicked != nil, let chip = chipText {
                Button { ui.goTab = 1 } label: {
                    Text(chip).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                        .padding(.horizontal, 12).frame(height: 30)
                        .background(.ultraThinMaterial, in: .capsule)
                }.buttonStyle(.plain)
                // a place outside the saved areas: one tap saves its flood zones on the phone
                if store.report?.region == nil || (store.point.map { AreaManager.shared.needsUpdate($0) } ?? false) { AreaDownloadButton(store: store, compact: true) }
            }
        }
        .onChange(of: ui.dismissKeyboard) { _, _ in focused = false }
        // suggestions open: the legend pane collapses so the two never stack into a tall wall
        .onChange(of: focused && !text.isEmpty) { _, open in if open { ui.setLegend(false, why: "search") } }
        .task(id: ui.demoSearch) {
            guard let q = ui.demoSearch, !q.isEmpty else { return }
            text = ""
            focused = true
            for ch in q { text.append(ch); try? await Task.sleep(for: .milliseconds(90)) }
            try? await Task.sleep(for: .milliseconds(700))     // let the suggestions show
            await pickTop()
            ui.demoSearch = nil
        }
    }

    /// "Zone AE · 4.5 ft at 100-yr"; outside the packs "No offline data here".
    var chipText: String? {
        guard let r = store.report else { return nil }
        guard r.region != nil else { return store.online ? "Not saved yet · FEMA live map" : "Not saved on this phone" }
        let zone = r.zone.map { "Zone \($0.zone)" } ?? "No FEMA zone"
        guard let d = r.scenario(.base)?.depthFt else { return zone }
        return d > 0.05 ? "\(zone) · \(Depth.feet(d)) at 100-yr" : "\(zone) · dry at 100-yr"
    }

    @ViewBuilder var suggestions: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.offline.prefix(5)) { r in
                row(r.name, sub: r.kind, offline: true) { Task { await pick(r, tier: Router.shared.lastTier) } }
            }
            ForEach(Array(model.online.prefix(5)), id: \.self) { c in
                row(c.title, sub: c.subtitle, offline: false) {
                    Task { if let item = await OnlineSearch.resolve(c) { await pick(item, tier: "online") } }
                }
            }
            if model.offline.isEmpty && model.online.isEmpty {
                Text(store.online ? "Searching…" : "No match on this phone").font(.caption).foregroundStyle(.secondary).padding(10)
            }
        }
        .background(.thinMaterial, in: .rect(cornerRadius: 12))
    }

    func row(_ title: String, sub: String, offline: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if !sub.isEmpty { Text(sub).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer()
                if offline { Text("offline").font(.caption2.weight(.bold)).padding(.horizontal, 5).padding(.vertical, 1).background(.gray.opacity(0.35), in: .capsule) }
            }
            .padding(.horizontal, 10).frame(minHeight: 40).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    /// Return / demo: offline full-address or street match first; online (any US address) when the offline
    /// match is only a loose place-name match or there is none.
    func pickTop() async {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        let off = await Router.shared.find(q, limit: 5)
        let tier = Router.shared.lastTier
        if let f = off.first, tier == "full" || tier == "street" || !store.online { await pick(f, tier: tier); return }
        if store.online, let on = await OnlineSearch.first(q, near: store.point) { await pick(on, tier: "online"); return }
        if let f = off.first { await pick(f, tier: tier); return }
        flog.notice("[Flood] search q=\(Priv.q(q), privacy: .public) tier=none picked=- ms=\(When.ms(since: t0))")
    }

    func pick(_ item: SearchItem, tier: String) async {
        let q = text
        focused = false
        text = item.name
        store.pinName = item.name
        store.spot = .pinned(.init(latitude: item.p.y, longitude: item.p.x))
        MapUI.shared.searchPicked = item.name
        flog.notice("[Flood] search q=\(Priv.q(q), privacy: .public) tier=\(tier, privacy: .public) picked=\(Priv.q(item.name), privacy: .public) [\(item.kind, privacy: .public)] ms=\(When.ms(since: t0))")
        let c = CLLocationCoordinate2D(latitude: item.p.y, longitude: item.p.x)
        let far = MapCamera.shared.center.map { MapCamera.meters($0, c) > 8000 } ?? true
        await MapCamera.shared.keyframe(c, zoom: 16, pitch: MapCamera.pitch(forZoom: 16), heading: MapCamera.shared.heading,
                                        seconds: far ? 3.0 : 1.5, fly: far, label: "search")
    }
}
