import Foundation
import Testing
@testable import TokenglassKit

@Suite struct StatusTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let policy = StatusPolicy.default

    func snapshot(_ id: ProviderID = .claude, remaining: [Double?], blocked: Bool = false, reached: Bool = false,
                  age: TimeInterval = 0, resetIn: TimeInterval = 3_600, error: ProviderError? = nil) -> ProviderSnapshot {
        let windows = remaining.enumerated().map { index, value in
            UsageWindow(id: "w\(index)", label: "W\(index)", remaining: value,
                        resetsAt: now.addingTimeInterval(resetIn + Double(index)), limitReached: reached && index == 0)
        }
        let obs = UsageReading(provider: id, planName: nil, observedAt: now.addingTimeInterval(-age), windows: windows, blocked: blocked)
        return ProviderSnapshot(provider: id, available: true, observation: obs, lastError: error)
    }

    @Test func thresholds() {
        #expect(StatusEvaluator.status(of: snapshot(remaining: [0.5, 0.9]), now: now, policy: policy) == .ok)
        #expect(StatusEvaluator.status(of: snapshot(remaining: [0.26]), now: now, policy: policy) == .ok)
        #expect(StatusEvaluator.status(of: snapshot(remaining: [0.25]), now: now, policy: policy) == .low)
        #expect(StatusEvaluator.status(of: snapshot(remaining: [0.11]), now: now, policy: policy) == .low)
        #expect(StatusEvaluator.status(of: snapshot(remaining: [0.10]), now: now, policy: policy) == .critical)
        #expect(StatusEvaluator.status(of: snapshot(remaining: [0.0]), now: now, policy: policy) == .critical,
                "0% left without a confirmed block is critical, not out")
        #expect(StatusEvaluator.status(of: snapshot(remaining: [Double(Float(0.1))]), now: now, policy: policy) == .critical,
                "agy's Float32 0.1 shows as 90% used")
        #expect(StatusEvaluator.status(of: snapshot(remaining: [0.106]), now: now, policy: policy) == .low, "shows as 89%")
        let raised = StatusPolicy(lowThreshold: 0.10)
        #expect(StatusEvaluator.status(of: snapshot(remaining: [0.05]), now: now, policy: raised) == .critical,
                "a warning level at the critical one still turns critical")
        #expect(StatusEvaluator.status(of: snapshot(remaining: [0.0], reached: true), now: now, policy: policy) == .out)
        #expect(StatusEvaluator.status(of: snapshot(remaining: [0.4], blocked: true), now: now, policy: policy) == .out)
    }

    @Test func passedResetClearsOut() {
        let past = snapshot(remaining: [0.0], blocked: true, reached: true, resetIn: -10)
        let status = OverallStatus.compute([past], now: now, policy: policy)
        #expect(status.status == .noData)
        #expect(status.focusRemaining == nil)
        let problem = snapshot(.cursor, remaining: [], error: .signedOut(for: .cursor))
        #expect(OverallStatus.compute([past, problem], now: now, policy: policy).focus == .cursor)
    }

    @Test func emptyOrScopedReportIsValidWithoutInventingAPlanPercent() {
        let empty = snapshot(remaining: [])
        var scoped = snapshot(remaining: [0])
        scoped.observation?.windows[0].affectsProviderStatus = false
        let problem = snapshot(.cursor, remaining: [], error: .signedOut(for: .cursor))
        let unused = snapshot(.codex, remaining: [1])
        for sample in [empty, scoped] {
            let overall = OverallStatus.compute([sample], now: now, policy: policy)
            #expect(overall.status == .ok)
            #expect(overall.focusRemaining == nil)
            #expect(OverallStatus.compute([sample, problem], now: now, policy: policy).focus == .cursor)
            #expect(OverallStatus.compute([sample, unused], now: now, policy: policy).focus == .codex)
        }
    }

    @Test func staleAfterThreeIntervals() {
        #expect(StatusEvaluator.status(of: snapshot(remaining: [0.9], age: 899), now: now, policy: policy) == .ok)
        #expect(StatusEvaluator.status(of: snapshot(remaining: [0.9], age: 901), now: now, policy: policy) == .stale)
    }

    @Test func anOldOutReadingTurnsStale() {
        let out = snapshot(remaining: [0.0], blocked: true, reached: true, age: 901)
        #expect(StatusEvaluator.status(of: out, now: now, policy: policy) == .stale)
    }

    @Test func aFirstRefreshThatWasRateLimitedSaysSo() {
        let s = ProviderSnapshot(provider: .cursor, available: true, observation: nil, lastError: .rateLimited(retryAfter: 60))
        #expect(StatusEvaluator.status(of: s, now: now, policy: policy) == .error("Rate limited, retrying later"))
    }

    @Test func signedOutKeepsReadingButShowsCommand() {
        let s = snapshot(remaining: [0.9], error: .signedOut(for: .claude, expired: true))
        #expect(StatusEvaluator.status(of: s, now: now, policy: policy) == .signedOut(command: "claude auth login", expired: true))
        let none = ProviderSnapshot(provider: .codex, available: true, lastError: .keychainNeedsAccess)
        #expect(StatusEvaluator.status(of: none, now: now, policy: policy) == .needsAccess)
    }

    @Test func currentSignInErrorBeatsOldOutReading() {
        let out = snapshot(remaining: [0.0], blocked: true, reached: true, error: .signedOut(for: .claude))
        #expect(StatusEvaluator.status(of: out, now: now, policy: policy) == .signedOut(command: "claude auth login", expired: false))
        let keychain = snapshot(remaining: [0.0], blocked: true, reached: true, error: .keychainNeedsAccess)
        #expect(StatusEvaluator.status(of: keychain, now: now, policy: policy) == .needsAccess)
        let other = snapshot(remaining: [0.0], blocked: true, reached: true, error: .failed("offline"))
        #expect(StatusEvaluator.status(of: other, now: now, policy: policy) == .out, "other errors still leave the reading in charge")
    }

    @Test func unsupportedToolOutranksAnOldReadingAndRanksWithSignIn() {
        let changed = "Claude Code's /usage changed; update Tokenglass"
        let out = snapshot(remaining: [0.0], blocked: true, reached: true, error: .unsupported(changed))
        #expect(StatusEvaluator.status(of: out, now: now, policy: policy) == .unsupported(changed))
        let low = snapshot(remaining: [0.1], error: .unsupported(changed))
        #expect(StatusEvaluator.status(of: low, now: now, policy: policy) == .unsupported(changed))
        let none = ProviderSnapshot(provider: .claude, available: true, lastError: .unsupported(changed))
        #expect(StatusEvaluator.status(of: none, now: now, policy: policy) == .unsupported(changed))
        #expect(ProviderStatus.unsupported(changed).severity == ProviderStatus.signedOut(command: "x", expired: false).severity)
        #expect(ProviderError.unsupported(changed).message == changed)
    }

    @Test func signInMessageHasOneShapeForEveryProvider() {
        for id in ProviderID.allCases {
            #expect(ProviderError.signedOut(for: id).message == "Not signed in. Run \(id.signInCommand) in Terminal")
        }
        #expect(ProviderError.signedOut(for: .cursor, expired: true).message == "Session expired. Run cursor-agent login in Terminal")
        #expect(ProviderID.allCases.map(\.signInCommand) == ["claude auth login", "codex login", "agy", "cursor-agent login", "opencode auth login"])
    }

    @Test func overallPicksWorstThenLeastLeft() {
        let overall = OverallStatus.compute([
            snapshot(.claude, remaining: [0.15]),
            snapshot(.codex, remaining: [0.10]),
            snapshot(.cursor, remaining: [0.9]),
        ], now: now, policy: policy)
        #expect(overall.status == .critical)
        #expect(overall.focus == .codex)
        #expect(overall.lowestRemaining == 0.10)

        let out = OverallStatus.compute([
            snapshot(.claude, remaining: [0.0, 0.5], reached: true, resetIn: 2_520),
            snapshot(.codex, remaining: [0.05]),
        ], now: now, policy: policy)
        #expect(out.status == .out)
        #expect(out.focus == .claude)
        #expect(out.resetsAt == now.addingTimeInterval(2_520))
    }

    @Test func aWorkingProviderOutranksProblems() {
        let overall = OverallStatus.compute([
            ProviderSnapshot(provider: .antigravity, available: true, lastError: .failed("agy did not answer")),
            snapshot(.cursor, remaining: [0.9], error: .signedOut(command: "cursor-agent login", expired: false)),
            snapshot(.codex, remaining: [0.3], age: 3_600),
            snapshot(.claude, remaining: [0.6]),
            snapshot(.openCode, remaining: [0.8]),
        ], now: now, policy: policy)
        #expect(overall.status == .ok)
        #expect(overall.focus == .claude)
        #expect(overall.focusRemaining == 0.6)

        let problemsOnly = OverallStatus.compute([
            ProviderSnapshot(provider: .antigravity, available: true, lastError: .failed("agy did not answer")),
            ProviderSnapshot(provider: .cursor, available: true, lastError: .signedOut(command: "cursor-agent login", expired: false)),
        ], now: now, policy: policy)
        #expect(problemsOnly.focus == .cursor)
    }

    @Test func savedOrderIsNormalised() {
        #expect(ProviderID.ordered([]) == ProviderID.allCases)
        #expect(ProviderID.ordered(["cursor", "bogus", "codex", "cursor"]) == [.cursor, .codex, .claude, .antigravity, .openCode])
        #expect(ProviderID.ordered(["antigravity"]) == [.antigravity, .claude, .codex, .cursor, .openCode])
    }

    @Test func durations() {
        #expect(DurationText.short(until: now.addingTimeInterval(42 * 60), now: now) == "42m")
        #expect(DurationText.short(until: now.addingTimeInterval(3 * 3_600 + 12 * 60), now: now) == "3h 12m")
        #expect(DurationText.short(until: now.addingTimeInterval(3 * 86_400 + 4 * 3_600), now: now) == "3d 4h")
        #expect(DurationText.compact(until: now.addingTimeInterval(30), now: now) == "1m")
    }

    @Test func absurdResetTimesDoNotCrash() {
        #expect(DurationText.short(until: Date(timeIntervalSince1970: 1e300), now: now) == "36500d")
        #expect(DurationText.compact(until: Date(timeIntervalSince1970: .infinity), now: now) == "1m")
        #expect(DurationText.short(until: Date(timeIntervalSince1970: -1e300), now: now) == "0m")
    }

    @Test func backoff() {
        #expect(Backoff.delay(failures: 1, interval: 300, retryAfter: nil) == 300)
        #expect(Backoff.delay(failures: 3, interval: 300, retryAfter: nil) == 1_200)
        #expect(Backoff.delay(failures: 9, interval: 300, retryAfter: nil) == 1_800)
        #expect(Backoff.delay(failures: 1, interval: 300, retryAfter: 900) == 900)
    }
}

@Suite struct ResetTextTests {
    @Test func namesLocalTimeAndZone() {
        let now = ISO8601DateFormatter().date(from: "2026-12-06T02:00:00Z")!
        let zone = TimeZone(identifier: "America/New_York")!
        let locale = Locale(identifier: "en_US")
        let soon = now.addingTimeInterval(92 * 60)
        #expect(DurationText.reset(soon, now: now, timeZone: zone, locale: locale) == "in 1h 32m (10:32\u{202F}PM EST)")
        let later = ISO8601DateFormatter().date(from: "2026-12-11T17:00:00Z")!
        #expect(DurationText.reset(later, now: now, timeZone: zone, locale: locale) == "in 5d 15h (Fri, 12:00\u{202F}PM EST)")
    }

    @Test func aLineUnderABarHasNoClock() {
        let now = ISO8601DateFormatter().date(from: "2026-12-06T02:00:00Z")!
        let zone = TimeZone(identifier: "America/New_York")!
        let locale = Locale(identifier: "en_US")
        #expect(DurationText.lineReset(now.addingTimeInterval(130 * 60), now: now, timeZone: zone, locale: locale) == "in 2h 10m")
        #expect(DurationText.lineReset(now.addingTimeInterval(7 * 86_400), now: now, timeZone: zone, locale: locale) == "in 7d")
        let monthly = ISO8601DateFormatter().date(from: "2027-01-06T04:39:00Z")!
        #expect(DurationText.lineReset(monthly, now: now, timeZone: zone, locale: locale) == "Jan 5")
    }
}

@Suite struct UsagePageTests {
    @Test func onlyConfirmedPagesAreLinked() {
        #expect(ProviderID.claude.usagePageURL?.absoluteString == "https://claude.ai/settings/usage")
        #expect(ProviderID.codex.usagePageURL?.absoluteString == "https://chatgpt.com/settings/usage?tab=overview")
        #expect([ProviderID.antigravity, .cursor, .openCode].allSatisfy { $0.usagePageURL == nil })
    }

    @Test func organizationPlansGetANote() {
        func claude(_ account: String) -> String? {
            ClaudeDecoder.planName(profileJSON: Data(#"{"oauthAccount":\#(account)}"#.utf8))
        }
        #expect(ProviderID.claude.usagePageNote(planName: claude(#"{"planDisplayName":"Team"}"#)) != nil)
        #expect(ProviderID.claude.usagePageNote(planName: claude(#"{"organizationType":"claude_team"}"#)) != nil)
        #expect(ProviderID.claude.usagePageNote(planName: claude(#"{"organizationType":"claude_enterprise"}"#)) != nil)
        #expect(ProviderID.claude.usagePageNote(planName: claude(#"{"planDisplayName":"Max"}"#)) == nil)
        #expect(ProviderID.claude.usagePageNote(planName: nil) == nil)
        for plan in ["team", "business", "enterprise", "edu"] {
            #expect(ProviderID.codex.usagePageNote(planName: CodexDecoder.planName(planType: plan)) != nil, "\(plan)")
        }
        #expect(ProviderID.codex.usagePageNote(planName: CodexDecoder.planName(planType: "plus")) == nil)
    }
}
