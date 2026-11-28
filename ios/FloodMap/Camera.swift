import UIKit
import MapLibre

/// Camera moves for the MapLibre map: fly-in with tilt, tilted route view, pitch that follows zoom, and a small
/// "alive" move. APIs checked against MapLibre Native iOS 7.1.0 headers (MLNMapCamera, setCamera(_:withDuration:
/// animationTimingFunction:completionHandler:), cameraThatFitsCoordinateBounds(_:edgePadding:), MLNAltitudeForZoomLevel).
@MainActor
final class MapCamera {
    static let shared = MapCamera()
    weak var view: MLNMapView?
    private(set) var animating = false
    /// A scripted view (tilted route) keeps its pitch: pitch-follows-zoom pauses until this time.
    var holdPitchUntil = Date.distantPast

    /// Pitch for a zoom level: 0° at z12 or below, 60° at z16 and above (overlays stay readable).
    static func pitch(forZoom z: Double) -> CGFloat { CGFloat(min(60, max(0, (z - 12) / 4 * 60))) }

    private func camera(center: CLLocationCoordinate2D, zoom: Double, pitch: CGFloat, heading: Double, in m: MLNMapView) -> MLNMapCamera {
        let alt = MLNAltitudeForZoomLevel(zoom, pitch, center.latitude, m.bounds.size)
        return MLNMapCamera(lookingAtCenter: center, altitude: alt, pitch: pitch, heading: heading)
    }

    private func move(_ cam: MLNMapCamera, _ m: MLNMapView, seconds: Double, label: String, done: (() -> Void)? = nil) {
        animating = true
        let t0 = Date()
        m.setCamera(cam, withDuration: seconds, animationTimingFunction: CAMediaTimingFunction(name: .easeInEaseOut)) { [weak self, weak m] in
            self?.animating = false
            if let m {
                flog.notice("[Flood] camera fly (\(label, privacy: .public)) zoom=\(m.zoomLevel, format: .fixed(precision: 2)) pitch=\(m.camera.pitch, format: .fixed(precision: 1)) bearing=\(m.camera.heading, format: .fixed(precision: 1)) ms=\(When.ms(since: t0))")
            }
            done?()
        }
    }

    /// Top-down at city zoom, then a 3 s eased fly to z16.5, pitch 58°, bearing 25°.
    func flyIn(to c: CLLocationCoordinate2D, zoom: Double = 16.5, pitch: CGFloat = 58, bearing: Double = 25, seconds: Double = 3.0) {
        guard let m = view else { flog.error("[Flood] camera fly: no map"); return }
        m.setCamera(camera(center: c, zoom: 12, pitch: 0, heading: 0, in: m), animated: false)
        move(camera(center: c, zoom: zoom, pitch: pitch, heading: bearing, in: m), m, seconds: seconds, label: "fly-in")
    }

    /// Both routes (safe + shortest), tilted ~45°, heading along the trip (start at the bottom, destination up),
    /// all of it above the bottom card. The pitch is held (pitch-follows-zoom pauses) for the scene.
    /// `left`: extra room on the left (the open legend card sits bottom-left).
    func tiltRoute(_ r: RouteResult, pitch: CGFloat = 45, seconds: Double = 2.5, hold: TimeInterval = 120, left: CGFloat = 40) {
        guard let m = view, r.points.count >= 2 else { return }
        let all = r.points + (r.showsAlternative ? r.plainPoints : [])
        let lats = all.map(\.y), lons = all.map(\.x)
        let b = MLNCoordinateBounds(sw: .init(latitude: lats.min()!, longitude: lons.min()!), ne: .init(latitude: lats.max()!, longitude: lons.max()!))
        // padding: top buttons ~110, bottom route card + status ~330 (the tilt adds room at the top)
        let fit = m.cameraThatFitsCoordinateBounds(b, edgePadding: UIEdgeInsets(top: 110, left: left, bottom: 330, right: 40))
        let k = cos(r.from.y * .pi / 180)
        let heading = atan2((r.to.x - r.from.x) * k, r.to.y - r.from.y) * 180 / .pi
        fit.heading = (heading + 360).truncatingRemainder(dividingBy: 360)
        fit.pitch = pitch
        fit.altitude *= 1.15   // a little room for the perspective
        holdPitchUntil = Date().addingTimeInterval(hold)
        move(fit, m, seconds: seconds, label: "route both lines")
    }

    /// A short tilt-and-turn and back, to show the offline map is live.
    func alive(seconds: Double = 2.0) {
        guard let m = view else { return }
        let start = m.camera
        guard let there = start.copy() as? MLNMapCamera else { return }
        there.heading = start.heading + 30
        there.pitch = min(60, start.pitch + 10)
        move(there, m, seconds: seconds, label: "alive") { [weak self, weak m] in
            guard let self, let m else { return }
            self.move(start, m, seconds: seconds, label: "alive back")
        }
    }

    /// One scripted keyframe. Waits the move's duration itself (a newer move can cancel MapLibre's completion
    /// handler) and logs target vs reached camera. `fly` uses MapLibre's zoom-out arc (long jumps between cities).
    func keyframe(_ c: CLLocationCoordinate2D, zoom: Double, pitch: CGFloat, heading: Double, seconds: Double,
                  timing: CAMediaTimingFunctionName = .easeInEaseOut, fly: Bool = false, label: String) async {
        guard let m = view else { flog.error("[Flood] keyframe \(label, privacy: .public): no map"); return }
        holdPitchUntil = Date().addingTimeInterval(seconds + 20)   // pitch-follows-zoom stays off during a tour
        animating = true
        let t0 = Date()
        let cam = camera(center: c, zoom: zoom, pitch: pitch, heading: heading, in: m)
        if fly { m.fly(to: cam, withDuration: seconds, completionHandler: nil) }
        else { m.setCamera(cam, withDuration: seconds, animationTimingFunction: CAMediaTimingFunction(name: timing), completionHandler: nil) }
        try? await Task.sleep(for: .seconds(seconds))
        animating = false
        flog.notice("[Flood] keyframe \(label, privacy: .public) target=\(c.latitude, format: .fixed(precision: 5)),\(c.longitude, format: .fixed(precision: 5)) z=\(zoom, format: .fixed(precision: 1)) pitch=\(Double(pitch), format: .fixed(precision: 0)) heading=\(heading, format: .fixed(precision: 0)) got z=\(m.zoomLevel, format: .fixed(precision: 2)) pitch=\(m.camera.pitch, format: .fixed(precision: 1)) heading=\(m.camera.heading, format: .fixed(precision: 1)) ms=\(When.ms(since: t0))")
    }

    /// Distance in metres between two map points (for choosing fly vs pan).
    static func meters(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let k = cos(a.latitude * .pi / 180)
        return hypot((a.longitude - b.longitude) * 111_320 * k, (a.latitude - b.latitude) * 110_540)
    }

    var center: CLLocationCoordinate2D? { view?.centerCoordinate }
    var heading: Double { view?.camera.heading ?? 0 }

    /// After any zoom change (including a pinch), ease the pitch toward the zoom's pitch.
    func followZoom(_ m: MLNMapView) {
        guard !animating, Date() > holdPitchUntil else { return }
        let target = Self.pitch(forZoom: m.zoomLevel)
        guard abs(m.camera.pitch - target) > 4, let cam = m.camera.copy() as? MLNMapCamera else { return }
        cam.pitch = target
        animating = true
        m.setCamera(cam, withDuration: 0.35, animationTimingFunction: CAMediaTimingFunction(name: .easeOut)) { [weak self] in self?.animating = false }
    }
}
