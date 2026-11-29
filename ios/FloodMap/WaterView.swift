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
                Text(d > 0.05 ? Depth.feet(d) : "Dry").font(.system(size: 56, weight: .black)).foregroundStyle(d > 0.05 ? Theme.water : .green)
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
                .frame(height: 280)
                .animation(.easeInOut(duration: 0.8), value: d ?? 0)
                .accessibilityHidden(true)
            if d != nil, let s {
                DisclosureGroup(isExpanded: $showMethod) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(s.method).font(.callout)
                        if !s.uncertainty.isEmpty { Text(s.uncertainty).font(.callout.weight(.semibold)).foregroundStyle(.yellow) }
                        Text("Source: \(s.source)\(s.asOf.map { " · \(When.short($0)) (\(When.age($0)))" } ?? "")").font(.caption).foregroundStyle(.secondary)
                    }.padding(.top, 6)
                } label: { Text("How we got this").font(.headline) }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.card, in: .rect(cornerRadius: 18))
    }
}

/// Person (5'9") and a sedan (4.8 ft tall, front view) on one feet scale, SF Symbols, with the water rising to
/// the depth. Car marks use the thresholds Depth.carLine already states (6 in, 1 ft, 2 ft of moving water).
struct WaterFigure: View {
    var depth: Double
    var known: Bool
    @State private var shown = 0.0
    @State private var phase = 0.0

    static let personFt = Depth.adultFt
    static let carFt = 4.8
    struct Mark: Hashable { let ft: Double; let text: String }
    static let carMarks = [Mark(ft: 0.5, text: "6 in · car stalls"), Mark(ft: 1, text: "1 ft · car floats"), Mark(ft: 2, text: "2 ft · car swept away")]

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let left: CGFloat = 38, bottom: CGFloat = 16, top: CGFloat = 10, labelW: CGFloat = 112
            let maxFt = max(7.0, min(depth + 1.5, 22))
            // feet -> points; shrink if person + car + labels would not fit across
            let ppfH = (h - top - bottom) / maxFt
            let widthFt = Self.personFt * 0.42 + Self.carFt * 1.2
            let ppf = min(ppfH, (w - left - labelW - 24) / widthFt)
            let groundY = h - bottom
            let personW = Self.personFt * 0.42 * ppf, carW = Self.carFt * 1.2 * ppf
            let personX = left + 6 + personW / 2
            let carX = personX + personW / 2 + 14 + carW / 2
            ZStack(alignment: .topLeading) {
                // feet scale
                ForEach(ticks(maxFt), id: \.self) { f in
                    Rectangle().fill(.white.opacity(0.10)).frame(width: w - left, height: 1)
                        .position(x: left + (w - left) / 2, y: groundY - f * ppf)
                    Text("\(Int(f)) ft").font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundStyle(.white.opacity(0.7))
                        .position(x: 17, y: groundY - f * ppf)
                }
                Image(systemName: "figure.stand").resizable().scaledToFit()
                    .frame(width: personW, height: Self.personFt * ppf)
                    .foregroundStyle(Color(white: 0.93))
                    .position(x: personX, y: groundY - Self.personFt * ppf / 2)
                Text("5'9\"").font(.caption2.weight(.bold)).foregroundStyle(.white.opacity(0.8))
                    .position(x: personX, y: groundY - Self.personFt * ppf - 8)
                Image(systemName: "car.fill").resizable().scaledToFit()
                    .frame(width: carW, height: Self.carFt * ppf)
                    .foregroundStyle(Color(red: 0.86, green: 0.26, blue: 0.22))
                    .position(x: carX, y: groundY - Self.carFt * ppf / 2)
                // car thresholds (from Depth.carLine)
                ForEach(Self.carMarks, id: \.self) { m in
                    Path { p in p.move(to: CGPoint(x: carX - carW / 2, y: groundY - m.ft * ppf)); p.addLine(to: CGPoint(x: carX + carW / 2 + 6, y: groundY - m.ft * ppf)) }
                        .stroke(.orange.opacity(0.9), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                    Text(m.text).font(.system(size: 10, weight: .bold)).foregroundStyle(.orange).lineLimit(1).fixedSize()
                        .frame(width: labelW, alignment: .leading)
                        .position(x: carX + carW / 2 + 10 + labelW / 2, y: groundY - m.ft * ppf)
                }
                if known && shown > 0.01 {
                    let wy = groundY - shown * ppf
                    Wave(phase: phase, amp: 3).fill(LinearGradient(colors: [Color(red: 0.3, green: 0.68, blue: 1).opacity(0.62), Color(red: 0.05, green: 0.25, blue: 0.6).opacity(0.82)], startPoint: .top, endPoint: .bottom))
                        .frame(width: w - left + 8, height: groundY - wy + 3)
                        .position(x: left - 4 + (w - left + 8) / 2, y: (wy + groundY) / 2 - 1.5)
                    Text(Depth.feet(depth)).font(.system(size: 22, weight: .black).monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 6).background(Color(red: 0.05, green: 0.3, blue: 0.7).opacity(0.85), in: .rect(cornerRadius: 6))
                        .position(x: w - 40, y: max(top + 12, wy - 16))
                }
                Rectangle().fill(Color(white: 0.3)).frame(width: w, height: bottom).position(x: w / 2, y: groundY + bottom / 2)
            }
        }
        .onAppear {
            shown = 0
            withAnimation(.easeOut(duration: 1.6)) { shown = depth }
            withAnimation(.linear(duration: 2.5).repeatForever(autoreverses: false)) { phase = 2 * .pi }
        }
        .onChange(of: depth) { _, d in withAnimation(.easeInOut(duration: 0.9)) { shown = d } }
    }

    func ticks(_ maxFt: Double) -> [Double] {
        let step = maxFt > 12 ? 4.0 : (maxFt > 8 ? 2.0 : 1.0)
        return stride(from: 0.0, through: maxFt, by: step).map { $0 }
    }
}

/// Water surface with a small travelling wave.
struct Wave: Shape {
    var phase: Double
    var amp: Double
    nonisolated var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }
    nonisolated func path(in r: CGRect) -> Path {
        var p = Path()
        let len = max(40, r.width / 5)
        p.move(to: CGPoint(x: 0, y: amp))
        var x: CGFloat = 0
        while x <= r.width {
            p.addLine(to: CGPoint(x: x, y: amp + amp * sin(Double(x / len) * 2 * .pi + phase)))
            x += 4
        }
        p.addLine(to: CGPoint(x: r.width, y: r.height)); p.addLine(to: CGPoint(x: 0, y: r.height)); p.closeSubpath()
        return p
    }
}
