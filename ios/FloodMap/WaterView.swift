import SwiftUI

/// "Water vs person": a 5'9" adult, a car and a doorway, drawn to scale, with the water level for the chosen scenario.
struct WaterCard: View {
    let report: FloodReport
    @Binding var kind: ScenarioKind
    @State private var showMethod = false

    var body: some View {
        let s = report.scenario(kind)
        let d = s?.depthFt
        VStack(alignment: .leading, spacing: 12) {
            Text("How deep could it get here?").font(.headline).foregroundStyle(.secondary)
            Picker("Scenario", selection: $kind) {
                ForEach(ScenarioKind.allCases) { k in Text(k.tab).tag(k) }
            }
            .pickerStyle(.segmented)
            .onChange(of: kind) { _, k in
                let sc = report.scenario(k)
                flog.notice("[Flood] water scenario \(k.rawValue, privacy: .public) depth=\(sc?.depthFt.map { String(format: "%.2f", $0) } ?? "none", privacy: .public) water=\(sc?.waterNAVD.map { String(format: "%.2f", $0) } ?? "-", privacy: .public)")
            }
            Text(s?.title ?? "").font(.subheadline.weight(.semibold))
            if let d {
                Text(d > 0.05 ? Depth.feet(d) : "Dry").font(.system(size: 56, weight: .black)).foregroundStyle(d > 0.05 ? Color.cyan : .green)
                    .accessibilityLabel(Depth.phrase(d))
                Text(d > 0.05 ? Depth.onAdult(d).prefix(1).uppercased() + String(Depth.onAdult(d).dropFirst()) + " (5'9\")" : "Water stays \(Depth.feet(-d)) below this spot")
                    .font(.title2.weight(.bold))
                if let car = Depth.carLine(d) { Label(car, systemImage: "car.side.fill").font(.headline).foregroundStyle(.orange) }
                if d >= Depth.doorFt { Label("Over the top of a doorway (6'8\")", systemImage: "door.left.hand.closed").font(.headline).foregroundStyle(.orange) }
            } else {
                Text("No depth for this scenario").font(.title2.weight(.bold))
                Text(s?.method ?? "").font(.body).foregroundStyle(.secondary)
            }
            WaterFigure(depth: max(0, d ?? 0), known: d != nil)
                .frame(height: 300)
                .animation(.easeInOut(duration: 0.8), value: d ?? 0)
                .accessibilityHidden(true)
            if d != nil, let s {
                DisclosureGroup(isExpanded: $showMethod) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(s.method).font(.callout)
                        if !s.uncertainty.isEmpty { Text(s.uncertainty).font(.callout.weight(.semibold)).foregroundStyle(.yellow) }
                        Text("Source: \(s.source)\(s.asOf.map { " · \(When.short($0)) (\(When.age($0)))" } ?? "")").font(.caption).foregroundStyle(.secondary)
                    }.padding(.top, 6)
                } label: { Text("How this is worked out, and how sure it is").font(.headline) }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.card, in: .rect(cornerRadius: 18))
    }
}

/// Drawn with Canvas; depth animates because the view is Animatable.
struct WaterFigure: View, Animatable {
    var depth: Double
    var known: Bool
    nonisolated var animatableData: Double {
        get { depth }
        set { depth = newValue }
    }

    var body: some View {
        Canvas { ctx, size in
            let maxFt = max(8.0, min(depth + 1.5, 22))
            let top: CGFloat = 14, bottom: CGFloat = 26
            let ppf = (size.height - top - bottom) / maxFt          // points per foot
            let groundY = size.height - bottom
            func y(_ ft: Double) -> CGFloat { groundY - ft * ppf }

            // ground
            ctx.fill(Path(CGRect(x: 0, y: groundY, width: size.width, height: bottom)), with: .color(Color(white: 0.28)))

            // doorway 6'8" x 3'
            let doorW = min(3 * ppf, size.width * 0.15), doorX: CGFloat = 40
            ctx.stroke(Path(CGRect(x: doorX, y: y(Depth.doorFt), width: doorW, height: Depth.doorFt * ppf)), with: .color(.brown), lineWidth: 4)
            ctx.fill(Path(ellipseIn: CGRect(x: doorX + doorW - 0.5 * ppf, y: y(3.2), width: 0.25 * ppf, height: 0.25 * ppf)), with: .color(.brown))

            // person 5'9"
            let px = size.width * 0.40
            person(ctx, x: px, ppf: ppf, groundY: groundY)

            // car: heights to scale (sedan ~4.8 ft, wheels ~2 ft); length shortened to fit the screen
            let carL = min(14 * ppf, size.width * 0.31), carX = size.width * 0.67
            car(ctx, x: carX, len: carL, ppf: ppf, groundY: groundY)

            // water
            if known && depth > 0.01 {
                let wy = y(depth)
                var wave = Path()
                wave.move(to: CGPoint(x: 0, y: wy))
                let step: CGFloat = 18
                var x: CGFloat = 0
                while x < size.width {
                    wave.addQuadCurve(to: CGPoint(x: x + step, y: wy), control: CGPoint(x: x + step / 2, y: wy - 4))
                    x += step
                }
                wave.addLine(to: CGPoint(x: size.width, y: groundY))
                wave.addLine(to: CGPoint(x: 0, y: groundY))
                wave.closeSubpath()
                ctx.fill(wave, with: .linearGradient(Gradient(colors: [Color(red: 0.25, green: 0.65, blue: 1).opacity(0.75), Color(red: 0.05, green: 0.25, blue: 0.6).opacity(0.85)]),
                                                     startPoint: CGPoint(x: 0, y: wy), endPoint: CGPoint(x: 0, y: groundY)))
                var line = Path(); line.move(to: CGPoint(x: 0, y: wy)); line.addLine(to: CGPoint(x: size.width, y: wy))
                ctx.stroke(line, with: .color(.cyan), lineWidth: 2)
            }

            // body markers next to the person
            // Every landmark gets a tick; a label is skipped when it would overlap the one below it.
            var lastLabelY = CGFloat.infinity
            for m in Depth.marks {
                let yy = y(m.ft)
                var p = Path(); p.move(to: CGPoint(x: px - 0.9 * ppf, y: yy)); p.addLine(to: CGPoint(x: px + 1.3 * ppf, y: yy))
                ctx.stroke(p, with: .color(.white.opacity(0.55)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                if lastLabelY - yy >= 11 {
                    ctx.draw(Text(m.name).font(.system(size: 11, weight: .bold)).foregroundStyle(.white), at: CGPoint(x: px + 1.35 * ppf, y: yy), anchor: .leading)
                    lastLabelY = yy
                }
            }
            // car floats at ~1 ft
            let fy = y(1)
            var fp = Path(); fp.move(to: CGPoint(x: carX - 6, y: fy)); fp.addLine(to: CGPoint(x: carX + carL + 6, y: fy))
            ctx.stroke(fp, with: .color(.orange.opacity(0.9)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            ctx.draw(Text("1 ft: car floats").font(.system(size: 12, weight: .bold)).foregroundStyle(.orange), at: CGPoint(x: carX + carL / 2, y: fy - 9), anchor: .center)

            // ruler on the left edge
            let rx: CGFloat = 30
            var r = Path(); r.move(to: CGPoint(x: rx, y: groundY)); r.addLine(to: CGPoint(x: rx, y: y(maxFt)))
            ctx.stroke(r, with: .color(.white.opacity(0.6)), lineWidth: 1)
            let stepFt = maxFt > 12 ? 4.0 : 2.0
            var f = 0.0
            while f <= maxFt {
                var t = Path(); t.move(to: CGPoint(x: rx, y: y(f))); t.addLine(to: CGPoint(x: rx + 6, y: y(f)))
                ctx.stroke(t, with: .color(.white.opacity(0.6)), lineWidth: 1)
                ctx.draw(Text("\(Int(f)) ft").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.8)), at: CGPoint(x: rx - 3, y: y(f)), anchor: .trailing)
                f += stepFt
            }
            ctx.draw(Text("ground").font(.system(size: 12, weight: .bold)).foregroundStyle(.white.opacity(0.8)), at: CGPoint(x: 40, y: groundY + 13), anchor: .leading)
        }
    }

    private func person(_ ctx: GraphicsContext, x: CGFloat, ppf: CGFloat, groundY: CGFloat) {
        func y(_ ft: Double) -> CGFloat { groundY - ft * ppf }
        let c = GraphicsContext.Shading.color(Color(white: 0.92))
        let headD = 0.78 * ppf
        ctx.fill(Path(ellipseIn: CGRect(x: x - headD / 2, y: y(Depth.adultFt), width: headD, height: headD)), with: c)
        // neck + torso
        ctx.fill(Path(roundedRect: CGRect(x: x - 0.12 * ppf, y: y(5.0), width: 0.24 * ppf, height: 0.2 * ppf), cornerRadius: 2), with: c)
        ctx.fill(Path(roundedRect: CGRect(x: x - 0.7 * ppf, y: y(4.85), width: 1.4 * ppf, height: 1.95 * ppf), cornerRadius: 0.3 * ppf), with: c)
        // arms
        for s in [-1.0, 1.0] {
            var a = Path()
            a.move(to: CGPoint(x: x + s * 0.72 * ppf, y: y(4.65)))
            a.addLine(to: CGPoint(x: x + s * 0.95 * ppf, y: y(2.6)))
            ctx.stroke(a, with: c, style: StrokeStyle(lineWidth: 0.32 * ppf, lineCap: .round))
        }
        // legs
        for s in [-1.0, 1.0] {
            var l = Path()
            l.move(to: CGPoint(x: x + s * 0.33 * ppf, y: y(2.95)))
            l.addLine(to: CGPoint(x: x + s * 0.4 * ppf, y: y(0.12)))
            ctx.stroke(l, with: c, style: StrokeStyle(lineWidth: 0.42 * ppf, lineCap: .round))
        }
        ctx.draw(Text("5'9\"").font(.system(size: 12, weight: .heavy)).foregroundStyle(.white), at: CGPoint(x: x, y: y(Depth.adultFt) - 9), anchor: .center)
    }

    private func car(_ ctx: GraphicsContext, x: CGFloat, len: CGFloat, ppf: CGFloat, groundY: CGFloat) {
        func y(_ ft: Double) -> CGFloat { groundY - ft * ppf }
        let body = Color(red: 0.85, green: 0.2, blue: 0.2)
        ctx.fill(Path(roundedRect: CGRect(x: x, y: y(3.1), width: len, height: 2.2 * ppf), cornerRadius: 0.5 * ppf), with: .color(body))
        var cabin = Path()
        cabin.move(to: CGPoint(x: x + len * 0.22, y: y(3.1)))
        cabin.addLine(to: CGPoint(x: x + len * 0.34, y: y(4.75)))
        cabin.addLine(to: CGPoint(x: x + len * 0.70, y: y(4.75)))
        cabin.addLine(to: CGPoint(x: x + len * 0.82, y: y(3.1)))
        cabin.closeSubpath()
        ctx.fill(cabin, with: .color(body.opacity(0.85)))
        let wd = 2.1 * ppf
        for fx in [0.2, 0.8] {
            ctx.fill(Path(ellipseIn: CGRect(x: x + len * fx - wd / 2, y: groundY - wd, width: wd, height: wd)), with: .color(Color(white: 0.1)))
            ctx.fill(Path(ellipseIn: CGRect(x: x + len * fx - wd / 4, y: groundY - wd * 0.75, width: wd / 2, height: wd / 2)), with: .color(Color(white: 0.6)))
        }
    }
}
