import Foundation
import Testing
@testable import TokenglassKit

/// Holds a fetch open until the test lets it finish.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private final class StubProvider: UsageProvider, @unchecked Sendable {
    let id: ProviderID
    private let lock = NSLock()
    private var _installed = true
    private var _desktopApp = false
    private var _result: Result<UsageReading, ProviderError>
    private var _gate: Gate?
    private var _fetches = 0
    private var _interactive = false
    var interactive: Bool { lock.withLock { _interactive } }

    init(_ id: ProviderID, result: Result<UsageReading, ProviderError>) {
        self.id = id
        _result = result
    }

    var installed: Bool {
        get { lock.withLock { _installed } }
        set { lock.withLock { _installed = newValue } }
    }
    var desktopApp: Bool {
        get { lock.withLock { _desktopApp } }
        set { lock.withLock { _desktopApp = newValue } }
    }
    var result: Result<UsageReading, ProviderError> {
        get { lock.withLock { _result } }
        set { lock.withLock { _result = newValue } }
    }
    var gate: Gate? {
        get { lock.withLock { _gate } }
        set { lock.withLock { _gate = newValue } }
    }
    var fetches: Int { lock.withLock { _fetches } }
    private var _forgets = 0
    var forgets: Int { lock.withLock { _forgets } }
    func forgetCachedDetails() async { lock.withLock { _forgets += 1 } }

    func isAvailable() -> Bool { installed }
    func hasDesktopApp() -> Bool { desktopApp }

    func fetch(interactive: Bool) async throws(ProviderError) -> UsageReading {
        let (result, gate) = lock.withLock {
            _fetches += 1
            _interactive = interactive
            return (_result, _gate)
        }
        await gate?.wait()
        return try result.get()
    }
}

private func reading(_ id: ProviderID, remaining: Double = 0.5) -> UsageReading {
    UsageReading(provider: id, planName: "Plan", observedAt: Date(),
                 windows: [UsageWindow(id: "w", label: "Weekly", remaining: remaining, resetsAt: nil)])
}

@MainActor
private func settle(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
}

@MainActor @Suite struct EngineInstallationTests {
    @Test func visibleNeedsInstalledAndTurnedOn() {
        let claude = StubProvider(.claude, result: .success(reading(.claude)))
        let codex = StubProvider(.codex, result: .success(reading(.codex)))
        codex.installed = false
        codex.desktopApp = true
        let engine = UsageEngine(providers: [claude, codex], enabled: [.claude, .codex])

        #expect(engine.installed.map(\.provider) == [.claude])
        #expect(engine.visible.map(\.provider) == [.claude])
        #expect(engine.snapshots[.codex]?.desktopApp == true)
        #expect(engine.snapshots[.codex]?.available == false)

        engine.enabled = []
        #expect(engine.installed.map(\.provider) == [.claude], "turned off is still installed")
        #expect(engine.visible.isEmpty)
    }

    @Test func cardsFollowTheOrder() {
        let providers = ProviderID.allCases.map { StubProvider($0, result: .success(reading($0))) }
        let engine = UsageEngine(providers: providers)
        #expect(engine.cards.map(\.provider) == ProviderID.defaultCardOrder)

        engine.order = [.cursor, .claude, .antigravity, .codex]
        let omitted = ProviderID.defaultCardOrder.filter { !engine.order.contains($0) }
        #expect(engine.cards.map(\.provider) == engine.order + omitted)
        #expect(engine.visible.map(\.provider) == ProviderID.allCases, "menu bar and notifications keep the default order")

        engine.enabled = [.codex, .cursor]
        #expect(engine.cards.map(\.provider) == [.cursor, .codex])
    }

    @Test func installingLaterShowsTheProviderOnTheNextRecheck() async {
        let stub = StubProvider(.claude, result: .success(reading(.claude)))
        stub.installed = false
        let engine = UsageEngine(providers: [stub])
        #expect(engine.installed.isEmpty)

        stub.installed = true
        engine.refreshAll(reason: .menuOpened)
        #expect(engine.visible.map(\.provider) == [.claude])
        await settle { engine.snapshots[.claude]?.observation != nil }
        #expect(engine.snapshots[.claude]?.observation != nil)
    }

    @Test func uninstallClearsReadingErrorAndBackoff() async {
        let stub = StubProvider(.claude, result: .success(reading(.claude)))
        let engine = UsageEngine(providers: [stub])
        engine.refreshAll(reason: .manual)
        await settle { engine.snapshots[.claude]?.observation != nil }
        stub.result = .failure(.failed("offline"))
        engine.refreshAll(reason: .manual)
        await settle { engine.snapshots[.claude]?.lastError != nil }
        #expect(engine.snapshots[.claude]?.observation != nil)
        #expect(engine.snapshots[.claude]?.lastError != nil)

        stub.installed = false
        engine.refreshAll(reason: .scheduled)
        let gone = engine.snapshots[.claude]
        #expect(gone?.available == false)
        #expect(gone?.observation == nil)
        #expect(gone?.lastError == nil)
        #expect(gone?.lastAttempt == nil)

        // A reinstall starts clean: no leftover backoff holds the first refresh back.
        stub.installed = true
        stub.result = .success(reading(.claude, remaining: 0.9))
        engine.burstCooldown = 0
        let before = stub.fetches
        engine.refreshAll(reason: .menuOpened)
        await settle { engine.snapshots[.claude]?.observation != nil }
        #expect(stub.fetches == before + 1)
        #expect(engine.snapshots[.claude]?.observation?.windows.first?.remaining == 0.9)
    }

    @Test func aFetchFinishingAfterUninstallIsIgnored() async {
        let stub = StubProvider(.claude, result: .success(reading(.claude)))
        let gate = Gate()
        stub.gate = gate
        let engine = UsageEngine(providers: [stub])
        engine.refreshAll(reason: .manual)
        await settle { stub.fetches == 1 }

        stub.installed = false
        engine.recheckInstallation()
        #expect(engine.snapshots[.claude]?.available == false)
        stub.installed = true
        engine.recheckInstallation()
        #expect(engine.snapshots[.claude]?.available == true)

        // A click after reinstall must wait for the old request and read the new installation.
        stub.result = .success(reading(.claude, remaining: 0.8))
        engine.refreshAll(reason: .manual)
        #expect(stub.fetches == 1)

        await gate.open()
        await settle { engine.refreshing.isEmpty }
        #expect(stub.fetches == 2)
        #expect(engine.snapshots[.claude]?.observation?.windows.first?.remaining == 0.8)
        #expect(engine.snapshots[.claude]?.lastError == nil)
        #expect(!engine.refreshing.contains(.claude))
    }

    @Test func scheduledTickRechecksInstallationDuringBackoff() async {
        let stub = StubProvider(.cursor, result: .failure(.failed("offline")))
        let engine = UsageEngine(providers: [stub])
        engine.refreshAll(reason: .manual)
        await settle { engine.snapshots[.cursor]?.lastError != nil }

        stub.installed = false
        engine.refreshDue()
        #expect(engine.snapshots[.cursor]?.available == false)
        #expect(engine.snapshots[.cursor]?.lastError == nil)
    }
}

@MainActor @Suite struct EngineRefreshCostTests {
    @Test func openingTheMenuSkipsAFreshReading() async {
        let stub = StubProvider(.claude, result: .success(reading(.claude)))
        let engine = UsageEngine(providers: [stub])
        engine.burstCooldown = 0
        engine.refreshAll(reason: .menuOpened)
        await settle { engine.snapshots[.claude]?.observation != nil && engine.refreshing.isEmpty }
        #expect(stub.fetches == 1)

        engine.refreshAll(reason: .menuOpened)
        #expect(stub.fetches == 1, "a reading seconds old is not read again")

        engine.freshFor = 0
        engine.refreshAll(reason: .menuOpened)
        await settle { stub.fetches == 2 }
        #expect(stub.fetches == 2)
    }

    @Test func manualRefreshDropsCachedDetails() async {
        let stub = StubProvider(.claude, result: .success(reading(.claude)))
        let engine = UsageEngine(providers: [stub])
        engine.refreshAll(reason: .manual)
        await settle { stub.fetches == 1 }
        #expect(stub.forgets == 1)
    }

    @Test func skippedOpenDoesNotBlockTheNextRead() async {
        let start = Date()
        let time = TestClock(start)
        let stub = StubProvider(.codex, result: .success(reading(.codex)))
        let engine = UsageEngine(providers: [stub], clock: { time.now })
        var sample = reading(.codex)
        sample.observedAt = start
        engine.apply(.success(sample), to: .codex)
        time.now = start.addingTimeInterval(119)
        engine.refreshAll(reason: .menuOpened)
        #expect(engine.refreshing.isEmpty)
        time.now = start.addingTimeInterval(121)
        engine.refreshAll(reason: .menuOpened)
        await settle { stub.fetches == 1 }
        #expect(stub.fetches == 1)
    }

    @Test func resetOrShorterIntervalBringsTheNextReadForward() {
        let start = Date()
        let time = TestClock(start)
        for reset in [true, false] {
            let stub = StubProvider(.codex, result: .success(reading(.codex)))
            time.now = start
            let engine = UsageEngine(providers: [stub], policy: .init(refreshInterval: 1800), clock: { time.now })
            var sample = reading(.codex)
            sample.observedAt = start
            if reset { sample.windows[0].resetsAt = start.addingTimeInterval(30) }
            engine.apply(.success(sample), to: .codex)
            if !reset { engine.policy.refreshInterval = 120 }
            time.now = start.addingTimeInterval(reset ? 30 : 120)
            engine.refreshDue()
            #expect(engine.refreshing.contains(.codex))
        }
    }

    @Test func failuresSoonAfterWakeRetryWithoutBackoffButRateLimitsWait() async {
        let start = Date()
        let time = TestClock(start)
        let a = StubProvider(.cursor, result: .failure(.failed("offline")))
        let b = StubProvider(.openCode, result: .failure(.rateLimited(retryAfter: 900)))
        let engine = UsageEngine(providers: [a, b], clock: { time.now })
        engine.refreshAll(reason: .wake)
        await settle { a.fetches == 1 && b.fetches == 1 && engine.refreshing.isEmpty }
        time.now = start.addingTimeInterval(29)
        engine.refreshDue()
        engine.refreshAll(reason: .menuOpened)
        #expect(engine.refreshing.isEmpty, "opening the menu right after the wake does not read again")
        time.now = start.addingTimeInterval(30)
        engine.refreshDue()
        #expect(engine.refreshing == [.cursor])
        await settle { engine.refreshing.isEmpty }

        // Past the grace period a failure takes the first backoff step, as if none came before.
        time.now = start.addingTimeInterval(121)
        engine.apply(.failure(.failed("offline")), to: .cursor)
        time.now = start.addingTimeInterval(420)
        engine.refreshDue()
        #expect(engine.refreshing.isEmpty)
        time.now = start.addingTimeInterval(421)
        engine.refreshDue()
        #expect(engine.refreshing == [.cursor])
    }

    @Test func openingTheMenuRetriesAFailedReadOncePerCooldown() async {
        let start = Date()
        let time = TestClock(start)
        let failed = StubProvider(.cursor, result: .failure(.failed("offline")))
        let limited = StubProvider(.openCode, result: .failure(.rateLimited(retryAfter: 900)))
        let claude = StubProvider(.claude, result: .failure(.failed("Claude Code did not answer")))
        let engine = UsageEngine(providers: [failed, limited, claude], clock: { time.now })
        for id in [ProviderID.cursor, .openCode, .claude] {
            for _ in 0..<4 { engine.apply(.failure(id == .openCode ? .rateLimited(retryAfter: 900) : .failed("offline")), to: id) }
        }
        time.now = start.addingTimeInterval(10)
        engine.refreshAll(reason: .menuOpened)
        #expect(engine.refreshing == [.cursor], "a rate limit and Claude wait for their own retry")
        await settle { engine.refreshing.isEmpty }
        time.now = start.addingTimeInterval(69)
        engine.refreshAll(reason: .menuOpened)
        #expect(engine.refreshing.isEmpty)
        time.now = start.addingTimeInterval(70)
        engine.refreshAll(reason: .menuOpened)
        #expect(engine.refreshing == [.cursor])
    }

    @Test func failedMenuRetriesDoNotDelayTheScheduledOne() async {
        let start = Date()
        let time = TestClock(start)
        let stub = StubProvider(.cursor, result: .failure(.failed("offline")))
        let engine = UsageEngine(providers: [stub], clock: { time.now })
        engine.apply(.failure(.failed("offline")), to: .cursor)
        for (index, seconds) in [10.0, 70, 130].enumerated() {
            time.now = start.addingTimeInterval(seconds)
            engine.refreshAll(reason: .menuOpened)
            await settle { stub.fetches == index + 1 && engine.refreshing.isEmpty }
        }
        #expect(stub.fetches == 3)
        time.now = start.addingTimeInterval(299)
        engine.refreshDue()
        #expect(engine.refreshing.isEmpty)
        time.now = start.addingTimeInterval(300)
        engine.refreshDue()
        #expect(engine.refreshing == [.cursor])
        await settle { engine.refreshing.isEmpty }

        // That one was on time, so it takes the second backoff step.
        time.now = start.addingTimeInterval(899)
        engine.refreshDue()
        #expect(engine.refreshing.isEmpty)
        time.now = start.addingTimeInterval(900)
        engine.refreshDue()
        #expect(engine.refreshing == [.cursor])
    }

    @Test func afterAWakeClaudeRetriesSoonOnlyWhenItCouldNotReadThePlan() async {
        let start = Date()
        let time = TestClock(start)
        let cases: [(ProviderError, Bool)] = [(.failed(ClaudeProvider.unreadPlanMessage), true), (.failed("Claude Code did not answer"), false)]
        for (error, soon) in cases {
            time.now = start
            let stub = StubProvider(.claude, result: .failure(error))
            let engine = UsageEngine(providers: [stub], clock: { time.now })
            engine.refreshAll(reason: .wake)
            await settle { stub.fetches == 1 && engine.refreshing.isEmpty }
            time.now = start.addingTimeInterval(30)
            engine.refreshDue()
            #expect(engine.refreshing.contains(.claude) == soon)
        }
    }

    @Test func claudeThatCouldNotReadThePlanKeepsTheUsualPace() async {
        let start = Date()
        let time = TestClock(start)
        let claude = StubProvider(.claude, result: .failure(.failed("Claude Code did not answer")))
        let cursor = StubProvider(.cursor, result: .success(reading(.cursor)))
        let engine = UsageEngine(providers: [claude, cursor], clock: { time.now })
        for _ in 0..<3 {
            engine.apply(.failure(.failed(ClaudeProvider.unreadPlanMessage)), to: .claude)
            engine.apply(.failure(.failed("offline")), to: .cursor)
        }
        time.now = start.addingTimeInterval(299)
        engine.refreshAll(reason: .menuOpened)
        #expect(engine.refreshing == [.cursor], "opening the menu keeps Claude's pace")
        await settle { engine.refreshing.isEmpty }
        time.now = start.addingTimeInterval(300)
        engine.refreshDue()
        #expect(engine.refreshing == [.claude])
        await settle { engine.refreshing.isEmpty }

        // A different failure after them backs off from the first step.
        time.now = start.addingTimeInterval(599)
        engine.refreshDue()
        #expect(!engine.refreshing.contains(.claude))
        time.now = start.addingTimeInterval(600)
        engine.refreshDue()
        #expect(engine.refreshing.contains(.claude))
    }

    @Test func claudeWaitingForUsageAfterAResetChecksAgainSoonForAWhile() async {
        let start = Date()
        let time = TestClock(start)
        // Read 20 seconds after the weekly limit reset, the report still holds the old week. The
        // 5-hour limit reset earlier, and Fable's own limit, which is not a plan limit, is still live.
        var old = reading(.claude)
        old.observedAt = start
        old.windows[0].resetsAt = start.addingTimeInterval(-20)
        old.windows.append(UsageWindow(id: "s", label: "5h limit", remaining: 0.5, resetsAt: start.addingTimeInterval(-700)))
        old.windows.append(UsageWindow(id: "f", label: "Fable", remaining: 0.5, resetsAt: start.addingTimeInterval(86_400),
                                       affectsProviderStatus: false))
        for id in [ProviderID.claude, .cursor] {
            time.now = start
            let stub = StubProvider(id, result: .failure(.failed(ClaudeProvider.unreadPlanMessage)))
            let engine = UsageEngine(providers: [stub], clock: { time.now })
            old.provider = id
            engine.apply(.success(old), to: id)
            time.now = start.addingTimeInterval(60)
            engine.refreshDue()
            #expect(engine.refreshing.contains(id) == (id == .claude), "only Claude checks again soon")
            guard id == .claude else { continue }
            await settle { engine.refreshing.isEmpty }

            // Then Claude Code cannot read the plan at all, and Claude is checked a minute later again.
            time.now = start.addingTimeInterval(119)
            engine.refreshDue()
            #expect(engine.refreshing.isEmpty)
            time.now = start.addingTimeInterval(120)
            engine.refreshDue()
            #expect(engine.refreshing == [.claude])
            await settle { engine.refreshing.isEmpty }

            // Ten minutes after the reset, the usual pace again.
            time.now = start.addingTimeInterval(580)
            engine.apply(.failure(.failed(ClaudeProvider.unreadPlanMessage)), to: .claude)
            time.now = start.addingTimeInterval(879)
            engine.refreshDue()
            #expect(engine.refreshing.isEmpty)
            time.now = start.addingTimeInterval(880)
            engine.refreshDue()
            #expect(engine.refreshing == [.claude])
        }
    }

    @Test func pendingClicksMergeIntoOneInteractiveReread() async {
        let stub = StubProvider(.cursor, result: .success(reading(.cursor)))
        let gate = Gate()
        stub.gate = gate
        let engine = UsageEngine(providers: [stub])
        engine.refreshDue()
        await settle { stub.fetches == 1 }
        engine.refreshAll(reason: .manual)
        engine.allowAccess(.cursor)
        engine.refreshAll(reason: .manual)
        await gate.open()
        await settle { engine.refreshing.isEmpty }
        #expect(stub.fetches == 2 && stub.forgets == 1 && stub.interactive)
    }

    @Test func lockedScreenWaitsForUnlockOrMenu() async {
        let stub = StubProvider(.claude, result: .success(reading(.claude)))
        let engine = UsageEngine(providers: [stub])
        engine.paused = true
        engine.refreshAll(reason: .wake)
        #expect(stub.fetches == 0)

        engine.refreshAll(reason: .menuOpened)
        #expect(!engine.paused)
        await settle { stub.fetches == 1 }
        #expect(stub.fetches == 1)
    }
}
