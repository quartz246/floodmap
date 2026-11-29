import SwiftUI

/// Live tab: NWS alerts, gauges near the spot, tide stations, shelters, data ages, safety and sources.
struct LiveView: View {
    let store: Store
    @State private var gauge: Gauge?
    @State private var shelter: Shelter?

    var body: some View {
        NavigationStack {
            List {
                Group {
                Section {
                    Button { Live.refreshAll(store, reason: "button") } label: {
                        Label(store.online ? "Refresh now" : "Offline · saved data", systemImage: store.online ? "arrow.clockwise" : "wifi.slash")
                            .font(.headline)
                    }
                    .disabled(!store.online)
                    if let t = Live.lastRefresh { Text("\(Live.lastResult) · \(When.short(t))").font(.footnote).foregroundStyle(.secondary) }
                }

                Section {
                    Button { DemoPrompt.shared.showSaved = true } label: {
                        Label("Saved for offline", systemImage: "internaldrive").font(.headline)
                    }
                }

                Section("Offline county packs") {
                    let pm = PackManager.shared
                    if pm.installed.isEmpty { Text("No packs downloaded. Built-in areas work offline.").font(.subheadline) }
                    ForEach(pm.installed.values.sorted { $0.fips < $1.fips }, id: \.fips) { m in
                        Text("\(m.name) · v\(m.version) · \(m.total_bytes / 1024) KB · built \(String(m.built_at.prefix(10)))").font(.subheadline)
                    }
                    if !pm.downloading.isEmpty { ProgressView("Downloading \(pm.downloading.sorted().joined(separator: ", "))…") }
                    if !pm.lastNote.isEmpty { Text(pm.lastNote).font(.caption).foregroundStyle(.secondary) }
                    Button("Update packs now") { pm.refresh(reason: "button", force: true) }.disabled(!store.online)
                    Button("Check saved places for warnings") { Task { await Watcher.shared.check(reason: "button") } }
                }

                Section("NWS alerts · NJ + PA") {
                    let all = store.activeAlerts.sorted { ($0.isFlood ? 0 : 1, $0.event) < ($1.isFlood ? 0 : 1, $1.event) }
                    if all.isEmpty { Text("No active alerts.").font(.body) }
                    ForEach(all) { a in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(a.event).font(.headline).foregroundStyle(a.isFlood ? Color.warn : .primary)
                            Text(a.area).font(.subheadline).lineLimit(2)
                            Text("\(a.sender) · until \(a.endDate.map(When.short) ?? "?")").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    age(store.alerts?.fetched, store.alerts?.origin.rawValue, store.alerts?.value.source)
                }

                if let r = store.report, !r.gauges.isEmpty {
                    Section("River & tide gauges near \(store.spotLabel)") {
                        ForEach(r.gauges, id: \.gauge.lid) { n in
                            Button { gauge = n.gauge } label: { GaugeRow(n: n) }.buttonStyle(.plain)
                        }
                        age(store.gauges?.fetched, store.gauges?.origin.rawValue, store.gauges?.value.source)
                    }
                }

                if let t = store.tides?.value.stations, !t.isEmpty {
                    Section("Tide stations (NOAA CO-OPS, NAVD88)") {
                        ForEach(t) { TideRow(s: $0) }
                        age(store.tides?.fetched, store.tides?.origin.rawValue, store.tides?.value.source)
                    }
                }

                Section("Shelters nearest \(store.spotLabel)") {
                    let open = store.shelters?.value.open_now ?? 0
                    Text(open > 0 ? "\(open) shelters reported OPEN by FEMA in the demo areas." : "FEMA reports no open shelters in the demo areas. Buildings below are designated shelters, not confirmed open: check local news or call 211.")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(open > 0 ? .green : .orange)
                    ForEach(store.nearestShelters(6), id: \.0.id) { pair in
                        let (s, m) = pair
                        Button { shelter = s } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack { Image(systemName: "house.fill").foregroundStyle(s.open ? .green : .gray); Text(s.title).font(.headline) }
                                Text("\(Geo.miles(m)) · \(s.addressLine)").font(.subheadline)
                                if s.inFloodplain { Text("In a FEMA flood / surge area").font(.caption.weight(.bold)).foregroundStyle(.orange) }
                            }
                        }.buttonStyle(.plain)
                    }
                    age(store.shelters?.fetched, store.shelters?.origin.rawValue, store.shelters?.value.source)
                }

                Section("Data on this phone") {
                    ForEach(store.ages) { a in
                        VStack(alignment: .leading) {
                            Text(a.what).font(.headline)
                            Text("\(a.date.map { "\(When.short($0)) (\(When.age($0)))" } ?? "unknown") · \(a.origin)").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    if let m = store.manifest { Text("Offline pack: \(m.files.count) files, \(String(format: "%.1f", m.total_mb)) MB · \(m.regions.map(\.name).joined(separator: ", "))").font(.footnote) }
                }

                if let g = store.guidance {
                    Section("Flood safety") {
                        ForEach(g.all, id: \.self) { Text($0).font(.body) }
                        Text(g.source).font(.caption).foregroundStyle(.secondary)
                    }
                }

                Section("Sources") {
                    Text("Flood zones + BFE lines: FEMA National Flood Hazard Layer").font(.callout)
                    Text("Ground: USGS 3D Elevation Program (EPQS point query when online)").font(.callout)
                    Text("Alerts: NWS api.weather.gov · Gauges: NOAA NWPS · Tides: NOAA CO-OPS").font(.callout)
                    Text("Shelters: FEMA ESF#6 Shelter System · Offline base map: US Census TIGERweb").font(.callout)
                }
                            }
                .listRowBackground(Color.card)
            }
            .scrollContentBackground(.hidden).background(Theme.bg)
            .navigationTitle("Live")
            .sheet(item: $gauge) { GaugeSheet(gauge: $0) }
            .sheet(item: $shelter) { s in ShelterSheet(shelter: s, from: store.point) }
        }
    }

    @ViewBuilder func age(_ d: Date?, _ origin: String?, _ source: String?) -> some View {
        Text("\(source ?? "") · \(d.map { "as of \(When.short($0)) (\(When.age($0)))" } ?? "age unknown") · \(origin ?? "")")
            .font(.caption).foregroundStyle(.secondary)
    }
}

struct GaugeRow: View {
    let n: GaugeNear
    static func nowLine(_ g: Gauge, _ o: TV) -> String {
        let stage: String = g.categories.minor.map { " (flood stage " + String(format: "%.1f", $0) + ")" } ?? ""
        let age: String = o.date.map { When.age($0) } ?? ""
        return "Now " + String(format: "%.1f", o.v) + " ft" + stage + " · " + age
    }
    static func crestLine(_ g: Gauge, _ c: TV) -> String {
        let when: String = c.date.map { When.short($0) } ?? ""
        return "Forecast crest " + String(format: "%.1f", c.v) + " ft " + when + " · " + g.category(of: c.v).label
    }
    var body: some View {
        let g = n.gauge, cat = g.worst
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 4).fill(Color(uiColor: Palette.category(cat))).frame(width: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text(g.name).font(.headline)
                Text("\(Geo.miles(n.meters)) away · \(cat.label)").font(.subheadline.weight(.semibold)).foregroundStyle(Color(uiColor: Palette.category(cat)))
                if let o = g.latest { Text(Self.nowLine(g, o)).font(.subheadline) }
                if let c = g.crest() { Text(Self.crestLine(g, c)).font(.subheadline) }
            }
        }
    }
}

struct TideRow: View {
    let s: TideStation
    static func waterLine(_ o: TV, _ c: FloodCategory) -> String {
        let age: String = o.date.map { When.age($0) } ?? ""
        return "Water " + String(format: "%.2f", o.v) + " ft NAVD88 · " + c.label + " · " + age
    }
    static func highLine(_ h: HiLo) -> String {
        let when: String = h.date.map { When.short($0) } ?? h.t
        return "Next high tide (astronomical prediction) " + String(format: "%.1f", h.v) + " ft at " + when
    }
    static func thresholdLine(_ minor: Double, _ moderate: Double?) -> String {
        let mod: String = moderate.map { String(format: "%.1f", $0) } ?? "?"
        return "NWS minor flooding at " + String(format: "%.1f", minor) + " ft, moderate " + mod
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(s.name).font(.headline)
            if let o = s.observed.last {
                let c = s.category(o.v)
                Text(Self.waterLine(o, c)).font(.subheadline).foregroundStyle(Color(uiColor: Palette.category(c)))
            } else if let e = s.error { Text(e).font(.subheadline) }
            if let h = s.nextHigh { Text(Self.highLine(h)).font(.subheadline) }
            if let m = s.thresholds_navd88["nws_minor"] { Text(Self.thresholdLine(m, s.thresholds_navd88["nws_moderate"])).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
