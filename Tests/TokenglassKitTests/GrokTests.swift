import Foundation
import Testing
@testable import TokenglassKit

@Suite struct GrokTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func unifiedCLIReadsOnlyPlanUsage() async throws {
        let home = try usageToolHome("grok", script: #"""
            test "$PWD" = /
            test -z "${XAI_API_KEY:-}${GROK_API_KEY:-}${CURSOR_API_KEY:-}"
            case "$*" in
              --version) echo 'Grok Build 2.0.25' ;;
              'usage --json')
                echo '{"status":"ok","plan":"Pro","period":"weekly","usedPercent":42.5,"resetsAt":"2027-02-01T00:00:00Z","payAsYouGo":{"mode":"disabled"},"partialFailure":null}' ;;
              *) exit 1 ;;
            esac
            """#)
        defer { try? FileManager.default.removeItem(at: home) }
        let provider = GrokProvider(home: home)
        #expect(provider.isAvailable())
        let reading = try await provider.fetch(interactive: false)
        #expect(reading.provider == .grok)
        #expect(reading.planName == "Pro")
        let week = try #require(reading.windows.first)
        #expect(week.label == "Weekly limit")
        #expect(week.remaining == 0.575)
        #expect(week.resetsAt == ISO8601DateFormatter().date(from: "2027-02-01T00:00:00Z"))
    }

    private let legacy = #"""
        if [ "$*" = "--version" ]; then echo 'grok 1.0.77 (50ca579fa996) [stable]'; exit 0; fi
        test "$*" = "agent --no-leader stdio"
        test "$GROK_DISABLE_AUTOUPDATER" = 1
        test "$GROK_WORKTREE_AUTO_GC" = 0
        test -z "$(ls -A)"
        test -z "${XAI_API_KEY:-}${GROK_API_KEY:-}${CURSOR_API_KEY:-}"
        IFS= read -r line
        case "$line" in *'"method":"initialize"'*) ;; *) exit 1 ;; esac
        case "$line" in *'"protocolVersion":1,'*) ;; *) exit 1 ;; esac
        echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        IFS= read -r line
        case "$line" in *'"method":"_x.ai/billing","params":{}'*) ;; *) exit 1 ;; esac

        """#

    private let emptyWeek = Data(#"""
        {"result":{"subscription_tier":"X Premium+","config":{
            "currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2027-01-14T00:00:00.454042Z","end":"2027-01-21T00:00:00.454042Z"},
            "billingPeriodEnd":"2027-01-21T00:00:00.454042Z","prepaidBalance":{},"onDemandUsed":{},"onDemandCap":{}
        }}}
        """#.utf8)

    @Test func currentEmptyPeriodMatchesGroksZero() throws {
        let reading = try GrokDecoder.legacyObservation(emptyWeek, now: now)
        let week = try #require(reading.windows.first)
        #expect(week.label == "Weekly limit")
        #expect(week.remaining == 1)
        #expect(week.detail.isEmpty)
        #expect(StatusEvaluator.headlineWindow(reading, now: now, policy: .default) == week)
        let reset = try #require(week.resetsAt)
        #expect(abs(reset.timeIntervalSince1970 - 1_800_489_600.454) < 0.001)
    }

    @Test func onlyTheActivePeriodCanInferZero() throws {
        let week = try #require(GrokDecoder.legacyObservation(emptyWeek, now: now).windows.first)
        guard case .inferredZero(let start) = week.missingUsage else {
            Issue.record("Expected a zero inferred from the current week")
            return
        }
        let end = try #require(week.resetsAt)
        for (date, expected) in [(start.addingTimeInterval(-1), nil), (start, 1.0), (end, nil)] as [(Date, Double?)] {
            let reading = try GrokDecoder.legacyObservation(emptyWeek, now: date)
            #expect(reading.windows.first?.remaining == expected)
        }
    }

    @Test(arguments: [
        #""creditUsagePercent":null"#, #""monthlyLimit":{"val":100}"#, #""used":{"val":1}"#,
        #""onDemandUsed":{"val":25}"#, #""onDemandUsed":{"val":false}"#,
    ])
    func ambiguousLegacyAmountStaysUnknown(_ field: String) throws {
        let data = Data(#"""
            {"result":{"config":{\#(field),"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY",
            "start":"2027-01-14T00:00:00Z","end":"2027-01-21T00:00:00Z"}}}}
            """#.utf8)
        let week = try #require(GrokDecoder.legacyObservation(data, now: now).windows.first)
        #expect(week.remaining == nil)
        #expect(week.missingUsage == .unknown)
        #expect(!week.detail.isEmpty)
    }

    @Test(arguments: ["USAGE_PERIOD_TYPE_MONTHLY", "USAGE_PERIOD_TYPE_UNSPECIFIED"])
    func emptyPeriodRequiresAKnownLimit(_ type: String) throws {
        let data = Data(#"""
            {"result":{"config":{"currentPeriod":{"type":"\#(type)",
            "start":"2027-01-01T00:00:00Z","end":"2027-02-01T00:00:00Z"},"onDemandUsed":{"val":0}}}}
            """#.utf8)
        let reading = try GrokDecoder.legacyObservation(data, now: now)
        #expect(reading.windows.first?.remaining == (reading.monthlyOnly ? 1 : nil))
        #expect(reading.monthlyOnly == (type == "USAGE_PERIOD_TYPE_MONTHLY"))
    }

    @MainActor @Test(arguments: [0.0, 120.0])
    func missingUsageCannotUndoAConfirmedReadingOrAlert(resetShift: TimeInterval) throws {
        let home = try usageToolHome("grok", script: "exit 1")
        defer { try? FileManager.default.removeItem(at: home) }
        let time = TestClock(now)
        let engine = UsageEngine(providers: [GrokProvider(home: home)], clock: { time.now })
        let inferred = try GrokDecoder.legacyObservation(emptyWeek, now: now)
        let reset = try #require(inferred.windows.first?.resetsAt)
        let high = UsageReading(provider: .grok, planName: "X Premium+", observedAt: now.addingTimeInterval(-300),
                                windows: [.includedUsage(id: "plan", label: "Weekly limit", usedPercent: 95,
                                                         resetsAt: reset.addingTimeInterval(resetShift))])
        engine.apply(.success(high), to: .grok)
        let snapshot = try #require(engine.cards.first)
        var alerts = UsageAlerts()
        alerts.markPosted(try #require(alerts.due(snapshot, now: now, policy: .default)))
        if resetShift == 0 {
            let incomplete = try GrokDecoder.legacyObservation(Data(#"""
                {"result":{"config":{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2027-01-21T00:00:00Z"}}}}
                """#.utf8), now: now)
            engine.apply(.success(incomplete), to: .grok)
            #expect(engine.cards.first?.observation == high)
        }
        engine.apply(.success(inferred), to: .grok)
        #expect(engine.cards.first?.observation == high)
        #expect(engine.cards.first?.lastError != nil)

        // After a restart only the saved alert survives, not the previous reading.
        alerts.update(ProviderSnapshot(provider: .grok, available: true, observation: inferred), now: now, policy: .default)
        #expect(alerts.due(snapshot, now: now, policy: .default) == nil)

        // A different account on the same plan can have an overlapping week.
        let differentWeek = try GrokDecoder.legacyObservation(Data(#"""
            {"result":{"subscription_tier":"X Premium+","config":{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY",
            "start":"2027-01-12T00:00:00Z","end":"2027-01-19T00:00:00Z"}}}}
            """#.utf8), now: now)
        engine.apply(.success(differentWeek), to: .grok)
        #expect(engine.cards.first?.observation == differentWeek)

        engine.apply(.success(high), to: .grok)
        time.now = reset.addingTimeInterval(resetShift + 60)
        let next = try GrokDecoder.legacyObservation(Data(#"""
            {"result":{"config":{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY",
            "start":"2027-01-21T00:00:00.454042Z","end":"2027-01-28T00:00:00.454042Z"}}}}
            """#.utf8), now: time.now)
        engine.apply(.success(next), to: .grok)
        #expect(engine.cards.first?.observation == next)
        #expect(engine.cards.first?.lastError == nil)
        var newHigh = high
        newHigh.observedAt = time.now
        newHigh.windows[0].resetsAt = next.windows.first?.resetsAt
        let newSnapshot = ProviderSnapshot(provider: .grok, available: true, observation: newHigh)
        alerts.update(newSnapshot, now: time.now, policy: .default)
        #expect(alerts.due(newSnapshot, now: time.now, policy: .default) != nil)
    }

    @Test func legacyCLIRequiresAStartToInferZero() async throws {
        let home = try usageToolHome("grok", script: legacy + #"""
            echo '{"jsonrpc":"2.0","id":2,"result":{"subscription_tier":"X Premium+","config":{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2027-02-01T00:00:00.454042Z"},"prepaidBalance":{},"onDemandUsed":{},"onDemandCap":{}}}}'
            """#)
        defer { try? FileManager.default.removeItem(at: home) }
        let reading = try await GrokProvider(home: home).fetch(interactive: false)
        let week = try #require(reading.windows.first)
        #expect(reading.planName == "X Premium+")
        #expect(week.label == "Weekly limit")
        #expect(week.remaining == nil)
        #expect(week.detail == ["Grok did not report a usage percentage"])
        let reset = try #require(week.resetsAt)
        #expect(abs(reset.timeIntervalSince1970 - 1801440000.454) < 0.001)
        #expect(StatusEvaluator.headlineWindow(reading, now: now, policy: .default) == nil)
        let snapshot = ProviderSnapshot(provider: .grok, available: true, observation: reading)
        #expect(UsageAlerts().due(snapshot, now: now, policy: .default) == nil)
    }

    @Test(arguments: [0.0, 42.5, 100.0])
    func legacyCLIUsesOnlyTheReportedAllowance(percent: Double) throws {
        let data = Data(#"""
            {"result":{"config":{"creditUsagePercent":\#(percent),
                "currentPeriod":{"type":"USAGE_PERIOD_TYPE_MONTHLY","end":"2027-02-01T00:00:00Z"},
                "onDemandUsed":{"val":500},"onDemandCap":{"val":1000}}}}
            """#.utf8)
        let reading = try GrokDecoder.legacyObservation(data, now: now)
        let month = try #require(reading.windows.first)
        #expect(reading.monthlyOnly)
        #expect(month.label == "Monthly limit")
        #expect(month.remaining == 1 - percent / 100)
        #expect(month.missingUsage == nil)
        #expect(month.includedUsageExhausted == (percent == 100))
        #expect(!month.limitReached && !reading.blocked)
    }

    @Test func legacyAuthenticationErrorStopsBeforeBilling() async throws {
        let home = try usageToolHome("grok", script: #"""
            if [ "$*" = "--version" ]; then echo 'grok 1.0.122'; exit 0; fi
            IFS= read -r line
            echo '{"jsonrpc":"2.0","id":1,"method":"session/request_permission","params":{}}'
            echo '{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"Authentication required"}}'
            if IFS= read -r line; then touch "$0.unexpected"; fi
            """#)
        defer { try? FileManager.default.removeItem(at: home) }
        await #expect(throws: ProviderError.signedOut(for: .grok)) {
            try await GrokProvider(home: home).fetch(interactive: false)
        }
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".npm-global/bin/grok.unexpected").path))
    }

    @Test func legacyBillingErrorsStayPrivate() throws {
        let unavailable = Data(#"{"error":{"code":-32601,"message":"Method not found"}}"#.utf8)
        #expect(throws: ProviderError.unsupported("Check /usage in Grok or update to the unified Grok Build CLI")) {
            try GrokDecoder.legacyObservation(unavailable, now: now)
        }
        let failure = Data(#"{"error":{"code":-32603,"data":"private upstream error"}}"#.utf8)
        #expect(throws: ProviderError.failed("Grok Build could not read plan usage")) {
            try GrokDecoder.legacyObservation(failure, now: now)
        }
    }

    @Test(arguments: [
        #"{"result":{"config":{"creditUsagePercent":true}}}"#,
        #"{"result":{"config":{"creditUsagePercent":101}}}"#,
        #"{"result":{"config":{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"bad","end":"2027-01-21T00:00:00Z"}}}}"#,
        #"{"result":{"config":{"currentPeriod":{"end":"bad"}}}}"#,
        #"{"result":{"config":{"prepaidBalance":{"val":2500}}}}"#,
    ])
    func invalidLegacyReportsDoNotCreateUsage(_ json: String) {
        #expect(throws: ProviderError.self) { try GrokDecoder.legacyObservation(Data(json.utf8), now: now) }
    }

    @Test func legacyTimeoutLeavesTimeForGrokToFinish() async throws {
        let home = try usageToolHome("grok", script: #"""
            if [ "$*" = "--version" ]; then echo 'grok 1.0.45'; exit 0; fi
            IFS= read -r line
            sleep 1.5
            touch "$0.finished"
            """#)
        defer { try? FileManager.default.removeItem(at: home) }
        let finished = home.appendingPathComponent(".npm-global/bin/grok.finished").path
        await #expect(throws: ProviderError.failed("Grok Build did not answer. Check /usage in Grok")) {
            try await GrokProvider(home: home, timeout: 1).fetch(interactive: false)
        }
        #expect(!FileManager.default.fileExists(atPath: finished))
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: finished) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: finished))
    }

    @Test(arguments: ["3.0.1", "grok 1.0.10 (old) [stable]"])
    func unsupportedCLIStopsBeforeUsage(_ version: String) async throws {
        let home = try usageToolHome("grok", script: #"""
            if [ "$*" = "--version" ]; then echo '\#(version)'; exit 0; fi
            touch "$0.unexpected"
            exit 1
            """#)
        defer { try? FileManager.default.removeItem(at: home) }
        let provider = GrokProvider(home: home)
        await #expect(throws: ProviderError.unsupported("Use Grok Build CLI 1.x (1.0.45 or later) or 2.x to show plan usage")) {
            try await provider.fetch(interactive: false)
        }
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".npm-global/bin/grok.unexpected").path))
    }

    @Test func includedAllowanceExhaustionDoesNotImplyABlock() throws {
        let data = Data(#"{"status":"ok","period":"weekly","usedPercent":100,"resetsAt":"2027-02-01T00:00:00.000Z","partialFailure":null}"#.utf8)
        let reading = try GrokDecoder.observation(data, succeeded: true, now: now)
        #expect(reading.windows.first?.includedUsageExhausted == true)
        let snapshot = ProviderSnapshot(provider: .grok, available: true, observation: reading)
        #expect(StatusEvaluator.status(of: snapshot, now: now, policy: .default) == .critical)
    }

    @Test func monthlyUsageYieldsToWeeklyUntilItWarns() throws {
        let week = UsageWindow.fromUsedPercent(id: "week", label: "Weekly limit", usedPercent: 40, resetsAt: nil)
        let claude = ProviderSnapshot(provider: .claude, available: true, observation:
            UsageReading(provider: .claude, planName: nil, observedAt: now, windows: [week]))
        func grok(_ period: String, _ used: Int) throws -> ProviderSnapshot {
            let data = Data(#"{"status":"ok","period":"\#(period)","usedPercent":\#(used),"partialFailure":null}"#.utf8)
            let reading = try GrokDecoder.observation(data, succeeded: true, now: now)
            return ProviderSnapshot(provider: .grok, available: true, observation: reading)
        }
        let monthly = try grok("monthly", 60)
        #expect(OverallStatus.compute([claude, monthly], now: now, policy: .default).focus == .claude)
        #expect(OverallStatus.compute([monthly, claude], now: now, policy: .default).focus == .claude)
        #expect(try OverallStatus.compute([claude, grok("weekly", 60)], now: now, policy: .default).focus == .grok)
        #expect(try OverallStatus.compute([claude, grok("monthly", 85)], now: now, policy: .default).focus == .grok)
    }

    @Test func unknownPeriodHasNoInventedReset() throws {
        let data = Data(#"{"status":"ok","period":"custom","usedPercent":0,"partialFailure":null}"#.utf8)
        let reading = try GrokDecoder.observation(data, succeeded: true, now: now)
        let window = try #require(reading.windows.first)
        #expect(window.label == "Included usage")
        #expect(window.resetsAt == nil)
        #expect(window.remaining == 1)
    }

    @Test func signedOutResponsesProvideTheLoginCommand() {
        let data = Data(#"{"status":"signedOut"}"#.utf8)
        #expect(throws: ProviderError.signedOut(command: "grok login", expired: false)) {
            try GrokDecoder.observation(data, succeeded: false, now: now)
        }
    }

    @Test(arguments: [
        #"{"status":"modelEndpoint"}"#, #"{"status":"ok","usedPercent":50}"#,
        #"{"status":"ok","period":"weekly","partialFailure":null,"resetsAt":"2027-01-21T00:00:00Z"}"#,
        #"{"status":"ok","usedPercent":10,"partialFailure":{"code":1}}"#,
        #"{"status":"ok","usedPercent":true,"partialFailure":null}"#,
        #"{"status":"ok","usedPercent":101,"partialFailure":null}"#,
        #"{"status":"ok","usedPercent":50,"partialFailure":null,"resetsAt":"invalid"}"#
    ])
    func invalidOrIncompleteResponsesFail(_ json: String) {
        #expect(throws: ProviderError.self) { try GrokDecoder.observation(Data(json.utf8), succeeded: true, now: now) }
    }
}
