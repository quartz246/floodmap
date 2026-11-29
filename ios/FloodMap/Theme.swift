import SwiftUI

/// HighGround look (owner-approved mockups, Nov 28): high-visibility emergency gear. One brand colour, safety orange, on
/// ink navy and warm white. Blue is only for water on the map. The yellow OFFLINE banner stays.
enum Theme {
    static let ink = Color(red: 0x14 / 255, green: 0x21 / 255, blue: 0x3D / 255)
    static let ink2 = Color(red: 0x1E / 255, green: 0x2E / 255, blue: 0x52 / 255)
    static let orange = Color(red: 1, green: 0x5A / 255, blue: 0x1F / 255)
    static let warm = Color(red: 0xFB / 255, green: 0xF7 / 255, blue: 0xF1 / 255)
    static let sand = Color(red: 0xEF / 255, green: 0xE8 / 255, blue: 0xDD / 255)
    static let muted = Color(red: 0x5B / 255, green: 0x64 / 255, blue: 0x78 / 255)
    static let water = Color(red: 0x2D / 255, green: 0x7F / 255, blue: 0xF9 / 255)
    static let sos = Color(red: 0xE5 / 255, green: 0x25 / 255, blue: 0x2A / 255)
    static let offline = Color(red: 1, green: 0xD6 / 255, blue: 0x0A / 255)
    static let safe = Color(red: 0x1F / 255, green: 0x9D / 255, blue: 0x55 / 255)
    /// One colour per other agent, in the order they first speak.
    static let agents: [Color] = [Color(red: 0x7B / 255, green: 0x61 / 255, blue: 1), safe, Color(red: 0xC2 / 255, green: 0x41 / 255, blue: 0x0C / 255),
                                  Color(red: 0x0E / 255, green: 0x7C / 255, blue: 0x86 / 255), Color(red: 0xB4 / 255, green: 0x23 / 255, blue: 0x8A / 255)]
    /// Heavy, condensed headline type.
    static func headline(_ size: CGFloat) -> Font { .system(size: size, weight: .heavy).width(.condensed) }
}

/// The walk on a small map: the safe route (orange with a white casing), the plain shortest way (red dashes), start and shelter.
struct RouteThumb: View {
    let route: RouteResult
    var body: some View {
        Canvas { ctx, size in
            let all = route.points + route.plainPoints
            guard all.count > 1 else { return }
            let xs = all.map(\.x), ys = all.map(\.y)
            let minX = xs.min()!, maxX = xs.max()!, minY = ys.min()!, maxY = ys.max()!
            let k = cos(((minY + maxY) / 2) * .pi / 180)                    // degrees of longitude are shorter
            let w = max((maxX - minX) * k, 1e-6), h = max(maxY - minY, 1e-6), pad: CGFloat = 22
            let s = min((size.width - pad * 2) / w, (size.height - pad * 2) / h)
            let ox = (size.width - w * s) / 2, oy = (size.height - h * s) / 2
            func p(_ q: Pt) -> CGPoint { CGPoint(x: ox + (q.x - minX) * k * s, y: oy + (maxY - q.y) * s) }
            func path(_ pts: [Pt]) -> Path { var pa = Path(); pa.addLines(pts.map(p)); return pa }
            // street grid hint
            var grid = Path()
            for i in stride(from: 0.0, through: size.width, by: 46) { grid.move(to: CGPoint(x: i, y: 0)); grid.addLine(to: CGPoint(x: i, y: size.height)) }
            for j in stride(from: 0.0, through: size.height, by: 46) { grid.move(to: CGPoint(x: 0, y: j)); grid.addLine(to: CGPoint(x: size.width, y: j)) }
            ctx.stroke(grid, with: .color(.white.opacity(0.9)), lineWidth: 5)
            if route.plainPoints.count > 1 { ctx.stroke(path(route.plainPoints), with: .color(Theme.sos), style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [7, 7])) }
            ctx.stroke(path(route.points), with: .color(.white), style: StrokeStyle(lineWidth: 11, lineCap: .round, lineJoin: .round))
            ctx.stroke(path(route.points), with: .color(Theme.orange), style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
            if let a = route.points.first.map(p) { ctx.fill(Path(ellipseIn: CGRect(x: a.x - 8, y: a.y - 8, width: 16, height: 16)), with: .color(Theme.ink)) }
            if let b = route.points.last.map(p) {
                ctx.fill(Path(ellipseIn: CGRect(x: b.x - 13, y: b.y - 13, width: 26, height: 26)), with: .color(.white))
                ctx.fill(Path(ellipseIn: CGRect(x: b.x - 10, y: b.y - 10, width: 20, height: 20)), with: .color(Theme.safe))
            }
        }
        .background(Color(red: 0.90, green: 0.93, blue: 0.96))
    }
}
