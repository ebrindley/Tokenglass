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

    @Test func aFullyUsedQuotaIsNotNecessarilyIncludedUsage() {
        let quota = UsageWindow.fromUsedPercent(id: "q", label: "Quota", usedPercent: 100, resetsAt: nil)
        #expect(!quota.limitReached)
        #expect(!quota.includedUsageExhausted)
        let partial = UsageWindow.includedUsage(id: "i", label: "Included", usedPercent: 99.9, resetsAt: nil)
        #expect(!partial.includedUsageExhausted)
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

    @Test func aSignInProblemDoesNotHideTheReadingsAge() throws {
        for (age, old) in [(899.0, false), (901.0, true)] {
            let signedOut = snapshot(remaining: [0.9], age: age, error: .signedOut(for: .claude))
            #expect(StatusEvaluator.isOld(try #require(signedOut.observation), now: now, policy: policy) == old)
        }
    }

    @Test func aStaleReadingCompetesOnWhatItStillProves() {
        let fresh = snapshot(.codex, remaining: [0.66])
        let old = snapshot(.claude, remaining: [0.32], age: 1_440)
        let overall = OverallStatus.compute([fresh, old], now: now, policy: policy)
        #expect(overall.focus == .claude && overall.status == .ok && overall.focusRemaining == 0.32 && overall.focusStale)
        #expect(OverallStatus.compute([fresh], now: now, policy: policy).focusStale == false)

        // Past the warning level it warns. A block may have been lifted since, so a reached limit
        // shows as nearly out, by its share used, with no countdown.
        let low = OverallStatus.compute([fresh, snapshot(.claude, remaining: [0.2], age: 1_440)], now: now, policy: policy)
        #expect(low.status == .low && low.focus == .claude)
        let out = OverallStatus.compute([fresh, snapshot(.claude, remaining: [0.0], blocked: true, reached: true, age: 1_440)],
                                        now: now, policy: policy)
        #expect(out.status == .critical && out.focus == .claude && out.focusStale && out.resetsAt == nil)

        // The menu bar shows the card's number or none: an undated weekly bar is the headline, so a
        // dated 5-hour line under it does not stand in for it.
        let dated = UsageWindow(id: "5h", label: "5h", remaining: 0.3, resetsAt: now.addingTimeInterval(600), display: .companion(of: "w"))
        let weekly = UsageWindow(id: "w", label: "Weekly", remaining: 0.8, resetsAt: nil)
        var mixed = old
        mixed.observation?.windows = [weekly, dated]
        #expect(OverallStatus.compute([snapshot(.codex, remaining: [0.5]), mixed], now: now, policy: policy).focus == .codex)

        // A reset since, or no reset time, leaves nothing proven: the old reading does not compete.
        let reset = snapshot(.claude, remaining: [0.32], age: 1_440, resetIn: -60)
        #expect(OverallStatus.compute([fresh, reset], now: now, policy: policy).focus == .codex)
        var unknown = old
        unknown.observation?.windows[0].resetsAt = nil
        #expect(OverallStatus.compute([fresh, unknown], now: now, policy: policy).focus == .codex)
        #expect(OverallStatus.compute([unknown], now: now, policy: policy).status == .stale)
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
        #expect(ProviderID.allCases.filter { $0.renewalHint != nil } == [.openCode], "only OpenCode renews an expired sign-in itself")
        let savedIDs = ["claude", "codex", "antigravity", "cursor", "openCode"]
        let existing = ProviderID.allCases.filter { savedIDs.contains($0.rawValue) }
        #expect(existing.map(\.rawValue) == savedIDs)
        #expect(existing.map(\.signInCommand) == ["claude auth login", "codex login", "agy", "cursor-agent login", "opencode auth login"])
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

    @Test func theCountdownEndsWhenTheLastReachedLimitResets() {
        let claude = provider(.claude, [window("weekly", used: 100, resetIn: 259_200, reached: true),
                                        window("5h", used: 100, display: .companion(of: "weekly"), resetIn: 7_200, reached: true)])
        #expect(OverallStatus.compute([claude], now: now, policy: policy).resetsAt == now.addingTimeInterval(259_200))
        // An allowance that is used up without blocking does not set the time.
        let codex = provider(.codex, [window("weekly", used: 100, resetIn: 259_200), window("5h", used: 100, resetIn: 7_200, reached: true)])
        #expect(OverallStatus.compute([codex], now: now, policy: policy).resetsAt == now.addingTimeInterval(7_200))
    }

    @Test func aWorkingProviderOutranksProblems() {
        let overall = OverallStatus.compute([
            ProviderSnapshot(provider: .antigravity, available: true, lastError: .failed("agy did not answer")),
            snapshot(.cursor, remaining: [0.9], error: .signedOut(command: "cursor-agent login", expired: false)),
            snapshot(.codex, remaining: [0.3], age: 3_600, resetIn: -60),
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

    func window(_ id: String, used: Double, display: UsageWindow.Display = .bar, resetIn: TimeInterval = 3_600,
                reached: Bool = false, affectsStatus: Bool = true) -> UsageWindow {
        .fromUsedPercent(id: id, label: id, usedPercent: used, resetsAt: now.addingTimeInterval(resetIn), limitReached: reached,
                         display: display, affectsProviderStatus: affectsStatus)
    }

    func reading(_ id: ProviderID, _ windows: [UsageWindow]) -> UsageReading {
        UsageReading(provider: id, planName: nil, observedAt: now, windows: windows)
    }

    func provider(_ id: ProviderID, _ windows: [UsageWindow]) -> ProviderSnapshot {
        ProviderSnapshot(provider: id, available: true, observation: reading(id, windows))
    }

    func headline(_ reading: UsageReading, policy: StatusPolicy = .default) -> String? {
        StatusEvaluator.headlineWindow(reading, now: now, policy: policy)?.id
    }

    @Test func theHeadlineIsTheMostUsedBar() {
        // Half the month is used but none of the week.
        #expect(headline(reading(.openCode, [window("weekly", used: 0), window("rolling", used: 40, display: .companion(of: "weekly")),
                                             window("monthly", used: 50, display: .companion(of: "weekly"))])) == "weekly")
        #expect(headline(reading(.antigravity, [window("a", used: 20), window("b", used: 45),
                                                window("fable", used: 90, affectsStatus: false)])) == "b")
        #expect(headline(reading(.claude, [window("weekly", used: 50, resetIn: -60)])) == nil)
    }

    @Test func aLineTakesOverOnceItWarnsOrIsReached() {
        func claude(fiveHour used: Double, reached: Bool = false) -> UsageReading {
            reading(.claude, [window("weekly", used: 30), window("5h", used: used, display: .companion(of: "weekly"), reached: reached)])
        }
        #expect(headline(claude(fiveHour: 74)) == "weekly")
        #expect(headline(claude(fiveHour: 75)) == "5h")
        // 74.6% shows as 75%, so it warns like 75% does.
        #expect(headline(claude(fiveHour: 74.6)) == "5h")
        #expect(headline(claude(fiveHour: 60), policy: StatusPolicy(lowThreshold: 0.5)) == "5h")
        #expect(headline(claude(fiveHour: 100, reached: true)) == "5h")
        // Only a line more used than the bar takes over; a tie stays on the bar.
        #expect(headline(reading(.claude, [window("weekly", used: 80), window("5h", used: 80, display: .companion(of: "weekly"))])) == "weekly")
    }

    @Test func aLineWhoseBarHasResetCountsAsABar() {
        // Group a's week has reset, so its 5-hour line stands alone and is more used than group b's week.
        #expect(headline(reading(.antigravity, [window("a", used: 90, resetIn: -60), window("a5h", used: 60, display: .companion(of: "a")),
                                                window("b", used: 20)])) == "a5h")
    }

    @Test func theMenuBarComparesWeeklyLimits() {
        func openCode(monthly used: Double) -> ProviderSnapshot {
            provider(.openCode, [window("weekly", used: 0), window("monthly", used: used, display: .companion(of: "weekly"))])
        }
        let codex = provider(.codex, [window("weekly", used: 25), window("5h", used: 62.5, display: .companion(of: "weekly"))])

        let quiet = OverallStatus.compute([openCode(monthly: 50), codex], now: now, policy: policy)
        #expect(quiet.status == .ok)
        #expect(quiet.focus == .codex)
        #expect(quiet.focusRemaining == 0.75)
        #expect(quiet.lowestRemaining == 0.375)

        let warning = OverallStatus.compute([openCode(monthly: 75), codex], now: now, policy: policy)
        #expect(warning.status == .low)
        #expect(warning.focus == .openCode)
        #expect(warning.focusRemaining == 0.25)
    }

    @Test func aMonthlyOnlyProviderLeadsWhenAloneOrWarning() {
        func cursor(_ used: Double) -> ProviderSnapshot { provider(.cursor, [window("auto", used: used), window("api", used: 0)]) }
        let claude = provider(.claude, [window("weekly", used: 25)])
        #expect(OverallStatus.compute([cursor(62.5), claude], now: now, policy: policy).focus == .claude)
        #expect(OverallStatus.compute([claude, cursor(62.5)], now: now, policy: policy).focus == .claude)
        #expect(OverallStatus.compute([cursor(62.5)], now: now, policy: policy).focus == .cursor)
        #expect(OverallStatus.compute([claude, cursor(87.5)], now: now, policy: policy).focus == .cursor)

        // A provider with no number, because it reported no limits or they all reset since the last
        // refresh, has no headline: it neither displaces Cursor nor shows a made-up 0%.
        for empty in [provider(.codex, []), provider(.codex, [window("weekly", used: 50, resetIn: -60)])] {
            let overall = OverallStatus.compute([cursor(62.5), empty], now: now, policy: policy)
            #expect(overall.focus == .cursor)
            #expect(overall.focusRemaining == 0.375)
            #expect(OverallStatus.compute([empty], now: now, policy: policy).focusRemaining == nil)
        }
    }

    @Test func savedOrderIsNormalised() {
        let defaults: [ProviderID] = [.claude, .codex, .antigravity, .copilot, .openCode, .cursor, .grok]
        #expect(ProviderID.ordered([]) == defaults)
        let rest = defaults.filter { $0 != .cursor && $0 != .codex }
        #expect(ProviderID.ordered(["cursor", "bogus", "codex", "cursor"]) == [.cursor, .codex] + rest)
        let saved = ["openCode", "cursor", "claude", "antigravity", "codex"]
        #expect(ProviderID.ordered(saved).map(\.rawValue) == saved + ["copilot", "grok"])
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

    @Test func beyondAWeekShowsTheDate() {
        let now = ISO8601DateFormatter().date(from: "2026-12-06T02:00:00Z")!
        let zone = TimeZone(identifier: "America/New_York")!
        func text(_ date: Date) -> String { DurationText.reset(date, now: now, timeZone: zone, locale: Locale(identifier: "en_US")) }
        #expect(text(now.addingTimeInterval(7 * 86_400)) == "in 7d (Sat, 9:00\u{202F}PM EST)")
        #expect(text(now.addingTimeInterval(7 * 86_400 + 1)) == "in 7d (Dec 12)")
        // 11:59 PM and midnight in New York, on the same UTC day.
        #expect(text(ISO8601DateFormatter().date(from: "2027-01-06T04:59:00Z")!) == "in 31d (Jan 5)")
        #expect(text(ISO8601DateFormatter().date(from: "2027-01-06T05:00:00Z")!) == "in 31d (Jan 6)")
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

    @Test func cardHeadersLeadToEachProvider() {
        #expect([ProviderID.claude, .codex].allSatisfy { $0.homePageURL == $0.usagePageURL })
        #expect(ProviderID.cursor.homePageURL?.absoluteString == "https://cursor.com/dashboard/")
        #expect(ProviderID.openCode.homePageURL?.absoluteString == "https://opencode.ai/console/")
        #expect(ProviderID.antigravity.homePageURL == nil)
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
