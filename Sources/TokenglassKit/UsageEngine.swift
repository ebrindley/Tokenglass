import Foundation
import Observation
import os

private let log = Logger(subsystem: "com.ebrindley.Tokenglass", category: "engine")

public enum RefreshReason: Sendable {
    case scheduled, menuOpened, wake, manual
}

/// Backoff after failures: interval doubling, capped, and never sooner than Retry-After.
public enum Backoff {
    public static func delay(failures: Int, interval: TimeInterval, retryAfter: TimeInterval?, cap: TimeInterval = 1_800) -> TimeInterval {
        let exponent = min(max(failures - 1, 0), 10)
        let base = min(interval * pow(2, Double(exponent)), cap)
        return max(base, retryAfter ?? 0)
    }
}

/// Owns the providers, their latest snapshots and the refresh schedule.
@MainActor
@Observable
public final class UsageEngine {
    public private(set) var snapshots: [ProviderID: ProviderSnapshot] = [:]
    public private(set) var refreshing: Set<ProviderID> = []
    public var policy: StatusPolicy {
        didSet {
            guard policy.refreshInterval < oldValue.refreshInterval else { return }
            for (id, snapshot) in snapshots where failures[id, default: 0] == 0 {
                if let observed = snapshot.observation?.observedAt {
                    nextDue[id] = min(nextDue[id] ?? .distantPast, observed.addingTimeInterval(policy.refreshInterval))
                }
            }
        }
    }
    public var enabled: Set<ProviderID>
    /// Where each provider's card appears.
    public var order: [ProviderID]

    @ObservationIgnored private let providers: [ProviderID: any UsageProvider]
    @ObservationIgnored private var nextDue: [ProviderID: Date] = [:]
    @ObservationIgnored private var failures: [ProviderID: Int] = [:]
    /// Bumped when a tool is uninstalled, so a fetch that started before then is ignored.
    @ObservationIgnored private var generation: [ProviderID: Int] = [:]
    @ObservationIgnored private var lastBurst: [ProviderID: Date] = [:]
    @ObservationIgnored private var pending: [ProviderID: (interactive: Bool, forget: Bool)] = [:]
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// Minimum gap between menu-open / wake refreshes.
    @ObservationIgnored public var burstCooldown: TimeInterval = 60
    /// A reading younger than this is not read again when the menu opens or the Mac wakes.
    @ObservationIgnored public var freshFor: TimeInterval = 120
    /// How long after a wake a failed read is put down to the network still coming back.
    @ObservationIgnored public var wakeGrace: TimeInterval = 120
    /// For a few minutes after a limit resets, Claude Code can report the old numbers and then
    /// none. While Claude's limits have all reset, it is checked this often, for this long after
    /// the reset; past that, at the usual pace.
    private static let afterResetRetry: TimeInterval = 60
    private static let afterResetRetryFor: TimeInterval = 10 * 60
    @ObservationIgnored private var wokeAt: Date?
    /// Scheduled refreshes wait while the screen is locked; nobody can see the menu then.
    @ObservationIgnored public var paused = false
    @ObservationIgnored private let clock: @Sendable () -> Date

    public init(providers: [any UsageProvider], policy: StatusPolicy = .default, enabled: Set<ProviderID>? = nil,
                order: [ProviderID] = ProviderID.defaultCardOrder,
                clock: @escaping @Sendable () -> Date = { Date() }) {
        var map: [ProviderID: any UsageProvider] = [:]
        for provider in providers { map[provider.id] = provider }
        self.providers = map
        self.policy = policy
        self.enabled = enabled ?? Set(map.keys)
        self.order = order
        self.clock = clock
        for id in map.keys {
            snapshots[id] = ProviderSnapshot(provider: id, available: map[id]!.isAvailable(), desktopApp: map[id]!.hasDesktopApp())
        }
    }

    /// Providers whose command-line tool is installed, whether or not they are turned on.
    public var installed: [ProviderSnapshot] {
        ProviderID.allCases.compactMap { id in
            guard let snapshot = snapshots[id], snapshot.available else { return nil }
            return snapshot
        }
    }

    /// Providers shown in the UI, in a stable order.
    public var visible: [ProviderSnapshot] {
        ProviderID.allCases.compactMap { id in
            guard enabled.contains(id), let snapshot = snapshots[id], snapshot.available else { return nil }
            return snapshot
        }
    }

    /// The visible providers in the user's order. Only the cards use it, so a reorder cannot
    /// change the menu bar or notifications.
    public var cards: [ProviderSnapshot] {
        let ids = order + ProviderID.defaultCardOrder
        let rank = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return visible.sorted { rank[$0.provider, default: .max] < rank[$1.provider, default: .max] }
    }

    public var overall: OverallStatus {
        OverallStatus.compute(visible, now: clock(), policy: policy)
    }

    public func status(of id: ProviderID) -> ProviderStatus {
        guard let snapshot = snapshots[id] else { return .noData }
        return StatusEvaluator.status(of: snapshot, now: clock(), policy: policy)
    }

    public func readingIsOld(_ id: ProviderID) -> Bool {
        guard let observation = snapshots[id]?.observation else { return false }
        return StatusEvaluator.isOld(observation, now: clock(), policy: policy)
    }

    public var lastUpdated: Date? {
        visible.compactMap { $0.observation?.observedAt }.max()
    }

    public func start() {
        guard loop == nil else { return }
        log.notice("engine started")
        loop = Task { [weak self] in
            while !Task.isCancelled {
                if self?.paused == false { self?.refreshDue() }
                try? await Task.sleep(for: .seconds(15), tolerance: .seconds(5))
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    /// Refreshes every enabled provider whose time has come.
    func refreshDue() {
        recheckInstallation()
        let now = clock()
        for id in ProviderID.allCases where enabled.contains(id) {
            if (nextDue[id] ?? .distantPast) <= now { refresh(id, interactive: false) }
        }
    }

    /// Menu open, wake and manual refreshes. Menu open and wake share a cooldown, and retry a failed
    /// read without waiting for its backoff, except Claude's and a rate limit; manual ignores both.
    public func refreshAll(reason: RefreshReason) {
        // Waking while still locked waits for the unlock. Opening the menu proves the screen is
        // unlocked, which recovers from a missed unlock notification.
        if reason == .wake, paused { return }
        if reason == .menuOpened || reason == .manual { paused = false }
        if reason != .scheduled { recheckInstallation() }
        let now = clock()
        if reason == .wake { wokeAt = now }
        switch reason {
        case .menuOpened, .wake:
            for id in ProviderID.allCases where enabled.contains(id) {
                let due = (nextDue[id] ?? .distantPast) <= now
                if !due, let last = lastBurst[id], now.timeIntervalSince(last) < burstCooldown { continue }
                // A sign-in problem is usually fixed by the user meanwhile, and a failed read often
                // passes by itself. Claude's failures keep their wait: three in a day can pause it.
                let retry = switch snapshots[id]?.lastError {
                case .signedOut: true
                case .failed: id != .claude
                default: false
                }
                let observed = snapshots[id]?.observation?.observedAt ?? .distantPast
                if !due, !retry, now.timeIntervalSince(observed) < freshFor { continue }
                if due || retry || snapshots[id]?.lastError == nil {
                    refresh(id, interactive: false, reason: reason)
                }
            }
        case .manual:
            for id in ProviderID.allCases where enabled.contains(id) {
                refresh(id, interactive: false, forget: true, reason: reason)
            }
        case .scheduled:
            refreshDue()
        }
    }

    /// The one place a Keychain prompt may appear: the card's "Allow access" button.
    public func allowAccess(_ id: ProviderID) {
        refresh(id, interactive: true)
    }

    /// Looks again at which tools are installed. Runs on every tick and refresh, outside the
    /// failure backoff, so installing or removing a tool shows up without waiting for a retry.
    public func recheckInstallation() {
        for id in ProviderID.allCases { syncInstallation(id) }
    }

    @discardableResult
    private func syncInstallation(_ id: ProviderID) -> Bool {
        guard let provider = providers[id], let before = snapshots[id] else { return false }
        let available = provider.isAvailable()
        // The desktop app only matters while the command-line tool is missing; skipping the
        // LaunchServices lookup otherwise keeps the 15-second tick cheap.
        let desktopApp = available ? before.desktopApp : provider.hasDesktopApp()
        if before.desktopApp != desktopApp { snapshots[id]?.desktopApp = desktopApp }
        guard before.available != available else { return available }
        if available {
            snapshots[id]?.available = true
            nextDue[id] = nil
        } else {
            // Forget everything about the old install. A fetch still running keeps its slot in
            // `refreshing` until it ends, so a reinstall cannot start a second one beside it;
            // `apply` then drops its result.
            generation[id, default: 0] += 1
            snapshots[id] = ProviderSnapshot(provider: id, available: false, desktopApp: desktopApp)
            pending[id] = nil
            lastBurst[id] = nil
            failures[id] = nil
            nextDue[id] = nil
        }
        return available
    }

    func refresh(_ id: ProviderID, interactive: Bool, forget: Bool = false, reason: RefreshReason = .scheduled) {
        guard let provider = providers[id], enabled.contains(id), syncInstallation(id) else { return }
        if refreshing.contains(id) {
            // Coalesce clicks without giving a background poll permission to prompt.
            if interactive || forget {
                let earlier = pending[id]
                pending[id] = (interactive || earlier?.interactive == true, forget || earlier?.forget == true)
            }
            return
        }
        refreshing.insert(id)
        let now = clock()
        if reason != .scheduled { lastBurst[id] = now }
        snapshots[id]?.lastAttempt = now
        let started = generation[id, default: 0]
        let early = (nextDue[id] ?? .distantPast) > now
        Task { [weak self] in
            if forget { await provider.forgetCachedDetails() }
            let result: Result<UsageReading, ProviderError>
            do throws(ProviderError) { result = .success(try await provider.fetch(interactive: interactive)) }
            catch { result = .failure(error) }
            self?.apply(result, to: id, generation: started, early: early)
        }
    }

    func apply(_ result: Result<UsageReading, ProviderError>, to id: ProviderID, generation started: Int? = nil, early: Bool = false) {
        refreshing.remove(id)
        // Uninstall clears queued work. Any click still pending belongs to the current install,
        // even if the finishing request was started by an earlier one.
        defer {
            if let followUp = pending.removeValue(forKey: id), !paused, enabled.contains(id) {
                refresh(id, interactive: followUp.interactive, forget: followUp.forget, reason: .manual)
            }
        }
        if let started, started != generation[id, default: 0] { return }
        guard snapshots[id]?.available == true else { return }
        let now = clock()
        switch result {
        case .success(let observation):
            if let previous = snapshots[id]?.observation, let reset = observation.resetForRetainedUsage(from: previous) {
                snapshots[id]?.lastError = .failed("Waiting for an updated usage reading")
                nextDue[id] = min(now.addingTimeInterval(policy.refreshInterval), reset)
                return
            }
            log.notice("\(id.rawValue, privacy: .public) ok: \(observation.windows.count) windows")
            snapshots[id]?.observation = observation
            snapshots[id]?.lastError = nil
            failures[id] = 0
            // A reset invalidates the old number even if the last read was only seconds ago.
            let reset = observation.windows.compactMap(\.resetsAt).filter { $0 > observation.observedAt }.min()
            var due = min(now.addingTimeInterval(policy.refreshInterval), reset ?? .distantFuture)
            if let soon = afterResetDue(id, now: now) { due = min(due, soon) }
            nextDue[id] = due
        case .failure(let error):
            log.notice("\(id.rawValue, privacy: .public) failed")
            // Keep the last good reading; the status turns stale as it ages.
            snapshots[id]?.lastError = error
            // The network can take more than half a minute to return after a wake, and a read
            // started before then fails. Retry soon, and leave the backoff where it was. Claude's
            // other failures can count toward pausing it for a day, so only its unread plan, which
            // Claude Code answers when it cannot reach claude.ai, retries this way.
            var offline = false
            if case .failed = error { offline = id != .claude || error == .failed(ClaudeProvider.unreadPlanMessage) }
            if offline, let wokeAt, now.timeIntervalSince(wokeAt) < wakeGrace {
                nextDue[id] = now.addingTimeInterval(30)
                return
            }
            // Claude Code answered but could not reach claude.ai for the plan's usage, which passes
            // by itself. Check at the usual pace, which asks no more than a healthy reading does,
            // or sooner just after a reset, and leave the count that backs off other errors where it was.
            if id == .claude, error == .failed(ClaudeProvider.unreadPlanMessage) {
                nextDue[id] = afterResetDue(id, now: now) ?? now.addingTimeInterval(policy.refreshInterval)
                return
            }
            var retryAfter: TimeInterval?
            if case .rateLimited(let seconds) = error {
                retryAfter = seconds
            } else if early {
                // A read made before its time, such as by opening the menu, leaves the schedule alone.
                // Otherwise looking at the menu during an outage would delay the recovery from it.
                return
            }
            let count = (failures[id] ?? 0) + 1
            failures[id] = count
            var delay = Backoff.delay(failures: count, interval: policy.refreshInterval, retryAfter: retryAfter)
            if id == .claude, let retryAfter { delay = retryAfter }
            nextDue[id] = now.addingTimeInterval(delay)
        }
    }

    /// When to check Claude again while every limit in its reading has reset, if that is soon
    /// after the latest reset.
    private func afterResetDue(_ id: ProviderID, now: Date) -> Date? {
        guard id == .claude, let observation = snapshots[id]?.observation,
              let reset = StatusEvaluator.allPlanLimitsResetAt(observation, now: now),
              now.timeIntervalSince(reset) < Self.afterResetRetryFor else { return nil }
        return now.addingTimeInterval(min(Self.afterResetRetry, policy.refreshInterval))
    }
}
