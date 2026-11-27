import Foundation

/// Live feeds. Stage (a): the bundled pack snapshot only; live refresh arrives in stage (c).
@MainActor
enum Live {
    static var pointCodes: [String]? = nil
    static func groundKey(_ p: Pt) -> String { String(format: "%.4f,%.4f", p.y, p.x) }
    static func loadCache(into s: Store) {}
    static func refreshAll(_ s: Store, reason: String) {}
    static func fetchGround(_ s: Store, _ p: Pt) {}
}
