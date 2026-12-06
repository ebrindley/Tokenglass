import AppKit
import ServiceManagement
import SwiftUI
import TokenglassKit

extension Prefs {
    static let refreshMinutes = "refreshMinutes"
    static let lowPercent = "lowPercent"
    static let notify = "notify"
    static let hiddenProviders = "hiddenProviders"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            showPercent: true, refreshMinutes: 5, lowPercent: 20, notify: true,
            hiddenProviders: [String](), autoUpdate: true,
        ])
    }

    /// Pushes the saved settings into the engine.
    @MainActor
    static func apply(to engine: UsageEngine) {
        let defaults = UserDefaults.standard
        let hidden = Set((defaults.stringArray(forKey: hiddenProviders) ?? []).compactMap(ProviderID.init(rawValue:)))
        let enabled = Set(ProviderID.allCases).subtracting(hidden)
        if engine.enabled != enabled { engine.enabled = enabled }
        var policy = engine.policy
        policy.refreshInterval = TimeInterval(max(1, defaults.integer(forKey: refreshMinutes)) * 60)
        policy.lowThreshold = Double(defaults.integer(forKey: lowPercent)) / 100
        if engine.policy != policy { engine.policy = policy }
    }
}

struct SettingsView: View {
    let engine: UsageEngine
    @AppStorage(Prefs.refreshMinutes) private var refreshMinutes = 5
    @AppStorage(Prefs.lowPercent) private var lowPercent = 20
    @AppStorage(Prefs.notify) private var notify = true
    @AppStorage(Prefs.showPercent) private var showPercent = true
    @State private var hidden: Set<String> = Set(UserDefaults.standard.stringArray(forKey: Prefs.hiddenProviders) ?? [])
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
                Toggle("Notify when a plan runs low or out", isOn: $notify)
            }
            Section("Providers") {
                ForEach(ProviderID.allCases) { id in
                    Toggle(isOn: Binding(
                        get: { !hidden.contains(id.rawValue) },
                        set: { shown in
                            if shown { hidden.remove(id.rawValue) } else { hidden.insert(id.rawValue) }
                            UserDefaults.standard.set(hidden.sorted(), forKey: Prefs.hiddenProviders)
                        }
                    )) {
                        Label { Text(id.displayName) } icon: { ProviderLogo(id: id, size: 14) }
                    }
                    if let snapshot = engine.snapshots[id], snapshot.desktopApp, !snapshot.available {
                        HStack(alignment: .firstTextBaseline) {
                            Text("\(id.displayName) is installed, but Tokenglass needs its command-line tool to show usage.")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Link("Install", destination: id.commandLineSetupURL).font(.caption)
                        }
                    }
                }
                Text("Tools that aren't installed stay hidden either way.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Appearance") {
                Toggle("Show percent or countdown next to the menu bar icon", isOn: $showPercent)
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enable in setLaunchAtLogin(enable) }
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
            }
            Section("Updates") {
                if updates.enabled {
                    Toggle("Install updates automatically", isOn: $autoUpdate)
                    HStack {
                        Text(updates.summary).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if updates.available != nil, !autoUpdate {
                            Button("Install") { Task { await updates.install() } }
                        }
                        Button("Check Now") { Task { await updates.check(userInitiated: true) } }
                            .disabled(updates.state == .checking || updates.state == .installing)
                    }
                } else {
                    Text("Updates are off in development builds.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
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
