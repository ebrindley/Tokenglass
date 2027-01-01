import Foundation

public enum ProviderStatus: Sendable, Equatable {
    case ok
    /// Past the warning level (75% used by default).
    case low
    /// 90% used or more, short of a confirmed block.
    case critical
    case out
    case signedOut(command: String, expired: Bool)
    /// The Keychain needs the user to click Allow.
    case needsAccess
    case stale
    case error(String)
    /// The provider's tool changed in a way Tokenglass has stopped working with; needs an update.
    case unsupported(String)
    case noData

    /// A current reading: ok, low or out.
    public var isWorking: Bool {
        switch self {
        case .ok, .low, .critical, .out: true
        default: false
        }
    }

    /// Higher is worse; among working providers, or else among the rest, the worst drives the menu bar icon.
    public var severity: Int {
        switch self {
        case .out: 7
        case .critical: 6
        case .low: 5
        case .signedOut, .needsAccess, .unsupported: 4
        case .error: 3
        case .stale: 2
        case .noData: 1
        case .ok: 0
        }
    }
}

/// Everything the UI knows about one provider.
public struct ProviderSnapshot: Sendable, Equatable {
    public var provider: ProviderID
    /// The command-line tool Tokenglass reads through is installed.
    public var available: Bool
    /// The vendor's desktop app is installed (it does not make the provider available).
    public var desktopApp: Bool
    public var observation: UsageReading?
    public var lastError: ProviderError?
    public var lastAttempt: Date?

    var monthlyOnly: Bool { provider.monthlyOnly || observation?.monthlyOnly == true }

    public init(provider: ProviderID, available: Bool, desktopApp: Bool = false, observation: UsageReading? = nil,
                lastError: ProviderError? = nil, lastAttempt: Date? = nil) {
        self.provider = provider
        self.available = available
        self.desktopApp = desktopApp
        self.observation = observation
        self.lastError = lastError
        self.lastAttempt = lastAttempt
    }
}

public struct StatusPolicy: Sendable, Equatable {
    /// Share left at or below which a provider is low.
    public var lowThreshold: Double
    /// Share left at or below which it is critical; fixed, so a raised warning level never reaches it.
    public var criticalThreshold: Double
    public var refreshInterval: TimeInterval
    /// A reading older than this many missed intervals is stale.
    public var staleAfterIntervals: Double

    public init(lowThreshold: Double = 0.25, criticalThreshold: Double = 0.10, refreshInterval: TimeInterval = 300,
                staleAfterIntervals: Double = 3) {
        self.lowThreshold = lowThreshold
        self.criticalThreshold = criticalThreshold
        self.refreshInterval = refreshInterval
        self.staleAfterIntervals = staleAfterIntervals
    }

    public static let `default` = StatusPolicy()
}

public enum StatusEvaluator {
    /// Windows that still count at `now`: a window whose reset time has passed is no longer
    /// known, so it neither blocks nor warns.
    public static func liveWindows(_ observation: UsageReading, now: Date) -> [UsageWindow] {
        observation.windows.filter { window in
            guard let reset = window.resetsAt else { return true }
            return reset > now
        }
    }

    /// Live windows that decide the provider's status, headline, menu bar and notifications.
    public static func statusWindows(_ observation: UsageReading, now: Date) -> [UsageWindow] {
        liveWindows(observation, now: now).filter(\.affectsProviderStatus)
    }

    /// The window behind a provider's headline number, on its card and in the menu bar: its most
    /// used bar, which on most cards is the weekly limit. A line under a bar, such as the 5-hour or
    /// OpenCode's monthly limit, takes over only once it is reached, or past the warning level and
    /// more used than the bar, so a warning colour always comes with the number that caused it.
    /// Comparing bars keeps one provider's monthly share from standing in for another's weekly one.
    public static func headlineWindow(_ observation: UsageReading, now: Date, policy: StatusPolicy) -> UsageWindow? {
        let counted = statusWindows(observation, now: now).filter { $0.remaining != nil || $0.limitReached }
        // A line whose bar has reset is drawn as a bar of its own, so it counts as one.
        let liveBars = Set(liveWindows(observation, now: now).filter { $0.display == .bar }.map(\.id))
        func isBar(_ window: UsageWindow) -> Bool {
            if case .companion(let parent) = window.display { return !liveBars.contains(parent) }
            return window.display == .bar
        }
        func moreUsed(_ a: UsageWindow, _ b: UsageWindow) -> Bool {
            a.limitReached != b.limitReached ? a.limitReached : (a.remaining ?? 1) < (b.remaining ?? 1)
        }
        let bars = counted.filter(isBar)
        let main = (bars.isEmpty ? counted : bars).min(by: moreUsed)
        let urgent = counted.filter { !isBar($0) && ($0.limitReached || level(remaining: $0.remaining, policy: policy) != .ok) }
            .min(by: moreUsed)
        if let urgent, let main, moreUsed(urgent, main) { return urgent }
        return main
    }

    /// Past this age a reading is shown in gray, whatever the provider's current problem is.
    public static func isOld(_ observation: UsageReading, now: Date, policy: StatusPolicy) -> Bool {
        now.timeIntervalSince(observation.observedAt) > policy.refreshInterval * policy.staleAfterIntervals
    }

    public static func status(of snapshot: ProviderSnapshot, now: Date, policy: StatusPolicy) -> ProviderStatus {
        guard let observation = snapshot.observation else {
            switch snapshot.lastError {
            case .signedOut(let command, let expired): return .signedOut(command: command, expired: expired)
            case .keychainNeedsAccess: return .needsAccess
            case .failed(let detail): return .error(detail)
            case .unsupported(let detail): return .unsupported(detail)
            // Said plainly, so a first refresh that was turned away does not leave a blank card.
            case .rateLimited: return .error(ProviderError.rateLimited(retryAfter: nil).message)
            case .notInstalled, nil: return .noData
            }
        }

        // A current sign-in problem outranks an old reading, even one that says "out".
        if case .signedOut(let command, let expired) = snapshot.lastError { return .signedOut(command: command, expired: expired) }
        if snapshot.lastError == .keychainNeedsAccess { return .needsAccess }
        if case .unsupported(let detail) = snapshot.lastError { return .unsupported(detail) }

        // An old reading is stale even if it said "out": with no reset time it would otherwise
        // stay out for as long as refreshes keep failing.
        if isOld(observation, now: now, policy: policy) { return .stale }

        let windows = statusWindows(observation, now: now)
        if observation.accountBlocked || windows.contains(where: \.limitReached) { return .out }
        // An empty or model-only report is valid. A previously reported plan limit that
        // has reset is unknown until the next reading.
        if allPlanLimitsResetAt(observation, now: now) != nil { return .noData }
        return level(remaining: windows.compactMap(\.remaining).min(), policy: policy)
    }

    /// When the last of the reading's plan limits reset, once every one of them has; nil while
    /// any is still live or the reading reported none.
    static func allPlanLimitsResetAt(_ observation: UsageReading, now: Date) -> Date? {
        guard statusWindows(observation, now: now).isEmpty else { return nil }
        return observation.windows.filter(\.affectsProviderStatus).compactMap(\.resetsAt).max()
    }

    /// What a stale reading still proves, for ranking it in the menu bar. Usage only grows until a
    /// limit resets, so each window whose reset time is still ahead was used at least as much as it
    /// showed. Windows with no reset time prove nothing. Nor does a block, which credits or extra
    /// usage can lift at any time, so the floor is a share used and never "out". It needs the card's
    /// own headline window to be proven, so the menu bar shows the card's number; nil otherwise.
    public static func staleFloor(_ observation: UsageReading, now: Date, policy: StatusPolicy)
        -> (status: ProviderStatus, remaining: Double)? {
        guard let headline = headlineWindow(observation, now: now, policy: policy), let remaining = headline.remaining,
              (headline.resetsAt ?? .distantPast) > now else { return nil }
        let proven = statusWindows(observation, now: now).filter { ($0.resetsAt ?? .distantPast) > now }
        return (level(remaining: proven.compactMap(\.remaining).min(), policy: policy), remaining)
    }

    /// The working status for a share left, before any block: ok, low or critical. Compared in
    /// whole percent used, as shown, so a reading such as agy's Float32 0.1 that displays as
    /// 90% is critical too.
    public static func level(remaining: Double?, policy: StatusPolicy) -> ProviderStatus {
        guard let remaining else { return .ok }
        let used = ((1 - remaining) * 100).rounded()
        if used >= ((1 - policy.criticalThreshold) * 100).rounded() { return .critical }
        if used >= ((1 - policy.lowThreshold) * 100).rounded() { return .low }
        return .ok
    }
}

/// The combined state that the menu bar and Dock icons draw.
public struct OverallStatus: Sendable, Equatable {
    public var status: ProviderStatus
    /// Provider that drives the icon: worst state, then least left by headline number. Among
    /// providers that are fine, one with only monthly limits leads only when no other is there.
    /// A stale reading competes on what it still proves (`StatusEvaluator.staleFloor`).
    public var focus: ProviderID?
    /// Least remaining fraction across providers with live numbers.
    public var lowestRemaining: Double?
    /// For `.out`: when the last reached limit of the focus provider resets, which ends the block.
    public var resetsAt: Date?
    /// Share left of the focus provider's headline window, the same number its card shows.
    public var focusRemaining: Double?
    /// The focus provider's reading is stale: its number is the last one read, which usage can
    /// only have passed since.
    public var focusStale: Bool

    public init(status: ProviderStatus, focus: ProviderID?, lowestRemaining: Double?, resetsAt: Date?, focusRemaining: Double? = nil,
                focusStale: Bool = false) {
        self.status = status
        self.focus = focus
        self.lowestRemaining = lowestRemaining
        self.resetsAt = resetsAt
        self.focusRemaining = focusRemaining
        self.focusStale = focusStale
    }

    public static func compute(_ snapshots: [ProviderSnapshot], now: Date, policy: StatusPolicy) -> OverallStatus {
        var best: (snapshot: ProviderSnapshot, status: ProviderStatus, remaining: Double?, hasUsage: Bool, stale: Bool)?
        var lowest: Double?
        for snapshot in snapshots where snapshot.available {
            var status = StatusEvaluator.status(of: snapshot, now: now, policy: policy)
            if status.isWorking,
               let least = snapshot.observation.flatMap({ StatusEvaluator.statusWindows($0, now: now).compactMap(\.remaining).min() }) {
                lowest = min(lowest ?? 1, least)
            }
            // The card's headline number; nil when the card has none either.
            var remaining = snapshot.observation.flatMap { StatusEvaluator.headlineWindow($0, now: now, policy: policy)?.remaining }
            var stale = false
            if status == .stale, let observation = snapshot.observation,
               let floor = StatusEvaluator.staleFloor(observation, now: now, policy: policy) {
                (status, remaining, stale) = (floor.status, floor.remaining, true)
            }
            // A provider with numbers, current or a stale floor, outranks any problem, so one failing
            // card does not hide the others' usage; problems drive the icon only when nothing has one.
            let hasUsage = status.isWorking && (remaining != nil || status == .out)
            let outranks = best.map { current in
                if hasUsage != current.hasUsage { return hasUsage }
                if status.severity != current.status.severity { return status.severity > current.status.severity }
                if status == .ok, snapshot.monthlyOnly != current.snapshot.monthlyOnly {
                    return current.snapshot.monthlyOnly
                }
                return (remaining ?? 1) < (current.remaining ?? 1)
            } ?? true
            if outranks { best = (snapshot, status, remaining, hasUsage, stale) }
        }
        guard let best else { return OverallStatus(status: .noData, focus: nil, lowestRemaining: nil, resetsAt: nil) }
        var resetsAt: Date?
        if best.status == .out, let observation = best.snapshot.observation, !observation.accountBlocked {
            resetsAt = StatusEvaluator.statusWindows(observation, now: now).filter(\.limitReached).compactMap(\.resetsAt).max()
        }
        return OverallStatus(status: best.status, focus: best.snapshot.provider, lowestRemaining: lowest, resetsAt: resetsAt,
                             focusRemaining: best.remaining, focusStale: best.stale)
    }
}

/// "62%" for a window with 38% left.
public enum UsedText {
    public static func percent(_ remaining: Double) -> String { "\(Int(((1 - remaining) * 100).rounded()))%" }

    /// "5h limit reached"; "Fable limit reached" for a label that does not name a limit.
    public static func reached(_ label: String) -> String {
        label.lowercased().hasSuffix("limit") ? "\(label) reached" : "\(label) limit reached"
    }
}

public enum DurationText {
    /// Reset time in the user's own time zone, which the sources report in UTC:
    /// Time left first, then the local clock: "in 1h 32m (4:59 PM PST)", "in 6d 3h (Fri 9:00 AM PST)".
    /// Beyond a week it is whole days and the date, "in 16d (Jan 8)", as a weekday would be ambiguous.
    public static func reset(_ date: Date, now: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        if isBeyondAWeek(date, now: now) {
            return "in \(compact(until: date, now: now)) (\(text(date, "MMMd", timeZone: timeZone, locale: locale)))"
        }
        let soon = date.timeIntervalSince(now) < 86_400
        let clock = text(date, soon ? "jmmz" : "EEEjmmz", timeZone: timeZone, locale: locale)
        return "in \(short(until: date, now: now)) (\(clock))"
    }

    /// For a line under a bar, which has no room for a clock: "in 2h 10m" within a week, and the
    /// date beyond it ("Jan 6"), where a weekday would be ambiguous and the hour matters little.
    public static func lineReset(_ date: Date, now: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        guard isBeyondAWeek(date, now: now) else { return "in \(short(until: date, now: now))" }
        return text(date, "MMMd", timeZone: timeZone, locale: locale)
    }

    private static func isBeyondAWeek(_ date: Date, now: Date) -> Bool { seconds(until: date, now: now) > 7 * 86_400 }

    private static func text(_ date: Date, _ template: String, timeZone: TimeZone, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.timeZone = timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }

    /// Whole seconds until `date`, never negative. A reset time comes from a provider's response,
    /// and `Int(_:)` traps on a non-finite or huge interval, so the value is clamped first.
    static func seconds(until date: Date, now: Date) -> Int {
        let interval = date.timeIntervalSince(now)
        guard interval.isFinite, interval > 0 else { return 0 }
        return Int(min(interval, 100 * 365 * 86_400))
    }

    /// "42m", "3h 12m", "3d 4h".
    public static func short(until date: Date, now: Date) -> String {
        let seconds = seconds(until: date, now: now)
        let days = seconds / 86_400, hours = (seconds % 86_400) / 3_600, minutes = (seconds % 3_600) / 60
        if days > 0 { return hours > 0 ? "\(days)d \(hours)h" : "\(days)d" }
        if hours > 0 { return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h" }
        return "\(max(minutes, seconds > 0 ? 1 : 0))m"
    }

    /// Compact form for the menu bar and Dock badge: "42m", "3h", "3d".
    public static func compact(until date: Date, now: Date) -> String {
        let seconds = seconds(until: date, now: now)
        if seconds >= 86_400 { return "\(seconds / 86_400)d" }
        if seconds >= 3_600 { return "\(seconds / 3_600)h" }
        return "\(max(1, seconds / 60))m"
    }
}
