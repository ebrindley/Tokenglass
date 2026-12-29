import Foundation
import Testing
@testable import TokenglassKit

@Suite struct UsageAlertsTests {
    let start = Date(timeIntervalSince1970: 1_797_000_000)
    let policy = StatusPolicy.default

    func window(_ id: String = "weekly", _ label: String = "Weekly limit", used: Double, resetsIn: TimeInterval? = 3 * 86_400,
                reached: Bool = false, display: UsageWindow.Display = .bar, at now: Date? = nil) -> UsageWindow {
        .fromUsedPercent(id: id, label: label, usedPercent: used, resetsAt: resetsIn.map { (now ?? start).addingTimeInterval($0) },
                         limitReached: reached, display: display)
    }

    func snapshot(_ windows: [UsageWindow], _ provider: ProviderID = .claude, blocked: Bool = false, at now: Date? = nil,
                  error: ProviderError? = nil) -> ProviderSnapshot {
        ProviderSnapshot(provider: provider, available: true,
                         observation: UsageReading(provider: provider, planName: nil, observedAt: now ?? start, windows: windows, blocked: blocked),
                         lastError: error)
    }

    /// What the app does with each reading: forget what no longer holds, then post what is due.
    func check(_ alerts: inout UsageAlerts, _ snapshot: ProviderSnapshot, at now: Date? = nil) -> UsageAlert? {
        alerts.update(snapshot, now: now ?? start, policy: policy)
        let alert = alerts.due(snapshot, now: now ?? start, policy: policy)
        if let alert { alerts.markPosted(alert) }
        return alert
    }

    @Test func eachLevelIsPostedOnce() throws {
        var alerts = UsageAlerts()
        #expect(check(&alerts, snapshot([window(used: 89)])) == nil)
        let first = try #require(check(&alerts, snapshot([window(used: 90)])))
        #expect(first.title == "Claude is near a limit")
        #expect(first.body.hasPrefix("Weekly limit: 90% used. Resets in 3d ("))
        #expect(first.identifier == "claude-weekly-nearLimit")
        #expect(!first.playsSound)
        #expect(check(&alerts, snapshot([window(used: 97)])) == nil)
        let out = try #require(check(&alerts, snapshot([window(used: 100, reached: true)], blocked: true)))
        #expect(out.title == "Claude is out")
        #expect(out.body.hasPrefix("Weekly limit reached. Resets in 3d ("))
        #expect(out.playsSound)
        #expect(check(&alerts, snapshot([window(used: 100, reached: true)], blocked: true)) == nil)
    }

    @Test func anotherLimitGetsItsOwnAlert() throws {
        var alerts = UsageAlerts()
        let weekly = window(used: 95)
        #expect(check(&alerts, snapshot([weekly])) != nil)
        let session = window("session", "5h limit", used: 92, resetsIn: 3_600, display: .companion(of: "weekly"))
        let alert = try #require(check(&alerts, snapshot([weekly, session])))
        #expect(alert.body.hasPrefix("5h limit: 92% used. Resets in 1h ("))
        #expect(!alert.body.contains("Weekly"))
    }

    @Test func limitsThatCrossTogetherShareOneAlert() throws {
        var alerts = UsageAlerts()
        let both = snapshot([window(used: 91), window("session", "5h limit", used: 100, resetsIn: 3_600, reached: true,
                                                      display: .companion(of: "weekly"))], blocked: true)
        let alert = try #require(check(&alerts, both))
        #expect(alert.title == "Claude is out")
        #expect(alert.identifier == "claude-session-reached")
        let lines = alert.body.components(separatedBy: "\n")
        #expect(lines.count == 2 && lines[0].hasPrefix("5h limit reached.") && lines[1].hasPrefix("Weekly limit: 91% used."))
        #expect(check(&alerts, both) == nil)
    }

    @Test func aModelLimitIsNotAnAlert() {
        var alerts = UsageAlerts()
        var fable = window("fable", "Fable", used: 100, reached: true)
        fable.affectsProviderStatus = false
        #expect(check(&alerts, snapshot([window(used: 20), fable])) == nil)
    }

    @Test(arguments: [ProviderID.cursor, .openCode])
    func fullIncludedUsageIsItsOwnLevel(provider: ProviderID) throws {
        var alerts = UsageAlerts()
        func included(_ used: Double) -> UsageWindow {
            .includedUsage(id: "auto", label: "Cursor Models", usedPercent: used, resetsAt: nil)
        }
        #expect(check(&alerts, snapshot([included(92)], provider)) != nil)
        let full = try #require(check(&alerts, snapshot([included(100)], provider)))
        #expect(full.title == "\(provider.displayName) included usage is used up")
        #expect(full.body == "Cursor Models: 100% of included usage.")
        #expect(!full.playsSound)
        #expect(check(&alerts, snapshot([included(100)], provider)) == nil)
    }

    @Test func aFullLimitThatDoesNotBlockIsNotReached() {
        var alerts = UsageAlerts()
        #expect(check(&alerts, snapshot([window(used: 91)], .codex)) != nil)
        #expect(check(&alerts, snapshot([window(used: 100)], .codex)) == nil)
    }

    @Test func antigravityNamesTheModelGroup() throws {
        var alerts = UsageAlerts()
        let windows = AntigravityDecoder.arrange([window("w", used: 10), window("s", "5h limit", used: 95, resetsIn: nil)], group: "Gemini Models")
            + AntigravityDecoder.arrange([window("3p", used: 93, resetsIn: nil)], group: "Claude and GPT models")
        let alert = try #require(check(&alerts, snapshot(windows, .antigravity)))
        #expect(alert.body == "Gemini Models 5h limit: 95% used.\nClaude and GPT models: 93% used.")
    }

    @Test func anAccountBlockHasNoResetAndClearsWithTheBlock() throws {
        var alerts = UsageAlerts()
        let capped = snapshot([window(used: 40)], .codex, blocked: true)
        let alert = try #require(check(&alerts, capped))
        #expect(alert.title == "Codex is out")
        #expect(alert.body == "The plan is blocked. Check your usage for details.")
        // Neither time nor the weekly reset clears it.
        let later = start.addingTimeInterval(4 * 86_400)
        #expect(check(&alerts, snapshot([window(used: 2, at: later)], .codex, blocked: true, at: later), at: later) == nil)
        #expect(check(&alerts, snapshot([window(used: 2, at: later)], .codex, at: later), at: later) == nil)
        #expect(check(&alerts, snapshot([window(used: 2, at: later)], .codex, blocked: true, at: later), at: later) != nil)
    }

    // MARK: When a limit may alert again

    @Test func aRecoveryAllowsAnotherAlert() {
        var alerts = UsageAlerts()
        #expect(check(&alerts, snapshot([window(used: 95)])) != nil)
        #expect(check(&alerts, snapshot([window(used: 5)])) == nil)
        #expect(check(&alerts, snapshot([window(used: 91)])) != nil)
    }

    @Test func aNewCycleAlertsAgainEvenWhenTheRecoveryWasMissed() {
        var alerts = UsageAlerts()
        #expect(check(&alerts, snapshot([window(used: 95, resetsIn: 3_600)])) != nil)
        let next = start.addingTimeInterval(2 * 86_400)
        #expect(check(&alerts, snapshot([window(used: 95, resetsIn: 3_600, at: next)], at: next), at: next) != nil)
    }

    @Test func aMovedResetTimeIsNotANewCycle() {
        var alerts = UsageAlerts()
        // Each reading puts the reset an hour ahead, past the one before it.
        for minutes in stride(from: 0.0, through: 180, by: 45) {
            let now = start.addingTimeInterval(minutes * 60)
            let alert = check(&alerts, snapshot([window(used: 95, resetsIn: 3_600, at: now)], at: now), at: now)
            #expect((alert != nil) == (minutes == 0), "\(minutes)")
        }
        // Nor is a reset time that goes missing.
        let last = start.addingTimeInterval(181 * 60)
        #expect(check(&alerts, snapshot([window(used: 95, resetsIn: nil)], at: last), at: last) == nil)
    }

    @Test func aReadingFromBeforeTheResetIsNotANewCycle() {
        var alerts = UsageAlerts()
        #expect(check(&alerts, snapshot([window(used: 95, resetsIn: 480)])) != nil)
        let before = start.addingTimeInterval(300), after = start.addingTimeInterval(540)
        let withoutReset = snapshot([window(used: 96, resetsIn: nil)], at: before)
        #expect(check(&alerts, withoutReset, at: before) == nil)
        #expect(check(&alerts, withoutReset, at: after) == nil, "the reading is older than the reset")
        #expect(check(&alerts, snapshot([window(used: 96, resetsIn: nil)], at: after), at: after) != nil)
    }

    @Test func aHigherLevelKeepsTheKnownResetTime() throws {
        var alerts = UsageAlerts()
        #expect(check(&alerts, snapshot([window(used: 92, resetsIn: 3_600)])) != nil)
        #expect(check(&alerts, snapshot([window(used: 100, resetsIn: nil, reached: true)], blocked: true)) != nil)
        alerts = try JSONDecoder().decode(UsageAlerts.self, from: JSONEncoder().encode(alerts))
        let next = start.addingTimeInterval(2 * 86_400)
        #expect(check(&alerts, snapshot([window(used: 91, at: next)], at: next), at: next) != nil)
    }

    @Test func errorsOldReadingsAndMissingLimitsChangeNothing() {
        var alerts = UsageAlerts()
        let session = window("session", "5h limit", used: 10, display: .companion(of: "weekly"))
        #expect(check(&alerts, snapshot([window(used: 95), session])) != nil)
        let posted = alerts
        let hours = start.addingTimeInterval(6 * 3_600)
        #expect(check(&alerts, snapshot([window(used: 5)], error: .signedOut(for: .claude))) == nil)
        #expect(check(&alerts, snapshot([window(used: 5)]), at: hours) == nil, "an old reading")
        #expect(check(&alerts, ProviderSnapshot(provider: .claude, available: true, lastError: .failed("offline"))) == nil)
        #expect(check(&alerts, snapshot([session])) == nil, "the weekly limit is missing")
        #expect(alerts == posted)
        #expect(check(&alerts, snapshot([window(used: 96), session])) == nil)
    }

    @Test func aRestartRemembers() throws {
        var alerts = UsageAlerts()
        #expect(check(&alerts, snapshot([window(used: 95)])) != nil)
        var restored = try JSONDecoder().decode(UsageAlerts.self, from: JSONEncoder().encode(alerts))
        #expect(restored == alerts)
        #expect(check(&restored, snapshot([window(used: 96)])) == nil)
        #expect(check(&restored, snapshot([window(used: 100, reached: true)], blocked: true)) != nil)
    }

    @Test func providersAreSeparate() {
        var alerts = UsageAlerts()
        #expect(check(&alerts, snapshot([window(used: 95)])) != nil)
        #expect(check(&alerts, snapshot([window(used: 95)], .codex)) != nil)
        #expect(check(&alerts, snapshot([window(used: 5)], .codex)) == nil)
        #expect(check(&alerts, snapshot([window(used: 95)])) == nil)
    }
}
