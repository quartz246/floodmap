import SwiftUI

// One-hand, big-target pieces for people under stress: one primary action, big type, details behind a tap.

/// Full-width primary button, 60 pt tall.
struct BigButton: View {
    let title: String
    let icon: String
    var color: Color = Theme.orange
    var busy = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if busy { ProgressView().tint(.white) } else { Image(systemName: icon) }
                Text(title)
            }
            .font(.title2.weight(.heavy)).frame(maxWidth: .infinity, minHeight: 60)
            .foregroundStyle(.white).background(color, in: .rect(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

/// Secondary button, 52 pt tall.
struct SecondButton: View {
    let title: String
    let icon: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.title3.weight(.bold)).frame(maxWidth: .infinity, minHeight: 52)
                .background(Color.card, in: .rect(cornerRadius: 14)).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// "Get me to safety": nearest safe shelter by flood-avoiding route (open > designated, flood-zone sites skipped
/// under a warning), then the route card with the big Google Maps button.
enum Safety {
    @MainActor static func go(_ store: Store) async {
        guard let p = store.point else { flog.error("[Flood] get me to safety: no location"); return }
        let mode = RouteMode.preferred
        flog.notice("[Flood] get me to safety tapped from \(Priv.place(store.spotLabel), privacy: .public) mode=\(mode.rawValue, privacy: .public)")
        await Router.shared.routeToNearestShelter(from: p, fromName: store.spotLabel, mode: mode)
    }
}

struct SafetyActions: View {
    let store: Store
    var afterRoute: () -> Void = {}
    @State private var busy = false
    @State private var choose = false
    var body: some View {
        VStack(spacing: 10) {
            BigButton(title: "Get me to safety", icon: "figure.run", color: Theme.orange, busy: busy) {
                busy = true
                Task { await Safety.go(store); busy = false; if Router.shared.current != nil { afterRoute() } }
            }
            .disabled(store.point == nil)
            SecondButton(title: "Choose destination", icon: "magnifyingglass") { choose = true }
        }
        .sheet(isPresented: $choose) { RouteSheet(store: store) }
    }
}

/// The big answer first: depth + the person graphic. Method, scenarios and uncertainty behind "Details".
struct DepthHero: View {
    let report: FloodReport
    @Binding var kind: ScenarioKind
    @State private var details = false
    var body: some View {
        let s = report.scenario(kind)
        let d = s?.depthFt
        VStack(alignment: .leading, spacing: 8) {
            if let d {
                Text(d > 0.05 ? "\(Depth.feet(d)) · \(Depth.band(d).lowercased())" : "Dry here")
                    .font(.system(size: 40, weight: .black)).minimumScaleFactor(0.6).lineLimit(2)
                    .foregroundStyle(d > 0.05 ? Color(uiColor: Palette.forecastBlue) : .green)
            } else {
                let outside = kind == .base && (report.zone?.risk == .moderate || report.zone?.risk == .minimal)
                Text(outside ? "Outside the 1% flood zone" : "No depth estimate here").font(.title.weight(.heavy))
                if outside, let why = s?.method { Text(why).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Text(shortTitle(kind)).font(.title3.weight(.semibold)).foregroundStyle(.secondary)
            WaterFigure(depth: max(0, d ?? 0), known: d != nil)
                .frame(height: 260)
                .animation(.easeInOut(duration: 0.8), value: d ?? 0)
                .accessibilityHidden(true)
            Button { details.toggle() } label: {
                Label(details ? "Hide details" : "Details", systemImage: details ? "chevron.up" : "chevron.down")
                    .font(.headline).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if details { WaterCard(report: report, kind: $kind) }
        }
        .padding(14).background(Color.card, in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .combine)
    }
    func shortTitle(_ k: ScenarioKind) -> String {
        switch k {
        case .base: "100-year flood"
        case .forecast: "Forecast crest"
        case .now: "Water level now"
        case .record: "Record flood"
        }
    }
}

/// One line: place · zone · data age. Tap for the full detail (the honesty text stays one tap away).
struct StatusLine<Detail: View>: View {
    let text: String
    @ViewBuilder var detail: () -> Detail
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { open.toggle() } label: {
                HStack {
                    Text(text).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                    Spacer()
                    Image(systemName: open ? "chevron.down" : "chevron.up").font(.footnote).foregroundStyle(.secondary)
                }
                .frame(minHeight: 34).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if open { detail() }
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .background(.ultraThinMaterial, in: .rect(cornerRadius: 14))
    }
}

/// Bold the first number-with-unit in an answer ("4.5 ft", "0.88 mi", "9 ft").
func boldKeyNumber(_ s: String) -> AttributedString {
    var a = AttributedString(s)
    if let r = s.range(of: #"\d+(\.\d+)?\s?(ft|in|mi|min)\b"#, options: .regularExpression),
       let ar = Range(r, in: a) {
        a[ar].font = .title.weight(.heavy)
    }
    return a
}
