import AppKit
import TokenglassKit
import UserNotifications

/// Posts one notification when a provider reaches 90% used and another when it runs out; the
/// warning level before that shows only in the menu bar and cards. It stays quiet until that
/// provider recovers, so a plan sitting at 95% doesn't repeat.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private enum Level: Int { case fine, critical, out }

    private let engine: UsageEngine
    private var notified: [ProviderID: Level] = [:]
    private var pending: Set<String> = []

    init(engine: UsageEngine) {
        self.engine = engine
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
            let id = snapshot.provider
            let status = engine.status(of: id)
            let level: Level
            switch status {
            case .ok, .low: level = .fine
            case .critical: level = .critical
            case .out: level = .out
            // Sign-in, stale and error states say nothing new about the quota.
            default: continue
            }
            let previous = notified[id] ?? .fine
            if level.rawValue < previous.rawValue { notified[id] = level }
            guard level.rawValue > previous.rawValue,
                  UserDefaults.standard.bool(forKey: Prefs.notify),
                  let reading = snapshot.observation else { continue }
            post(id: id, level: level, reading: reading, now: now)
        }
    }

    private func post(id: ProviderID, level: Level, reading: UsageReading, now: Date) {
        let windows = StatusEvaluator.statusWindows(reading, now: now)
        let content = UNMutableNotificationContent()
        if level == .out {
            let blocking = windows.filter { $0.limitReached || ($0.remaining ?? 1) <= 0 }
            let window = blocking.min { ($0.resetsAt ?? .distantFuture) < ($1.resetsAt ?? .distantFuture) }
            content.title = "\(id.displayName) is out"
            content.body = window == nil ? "The plan is blocked. Check your usage for details." : [window.map { "\($0.label)\($0.label.lowercased().hasSuffix("limit") ? "" : " limit") reached." },
                            window?.resetsAt.map { "Resets \(DurationText.reset($0, now: now))." }]
                .compactMap { $0 }.joined(separator: " ")
            content.sound = .default
        } else {
            let window = windows.filter { $0.remaining != nil }.min { ($0.remaining ?? 1) < ($1.remaining ?? 1) }
            // A full pool of Cursor's or OpenCode Go's included usage is not a block, so it is not worded as nearly out.
            let usedUp = [.cursor, .openCode].contains(id) && (window?.remaining ?? 1) <= 0
            content.title = usedUp ? "\(id.displayName) included usage is used up" : "\(id.displayName) is nearly out"
            content.body = [usedUp ? window.map { "\($0.label): 100% of included usage." }
                                   : window.map { "\($0.label): \(Int(((1 - ($0.remaining ?? 0)) * 100).rounded()))% used." },
                            window?.resetsAt.map { "Resets \(DurationText.reset($0, now: now))." }]
                .compactMap { $0 }.joined(separator: " ")
        }
        content.userInfo = ["provider": id.rawValue]
        let request = UNNotificationRequest(identifier: "\(id.rawValue)-\(level)", content: content, trigger: nil)

        // Permission can change while a warning is active. Only a delivered request
        // suppresses another attempt, and concurrent checks share one pending request.
        guard pending.insert(request.identifier).inserted else { return }
        Task {
            defer { pending.remove(request.identifier) }
            let center = UNUserNotificationCenter.current()
            switch await center.notificationSettings().authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                break
            case .notDetermined:
                guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            default:
                return
            }
            guard UserDefaults.standard.bool(forKey: Prefs.notify), engine.enabled.contains(id),
                  engine.status(of: id) == (level == .out ? .out : .critical) else { return }
            do {
                try await center.add(request)
                if engine.status(of: id) == (level == .out ? .out : .critical) { notified[id] = level }
            } catch {
                // A later observation can retry a failed request.
            }
        }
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
