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

    @Test func legacyCLIReportsWeeklyResetWithoutInventingUsage() async throws {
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
        #"{"status":"ok","usedPercent":10,"partialFailure":{"code":1}}"#,
        #"{"status":"ok","usedPercent":true,"partialFailure":null}"#,
        #"{"status":"ok","usedPercent":101,"partialFailure":null}"#,
        #"{"status":"ok","usedPercent":50,"partialFailure":null,"resetsAt":"invalid"}"#
    ])
    func invalidOrIncompleteResponsesFail(_ json: String) {
        #expect(throws: ProviderError.self) { try GrokDecoder.observation(Data(json.utf8), succeeded: true, now: now) }
    }
}
