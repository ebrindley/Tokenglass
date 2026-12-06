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
    public var policy: StatusPolicy
    public var enabled: Set<ProviderID>

    @ObservationIgnored private let providers: [ProviderID: any UsageProvider]
    @ObservationIgnored private var nextDue: [ProviderID: Date] = [:]
    @ObservationIgnored private var failures: [ProviderID: Int] = [:]
    @ObservationIgnored private var lastBurst: Date?
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// Minimum gap between menu-open / wake refreshes.
    @ObservationIgnored public var burstCooldown: TimeInterval = 60
    @ObservationIgnored private let clock: @Sendable () -> Date

    public init(providers: [any UsageProvider], policy: StatusPolicy = .default, enabled: Set<ProviderID>? = nil,
                clock: @escaping @Sendable () -> Date = { Date() }) {
        var map: [ProviderID: any UsageProvider] = [:]
        for provider in providers { map[provider.id] = provider }
        self.providers = map
        self.policy = policy
        self.enabled = enabled ?? Set(map.keys)
        self.clock = clock
        for id in map.keys {
            snapshots[id] = ProviderSnapshot(provider: id, available: map[id]!.isAvailable())
        }
    }

    /// Providers shown in the UI, in a stable order.
    public var visible: [ProviderSnapshot] {
        ProviderID.allCases.compactMap { id in
            guard enabled.contains(id), let snapshot = snapshots[id], snapshot.available else { return nil }
            return snapshot
        }
    }

    public var overall: OverallStatus {
        OverallStatus.compute(visible, now: clock(), policy: policy)
    }

    public func status(of id: ProviderID) -> ProviderStatus {
        guard let snapshot = snapshots[id] else { return .noData }
        return StatusEvaluator.status(of: snapshot, now: clock(), policy: policy)
    }

    public var lastUpdated: Date? {
        visible.compactMap { $0.observation?.observedAt }.max()
    }

    public func start() {
        guard loop == nil else { return }
        log.notice("engine started")
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.refreshDue()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    /// Refreshes every enabled provider whose time has come.
    func refreshDue() {
        let now = clock()
        for id in ProviderID.allCases where enabled.contains(id) {
            if (nextDue[id] ?? .distantPast) <= now { refresh(id, interactive: false) }
        }
    }

    /// Menu open, wake and manual refreshes. Menu open and wake share a cooldown and still
    /// respect backoff; manual ignores both.
    public func refreshAll(reason: RefreshReason) {
        let now = clock()
        switch reason {
        case .menuOpened, .wake:
            if let lastBurst, now.timeIntervalSince(lastBurst) < burstCooldown { return }
            lastBurst = now
            for id in ProviderID.allCases where enabled.contains(id) {
                // A sign-in problem is usually fixed by the user meanwhile, so retry it too.
                var signedOut = false
                if case .signedOut = snapshots[id]?.lastError { signedOut = true }
                if (failures[id] ?? 0) == 0 || signedOut || (nextDue[id] ?? .distantPast) <= now {
                    refresh(id, interactive: false)
                }
            }
        case .manual:
            lastBurst = now
            for id in ProviderID.allCases where enabled.contains(id) { refresh(id, interactive: false) }
        case .scheduled:
            refreshDue()
        }
    }

    /// The one place a Keychain prompt may appear: the card's "Allow access" button.
    public func allowAccess(_ id: ProviderID) {
        refresh(id, interactive: true)
    }

    func refresh(_ id: ProviderID, interactive: Bool) {
        guard let provider = providers[id], !refreshing.contains(id) else { return }
        let available = provider.isAvailable()
        snapshots[id]?.available = available
        guard available else {
            nextDue[id] = clock().addingTimeInterval(policy.refreshInterval)
            return
        }
        refreshing.insert(id)
        snapshots[id]?.lastAttempt = clock()
        Task { [weak self] in
            let result: Result<UsageReading, ProviderError>
            do throws(ProviderError) { result = .success(try await provider.fetch(interactive: interactive)) }
            catch { result = .failure(error) }
            self?.apply(result, to: id)
        }
    }

    func apply(_ result: Result<UsageReading, ProviderError>, to id: ProviderID) {
        refreshing.remove(id)
        let now = clock()
        switch result {
        case .success(let observation):
            log.notice("\(id.rawValue, privacy: .public) ok: \(observation.windows.count) windows")
            snapshots[id]?.observation = observation
            snapshots[id]?.lastError = nil
            failures[id] = 0
            nextDue[id] = now.addingTimeInterval(policy.refreshInterval)
        case .failure(let error):
            log.notice("\(id.rawValue, privacy: .public) failed: \(error.message, privacy: .public)")
            // Keep the last good reading; the status turns stale as it ages.
            snapshots[id]?.lastError = error
            let count = (failures[id] ?? 0) + 1
            failures[id] = count
            var retryAfter: TimeInterval?
            if case .rateLimited(let seconds) = error { retryAfter = seconds }
            nextDue[id] = now.addingTimeInterval(Backoff.delay(failures: count, interval: policy.refreshInterval, retryAfter: retryAfter))
        }
    }
}
