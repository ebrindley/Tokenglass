import AppKit
import ServiceManagement
import SwiftUI
import TokenglassKit

extension Prefs {
    static let refreshMinutes = "refreshMinutes"
    static let lowPercent = "lowPercent"
    static let notify = "notify"
    static let postedAlerts = "postedAlerts"
    static let hiddenProviders = "hiddenProviders"
    static let providerOrder = "providerOrder"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            showPercent: true, refreshMinutes: 5, lowPercent: 25, notify: true,
            hiddenProviders: [String](), providerOrder: ProviderID.defaultCardOrder.map(\.rawValue), autoUpdate: true,
        ])
    }

    /// Pushes the saved settings into the engine.
    @MainActor
    static func apply(to engine: UsageEngine) {
        let defaults = UserDefaults.standard
        let hidden = Set((defaults.stringArray(forKey: hiddenProviders) ?? []).compactMap(ProviderID.init(rawValue:)))
        let enabled = Set(ProviderID.allCases).subtracting(hidden)
        if engine.enabled != enabled { engine.enabled = enabled }
        let order = ProviderID.ordered(defaults.stringArray(forKey: providerOrder) ?? [])
        if engine.order != order { engine.order = order }
        var policy = engine.policy
        policy.refreshInterval = TimeInterval(max(1, defaults.integer(forKey: refreshMinutes)) * 60)
        policy.lowThreshold = Double(defaults.integer(forKey: lowPercent)) / 100
        if engine.policy != policy { engine.policy = policy }
    }
}

struct SettingsView: View {
    let engine: UsageEngine
    @AppStorage(Prefs.refreshMinutes) private var refreshMinutes = 5
    @AppStorage(Prefs.lowPercent) private var lowPercent = 25
    @AppStorage(Prefs.notify) private var notify = true
    @AppStorage(Prefs.showPercent) private var showPercent = true
    @State private var hidden: Set<String> = Set(UserDefaults.standard.stringArray(forKey: Prefs.hiddenProviders) ?? [])
    @State private var order = ProviderID.ordered(UserDefaults.standard.stringArray(forKey: Prefs.providerOrder) ?? [])
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    @AppStorage(Prefs.autoUpdate) private var autoUpdate = true
    private var updates = AppUpdates.shared

    init(engine: UsageEngine) { self.engine = engine }

    var body: some View {
        Form {
            Section("Usage") {
                Picker("Check every", selection: $refreshMinutes) {
                    ForEach([2, 5, 10, 15, 30], id: \.self) { Text("\($0) minutes").tag($0) }
                }
                // Stored as the share left; shown as the share used, like the cards.
                Picker("Warn at", selection: $lowPercent) {
                    ForEach([40, 30, 25, 20, 15, 10], id: \.self) { Text("\(100 - $0)% used").tag($0) }
                }
                Toggle("Notify at 90% used and when a limit is reached", isOn: $notify)
            }
            Section("Providers") {
                // A List inside the Section: the grouped Form does not offer drag-to-reorder.
                List {
                    ForEach(order) { id in
                        providerRow(id)
                            .frame(height: Self.providerRowHeight)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets())
                    }
                    .onMove { source, destination in
                        order.move(fromOffsets: source, toOffset: destination)
                        UserDefaults.standard.set(order.map(\.rawValue), forKey: Prefs.providerOrder)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .scrollDisabled(true)
                .environment(\.defaultMinListRowHeight, Self.providerRowHeight)
                .frame(height: Self.providerRowHeight * CGFloat(order.count))
                Text("Drag to change the order of the cards.")
                    .font(.subheadline).foregroundStyle(.secondary)
                ForEach(order.filter(needsCommandLineTool)) { id in
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(id.displayName) is installed, but Tokenglass needs its command-line tool to show usage.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                        Link("Install", destination: id.commandLineSetupURL).font(.subheadline)
                    }
                }
                Text("Tools that aren't installed stay hidden either way.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Section("Appearance") {
                Toggle("Show percent or countdown next to the menu bar icon", isOn: $showPercent)
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enable in setLaunchAtLogin(enable) }
                if let loginError {
                    Text(loginError).font(.subheadline).foregroundStyle(.red)
                }
            }
            Section("Updates") {
                if updates.enabled {
                    Toggle("Install updates automatically", isOn: $autoUpdate)
                    HStack {
                        Text(updates.summary).font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                        if updates.available != nil, !autoUpdate {
                            Button("Install") { Task { await updates.install() } }
                                .disabled(updates.state == .checking)
                        }
                        Button("Check Now") { Task { await updates.check(userInitiated: true) } }
                            .disabled(updates.state == .checking || updates.state == .installing)
                    }
                } else {
                    Text("Updates are off in development builds.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Every row is one line high so the list, which cannot scroll, always fits.
    private static let providerRowHeight: CGFloat = 30

    private func providerRow(_ id: ProviderID) -> some View {
        HStack {
            Toggle(isOn: Binding(
                get: { !hidden.contains(id.rawValue) },
                set: { shown in
                    if shown { hidden.remove(id.rawValue) } else { hidden.insert(id.rawValue) }
                    UserDefaults.standard.set(hidden.sorted(), forKey: Prefs.hiddenProviders)
                }
            )) {
                Label { Text(id.displayName) } icon: { ProviderLogo(id: id, size: 14) }
            }
            Spacer()
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
        }
    }

    private func needsCommandLineTool(_ id: ProviderID) -> Bool {
        guard let snapshot = engine.snapshots[id] else { return false }
        return snapshot.desktopApp && !snapshot.available
    }

    private func setLaunchAtLogin(_ enable: Bool) {
        do {
            if enable { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = "Could not change this: \(error.localizedDescription)"
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}
