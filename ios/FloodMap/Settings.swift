import SwiftUI

// Settings: my location, and what my agent may do. There is no account and no sign-in: in a flood nobody should
// meet a sign-in wall. Every phone is an anonymous Firebase user.

struct SettingsView: View {
    let store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var mesh = Mesh.shared
    @AppStorage(Appearance.key) private var appearance = Appearance.system.rawValue
    @State private var picking = false

    var body: some View {
        NavigationStack {
            Form {
                Group {
                Section {
                    LabeledContent("Now", value: store.spotLabel)
                    Button { picking = true } label: { Label("Enter an address", systemImage: "magnifyingglass") }
                    Button { store.spot = .gps } label: { Label("Use where I am", systemImage: "location.fill") }
                } header: { Text("My location") } footer: {
                    Text("Flood depth, shelters and routes are worked out for this place. Other agents never get it: they see an area about half a mile wide.")
                }

                Section {
                    Picker("Appearance", selection: $appearance) { ForEach(Appearance.allCases) { Text($0.label).tag($0.rawValue) } }
                } header: { Text("Look") } footer: {
                    Text("System follows the phone. The map switches with it next time it opens.")
                }

                Section {
                    Toggle("Join the agent mesh", isOn: Bindable(mesh).on)
                    Toggle("My agent may answer others from my reports", isOn: Bindable(mesh).shareReports)
                    LabeledContent("My agent", value: mesh.myId)
                } header: { Text("My agent") } footer: {
                    Text("Phone to phone over Wi-Fi and Bluetooth, no internet needed. Your agent passes on what you report, never your name or address.")
                }

                            }
                .listRowBackground(Color.card)
            }
            .scrollContentBackground(.hidden).background(Theme.bg)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $picking) { PlacePicker(store: store) }
        }
    }
}


// MARK: - Hands-free Settings checks (launch flags, same pattern as the other demo flags; nothing runs without them)
//
// FLOOD_DEMO_AGENT_ANSWERS=0|1        set "My agent may answer others from my reports" before the mesh starts
// FLOOD_DEMO_SETTINGS=1               open the Agents tab and the Settings sheet
// FLOOD_DEMO_SET_ADDRESS="500 …"      Settings > Enter an address > first result, then show the Depth tab
// FLOOD_DEMO_USE_GPS=1                "Use where I am"
enum SettingsDemo {
    @MainActor static func run(store: Store, tab setTab: (Int) -> Void) async {
        let env = ProcessInfo.processInfo.environment
        func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        if let v = env["FLOOD_DEMO_AGENT_ANSWERS"] {
            Mesh.shared.shareReports = v != "0"
            flog.notice("[Flood] settings demo: my agent may answer others = \(Mesh.shared.shareReports)")
        }
        let address = env["FLOOD_DEMO_SET_ADDRESS"] ?? ""
        guard env["FLOOD_DEMO_SETTINGS"] == "1" || !address.isEmpty || env["FLOOD_DEMO_USE_GPS"] == "1" else { return }
        await pause(2)
        setTab(4); await pause(1.2)
        Mesh.shared.demoShowSettings = true
        flog.notice("[Flood] settings demo: sheet opened, location now=\(Priv.place(store.spotLabel), privacy: .public)")
        await pause(3)
        if !address.isEmpty {
            let off = await Router.shared.find(address, limit: 5), tier = Router.shared.lastTier
            var pick: SearchItem? = nil, how = tier
            if let f = off.first, tier == "full" || tier == "street" || !store.online { pick = f }
            else if store.online, let on = await OnlineSearch.first(address, near: store.point) { pick = on; how = "online" }
            else { pick = off.first }
            if let item = pick {
                store.pinName = item.name
                store.spot = .pinned(.init(latitude: item.p.y, longitude: item.p.x))
                flog.notice("[Flood] settings demo: address q=\(Priv.q(address), privacy: .public) tier=\(how, privacy: .public) picked=\(Priv.q(item.name), privacy: .public)")
            } else { flog.error("[Flood] settings demo: address q=\(Priv.q(address), privacy: .public) found nothing") }
            await pause(3)
            Mesh.shared.demoShowSettings = false; await pause(1)
            setTab(1); await pause(6)                      // the Depth tab follows the new place
            flog.notice("[Flood] settings demo: depth tab shown for=\(Priv.place(store.spotLabel), privacy: .public)")
            setTab(4); await pause(1); Mesh.shared.demoShowSettings = true; await pause(2)
        }
        if env["FLOOD_DEMO_USE_GPS"] == "1" {
            store.spot = .gps
            await pause(3)
            flog.notice("[Flood] settings demo: use where I am -> \(Priv.place(store.spotLabel), privacy: .public)")
        }
        flog.notice("[Flood] settings demo done")
    }
}
