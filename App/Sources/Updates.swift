import AppKit
import Observation
import TokenglassUpdater

extension Prefs {
    static let autoUpdate = "autoInstallUpdates"
    static let lastUpdateCheck = "lastUpdateCheck"
}

/// Checks GitHub Releases at launch and about once a day after that, and installs a
/// newer release (or offers it in the menu when automatic installs are off).
@MainActor
@Observable
final class AppUpdates {
    static let shared = AppUpdates()

    enum State: Equatable {
        case idle, checking, upToDate, installing
        case failed(String)
    }

    /// Only signed release builds update themselves; development builds are ad hoc signed.
    let enabled: Bool
    let currentVersion: String
    private(set) var state: State = .idle
    /// A newer version waiting to be installed, when automatic installs are off.
    private(set) var available: String?

    @ObservationIgnored private var timer: Timer?
    private static let interval: TimeInterval = 24 * 60 * 60

    private init() {
        currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        enabled = SelfUpdate.isRelease(Bundle.main.bundleURL)
    }

    var autoInstall: Bool { UserDefaults.standard.bool(forKey: Prefs.autoUpdate) }

    /// Checks shortly after launch, then whenever a day has passed. An hourly tick
    /// rather than a 24-hour timer, so a Mac that slept through the deadline still checks.
    func start() {
        guard enabled, timer == nil else { return }
        Task {
            try? await Task.sleep(for: .seconds(10))
            await check(userInitiated: false)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIfDue() }
        }
        timer?.tolerance = 60
    }

    func checkIfDue() {
        let last = UserDefaults.standard.object(forKey: Prefs.lastUpdateCheck) as? Date ?? .distantPast
        if Date().timeIntervalSince(last) >= Self.interval { Task { await check(userInitiated: false) } }
    }

    func check(userInitiated: Bool) async {
        guard enabled, state != .checking, state != .installing else { return }
        state = .checking
        guard let latest = await ReleaseLookup.latestTag(), let bare = TGVersion.bare(latest) else {
            state = userInitiated ? .failed("Couldn't reach GitHub to check for updates.") : .idle
            return
        }
        UserDefaults.standard.set(Date(), forKey: Prefs.lastUpdateCheck)
        guard TGVersion.isOlder(currentVersion, than: bare) else {
            available = nil
            state = .upToDate
            return
        }
        available = bare
        state = .idle
        if autoInstall { await install() }
    }

    func install() async {
        // A check in progress can still change `available` and `state`.
        guard enabled, let version = available, state != .installing, state != .checking else { return }
        state = .installing
        do {
            try await SelfUpdate.install(version: version, replacing: Bundle.main.bundleURL, currentVersion: currentVersion)
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        relaunch()
    }

    /// Opens the new copy once this process has exited, so two menu bar items never overlap.
    private func relaunch() {
        let waiter = Process()
        waiter.executableURL = URL(fileURLWithPath: "/bin/sh")
        waiter.arguments = [
            "-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open "$2""#,
            "relaunch", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path,
        ]
        do {
            try waiter.run()
        } catch {
            state = .failed("Tokenglass updated but couldn't reopen. Open it again from Applications.")
            return
        }
        NSApp.terminate(nil)
    }

    /// One line for Settings.
    var summary: String {
        switch state {
        case .checking: "Checking for updates…"
        case .installing: "Installing version \(available ?? "")…"
        case .failed(let message): message
        case .upToDate: "Tokenglass \(currentVersion) is up to date."
        case .idle: available.map { "Version \($0) is available." } ?? "Tokenglass \(currentVersion)"
        }
    }
}
