import SwiftUI
import os

let log = Logger(subsystem: "com.viabox.floodmap", category: "Flood")

@main
struct FloodMapApp: App {
    init() {
        log.notice("[Flood] launch version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?", privacy: .public) build \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?", privacy: .public)")
        Cloud.configure()
    }
    var body: some Scene {
        WindowGroup { ContentView().preferredColorScheme(.dark) }
    }
}

enum When {
    static func ms(since t: Date) -> Int { Int(Date().timeIntervalSince(t) * 1000) }

    /// "2:14 AM" today, "Tue 2:14 AM" otherwise.
    static func short(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = Calendar.current.isDateInToday(d) ? "h:mm a" : "EEE h:mm a"
        return f.string(from: d)
    }

    /// "12 min ago", "3 h ago", "2 days ago".
    static func age(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(d))
        if s < 90 { return "just now" }
        if s < 3600 { return "\(Int(s / 60)) min ago" }
        if s < 86_400 * 2 { return "\(Int(s / 3600)) h ago" }
        return "\(Int(s / 86_400)) days ago"
    }

    static func parse(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let f = ISO8601DateFormatter()
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        // CO-OPS "2026-11-27 06:24" in GMT
        let g = DateFormatter()
        g.locale = Locale(identifier: "en_US_POSIX")
        g.timeZone = TimeZone(identifier: "UTC")
        g.dateFormat = "yyyy-MM-dd HH:mm"
        return g.date(from: s)
    }
}
