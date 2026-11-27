import Foundation
import MapKit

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
            flog.notice("[Flood] search q=\(q, privacy: .public) results=\(found.count) source=offline first=\(found.first?.name ?? "-", privacy: .public)")
        }
        if Store.shared.online, q.count >= 3 {
            if let p { completer.region = MKCoordinateRegion(center: .init(latitude: p.y, longitude: p.x), latitudinalMeters: 60_000, longitudinalMeters: 60_000) }
            completer.queryFragment = q
        } else { online = [] }
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        online = Array(completer.results.prefix(8))
        flog.notice("[Flood] search q=\(self.query, privacy: .public) results=\(self.online.count) source=online first=\(self.online.first?.title ?? "-", privacy: .public)")
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: any Error) {
        flog.error("[Flood] online search failed: \((error as NSError).localizedDescription, privacy: .public)")
        online = []
    }
}
