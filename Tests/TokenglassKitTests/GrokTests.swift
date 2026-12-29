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

    @Test func oldCLIStopsBeforeUsage() async throws {
        let home = try usageToolHome("grok", script: #"""
            if [ "$*" = "--version" ]; then echo 1.0.116; exit 0; fi
            touch "$0.unexpected"
            exit 1
            """#)
        defer { try? FileManager.default.removeItem(at: home) }
        let provider = GrokProvider(home: home)
        await #expect(throws: ProviderError.unsupported("Use the unified Grok Build CLI 2.x to show plan usage")) {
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
