import AppKit
import SwiftUI
import TokenglassKit

enum Prefs {
    static let showPercent = "showPercentInMenuBar"
}

@main
struct TokenglassApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        IconPreview.runIfRequested()
    }

    var body: some Scene {
        // The menu bar item is AppKit (StatusItemController);
        // SwiftUI's MenuBarExtra re-rendered a custom label image in a loop and hung launch.
        Settings {
            SettingsView(engine: delegate.engine)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let engine = UsageEngine(providers: [ClaudeProvider(), CodexProvider(), AntigravityProvider(), CursorProvider(), OpenCodeProvider()])
    private var statusItem: StatusItemController?
    private var notifier: Notifier?

    // A notification click that launches the app is delivered only to a delegate set before launch finishes.
    func applicationWillFinishLaunching(_ notification: Notification) {
        notifier = Notifier(engine: engine)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // SwiftUI apps may be quit by the system when no window is open; this one lives in the menu bar.
        ProcessInfo.processInfo.disableAutomaticTermination("Tokenglass watches usage from the menu bar")
        Prefs.registerDefaults()
        Prefs.apply(to: engine)
        statusItem = StatusItemController(engine: engine)
        engine.start()
        AppUpdates.shared.start()

        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Prefs.apply(to: self.engine)
                self.statusItem?.refreshImage()
                self.notifier?.check()
            }
        }

        // Locking pauses scheduled refreshes; unlocking reads anything that went out of date.
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.engine.paused = true }
        }
        distributed.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.engine.paused = false
                self?.engine.refreshAll(reason: .wake)
                self?.statusItem?.refreshImage()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.engine.refreshAll(reason: .wake)
                self?.statusItem?.refreshImage()
                self?.notifier?.check()
                AppUpdates.shared.checkIfDue()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        notifier?.check()
    }

    /// Opening the app again (from Finder or Spotlight) while it runs shows the menu.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusItem?.show()
        return false
    }
}
