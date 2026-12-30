import Foundation

/// One notification about a provider's limits: what it says, and which limits it covers.
public struct UsageAlert: Sendable, Equatable {
    struct Item: Sendable, Equatable {
        var id: String
        var level: UsageAlerts.Level
        var resetsAt: Date?
        var text: String
    }

    public var provider: ProviderID
    /// The limits that crossed a level since the last alert, worst first; never empty.
    var items: [Item]

    /// Names the limit and level, so macOS replaces only an earlier alert about the same thing.
    public var identifier: String { "\(provider.rawValue)-\(items[0].id)-\(items[0].level)" }

    public var title: String {
        switch items[0].level {
        case .nearLimit: "\(provider.displayName) is near a limit"
        case .usedUp: "\(provider.displayName) included usage is used up"
        case .reached: "\(provider.displayName) is out"
        }
    }

    /// One line for each limit.
    public var body: String { items.map(\.text).joined(separator: "\n") }

    public var playsSound: Bool { items[0].level == .reached }
}

/// Which limits an alert has been posted for. Each limit gets one at 90% used and another when it
/// is reached, and then none until it recovers or its reset time passes. The app saves this, so a
/// restart does not repeat an alert.
public struct UsageAlerts: Codable, Sendable, Equatable {
    enum Level: Int, Codable, Sendable, Comparable {
        case nearLimit, usedUp, reached

        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    struct Posted: Codable, Sendable, Equatable {
        var level: Level
        /// The last reset time reported for the limit; it can move while the limit stays full.
        var resetsAt: Date?
    }

    /// Keyed by provider and window.
    private var posted: [String: Posted] = [:]

    public init() {}

    /// Forgets the alerts of limits that have recovered or started a new cycle, so that they can be
    /// posted again. Only a current reading shows either, and a new cycle needs one taken after the
    /// reset: an error, an old reading or a limit missing from the reading changes nothing.
    public mutating func update(_ snapshot: ProviderSnapshot, now: Date, policy: StatusPolicy) {
        guard let observedAt = snapshot.observation?.observedAt else { return }
        for limit in Self.limits(snapshot, now: now, policy: policy) {
            let key = Self.key(snapshot.provider, limit.id)
            guard let before = posted[key] else { continue }
            let newCycle = before.resetsAt.map { $0 <= observedAt } ?? false
            posted[key] = newCycle ? nil
                : limit.level.map { Posted(level: min($0, before.level), resetsAt: limit.resetsAt ?? before.resetsAt) }
        }
    }

    /// The alert to post now, if any limit is at a higher level than its last one. Limits that cross
    /// together share it.
    public func due(_ snapshot: ProviderSnapshot, now: Date, policy: StatusPolicy) -> UsageAlert? {
        let items = Self.limits(snapshot, now: now, policy: policy).compactMap { limit -> UsageAlert.Item? in
            guard let level = limit.level else { return nil }
            if let before = posted[Self.key(snapshot.provider, limit.id)], before.level >= level { return nil }
            return .init(id: limit.id, level: level, resetsAt: limit.resetsAt, text: limit.text)
        }
        guard !items.isEmpty else { return nil }
        // The sort is stable, so limits at one level stay in the card's order.
        return UsageAlert(provider: snapshot.provider, items: items.sorted { $0.level > $1.level })
    }

    public mutating func markPosted(_ alert: UsageAlert) {
        for item in alert.items {
            let key = Self.key(alert.provider, item.id)
            posted[key] = Posted(level: item.level, resetsAt: item.resetsAt ?? posted[key]?.resetsAt)
        }
    }

    private static func key(_ provider: ProviderID, _ id: String) -> String { "\(provider.rawValue)/\(id)" }

    private struct Limit {
        var id: String
        /// Nil while there is nothing to alert about.
        var level: Level?
        var resetsAt: Date?
        var text: String
    }

    /// Every limit that a current reading gives a number for, and the account's own block, which has
    /// no window and no reset time. Empty for a sign-in problem or an old reading.
    private static func limits(_ snapshot: ProviderSnapshot, now: Date, policy: StatusPolicy) -> [Limit] {
        guard let reading = snapshot.observation,
              StatusEvaluator.status(of: snapshot, now: now, policy: policy).isWorking else { return [] }
        let account = Limit(id: "account", level: reading.accountBlocked ? .reached : nil,
                            text: "The plan is blocked. Check your usage for details.")
        return [account] + StatusEvaluator.statusWindows(reading, now: now).compactMap { window in
            // Saved warnings can outlive the reading that caused them across a restart.
            guard window.missingUsage == nil else { return nil }
            guard window.limitReached || window.remaining != nil else { return nil }
            let remaining = window.remaining ?? 0
            let usedUp = window.includedUsageExhausted
            let level: Level? = window.limitReached ? .reached : usedUp ? .usedUp
                : StatusEvaluator.level(remaining: remaining, policy: policy) == .critical ? .nearLimit : nil
            let name = name(of: window, in: reading)
            let state = switch level {
            case .reached: "\(UsedText.reached(name))."
            case .usedUp: "\(name): 100% of included usage."
            case .nearLimit, nil: "\(name): \(UsedText.percent(remaining)) used."
            }
            let reset = window.resetsAt.map { " Resets \(DurationText.reset($0, now: now))." } ?? ""
            return Limit(id: window.id, level: level, resetsAt: window.resetsAt, text: state + reset)
        }
    }

    /// A line under a bar leaves out the group that the bar names, such as Antigravity's
    /// "Gemini Models": "Gemini Models 5h limit".
    private static func name(of window: UsageWindow, in reading: UsageReading) -> String {
        guard case .companion(let id) = window.display, let bar = reading.windows.first(where: { $0.id == id }) else { return window.label }
        let group = bar.label.replacingOccurrences(of: "Weekly limit", with: "").trimmingCharacters(in: .whitespaces)
        return group.isEmpty ? window.label : "\(group) \(window.label)"
    }
}
