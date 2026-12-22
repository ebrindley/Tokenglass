import AppKit
import TokenglassKit
import UserNotifications

/// Posts the alerts that `UsageAlerts` finds due and saves which ones were posted. The warning
/// level before 90% used shows only in the menu bar and cards.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private let engine: UsageEngine
    private var alerts: UsageAlerts
    private var pending: Set<ProviderID> = []

    init(engine: UsageEngine) {
        self.engine = engine
        alerts = UserDefaults.standard.data(forKey: Prefs.postedAlerts)
            .flatMap { try? JSONDecoder().decode(UsageAlerts.self, from: $0) } ?? UsageAlerts()
        super.init()
        UNUserNotificationCenter.current().delegate = self
        track()
    }

    private func track() {
        withObservationTracking {
            check()
        } onChange: { [weak self] in
            Task { @MainActor in self?.track() }
        }
    }

    func check() {
        let now = Date()
        for snapshot in engine.visible {
            change { $0.update(snapshot, now: now, policy: engine.policy) }
            if dueAlert(snapshot.provider) != nil { post(snapshot.provider) }
        }
    }

    /// Saving settings runs `check` again, so the new value is in place first and only a change is saved.
    private func change(_ edit: (inout UsageAlerts) -> Void) {
        var next = alerts
        edit(&next)
        guard next != alerts else { return }
        alerts = next
        UserDefaults.standard.set(try? JSONEncoder().encode(next), forKey: Prefs.postedAlerts)
    }

    private func dueAlert(_ id: ProviderID) -> UsageAlert? {
        guard UserDefaults.standard.bool(forKey: Prefs.notify),
              let snapshot = engine.visible.first(where: { $0.provider == id }) else { return nil }
        return alerts.due(snapshot, now: Date(), policy: engine.policy)
    }

    /// Permission can change while a warning is active. Only a delivered request suppresses
    /// another attempt, and concurrent checks share one pending request.
    private func post(_ id: ProviderID) {
        guard pending.insert(id).inserted else { return }
        Task {
            let delivered = await deliver(id)
            pending.remove(id)
            // Readings that arrived meanwhile were passed over. After a failure, a later one retries.
            if delivered { check() }
        }
    }

    private func deliver(_ id: ProviderID) async -> Bool {
        let center = UNUserNotificationCenter.current()
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        case .notDetermined:
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return false }
        default:
            return false
        }
        // The reading or the setting can have changed while waiting for permission.
        guard let alert = dueAlert(id) else { return false }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        if alert.playsSound { content.sound = .default }
        content.userInfo = ["provider": id.rawValue]
        do {
            try await center.add(UNNotificationRequest(identifier: alert.identifier, content: content, trigger: nil))
        } catch {
            return false
        }
        change { $0.markPosted(alert) }
        return true
    }

    /// Clicking a notification opens that provider's usage page, where the vendor offers more usage.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let raw = response.notification.request.content.userInfo["provider"] as? String,
              let url = ProviderID(rawValue: raw)?.usagePageURL else { return }
        await MainActor.run { _ = NSWorkspace.shared.open(url) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
