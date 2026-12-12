import Foundation
import Testing
@testable import TokenglassKit

private func utc(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

private let ny = "America/New_York"

@Suite struct ClaudeUsageParsingTests {
    let now = utc("2026-12-06T15:00:00Z")

    func parse(_ text: String) throws -> UsageReading {
        try ClaudeDecoder.observation(usageText: text, planName: "Claude Ultra", now: now)
    }

    @Test func fixtureGivesWeeklyWindowsAndIgnoresContributingSection() throws {
        let stream = try fixture("claude-usage-stream", extension: "jsonl")
        guard case .usage(_, let text, let expiresAt) = ClaudeUsageCommand.interpret(stream, complete: true) else {
            Issue.record("fixture was not accepted as a local /usage run")
            return
        }
        #expect(abs((expiresAt ?? .distantPast).timeIntervalSince(utc("2026-12-16T09:43:40Z")) - 0.989) < 0.001)
        let reading = try parse(text)
        #expect(reading.windows.map(\.label) == ["Weekly, all models", "Weekly, Fable"])
        #expect(reading.windows.map(\.id) == ["weekly-all-models", "weekly-fable"])
        #expect(abs((reading.windows[0].remaining ?? 0) - 0.73) < 0.0001)
        #expect(abs((reading.windows[1].remaining ?? 0) - 0.88) < 0.0001)
        #expect(reading.windows[0].resetsAt == utc("2026-12-11T17:00:00Z"))
        #expect(reading.windows[1].resetsAt == utc("2026-12-11T16:59:00Z"))
        #expect(reading.planName == "Claude Ultra")
        #expect(reading.windows.allSatisfy { !$0.limitReached })
    }

    @Test func labelsAndLimitReached() throws {
        let reading = try parse("""
        You are currently using your subscription to power your Claude Code usage

        Current session: 100% used · resets 3pm (\(ny))
        Current week (all models): 99% used
        Current week (Sonnet): 100% used · resets Dec 8 at 3:30pm (\(ny))
        Current extra: 5% used
        """)
        #expect(reading.windows.map(\.label) == ["5-hour", "Weekly, all models", "Weekly, Sonnet", "extra"])
        #expect(reading.windows.map(\.limitReached) == [true, false, true, false])
        #expect(reading.windows[1].resetsAt == nil)
        #expect(reading.windows[0].resetsAt == utc("2026-12-06T20:00:00Z"))
    }

    @Test func modelLimitDoesNotBlockTheWholePlan() throws {
        let usage = try parse("Current week (all models): 27% used\nCurrent week (Sonnet): 100% used")
        #expect(usage.windows.map(\.affectsProviderStatus) == [true, false])
        #expect(usage.windows.last?.limitReached == true)
    }

    @Test func unknownLineFailsTheWholeReading() {
        #expect(throws: ClaudeDecoder.ParseError.self) {
            try parse("Current week (all models): 27% used\nSomething new: here\n")
        }
        #expect(throws: ClaudeDecoder.ParseError.self) {
            try parse("Current week (all models): 27 percent used\n")
        }
    }

    @Test func noWindowsFails() {
        #expect(throws: ClaudeDecoder.ParseError.self) {
            try parse("You are currently using your subscription to power your Claude Code usage\n\nWhat's contributing to your usage?\n")
        }
    }

    @Test func signedOutAndApiKeyAccounts() {
        for text in ["Not logged in · Please run /login",
                     "You are currently using your API key to power your Claude Code usage\n\n/usage is only available for subscription plans",
                     "You are currently using your Console account"] {
            #expect(throws: ProviderError.signedOut(for: .claude)) { try parse(text) }
        }
    }

    @Test func nonAsciiDigitsFailTheReadingInsteadOfCrashing() {
        #expect(throws: ClaudeDecoder.ParseError.self) { try parse("Current session: ١٠٠% used") }
        #expect(throws: ClaudeDecoder.ParseError.self) { try parse("Current session: 5٠% used") }
        #expect(throws: ClaudeDecoder.ParseError.self) { try parse("Current session: " + String(repeating: "9", count: 400) + "% used") }
    }

    @Test func unfamiliarTextIsAFailureNotSignedOut() {
        #expect(throws: ClaudeDecoder.ParseError.self) { try parse("Usage is unavailable right now") }
    }
}

@Suite struct ClaudeResetTimeTests {
    func parse(_ text: String, at now: String) -> Date? { ClaudeResetTime.parse(text, now: utc(now)) }

    @Test func dateAndTimeForms() {
        #expect(parse("Dec 11 at 12pm (\(ny))", at: "2026-12-06T15:00:00Z") == utc("2026-12-11T17:00:00Z"))
        #expect(parse("Dec 11 at 11:59am (\(ny))", at: "2026-12-06T15:00:00Z") == utc("2026-12-11T16:59:00Z"))
        #expect(parse("Dec 11 at 12am (\(ny))", at: "2026-12-06T15:00:00Z") == utc("2026-12-11T05:00:00Z"))
    }

    @Test func timeOnlyMeansNextOccurrence() {
        #expect(parse("3pm (\(ny))", at: "2026-12-06T15:00:00Z") == utc("2026-12-06T20:00:00Z"))
        #expect(parse("3:30pm (\(ny))", at: "2026-12-06T21:00:00Z") == utc("2026-12-07T20:30:00Z"))
    }

    @Test func midnightBoundary() {
        // 23:59 on Dec 5 in New York: midnight is a minute away.
        #expect(parse("12am (\(ny))", at: "2026-12-06T04:59:00Z") == utc("2026-12-06T05:00:00Z"))
        #expect(parse("12am (\(ny))", at: "2026-12-06T05:00:01Z") == utc("2026-12-06T05:00:00Z"))
        #expect(parse("11:59pm (\(ny))", at: "2026-12-06T05:00:01Z") == utc("2026-12-06T04:59:00Z"))
        #expect(parse("Dec 6 at 12am (\(ny))", at: "2026-12-06T04:59:00Z") == utc("2026-12-06T05:00:00Z"))
    }

    @Test func decemberToJanuaryRollover() {
        #expect(parse("Jan 2 at 9am (\(ny))", at: "2026-12-30T12:00:00Z") == utc("2027-01-02T14:00:00Z"))
        // January date seen from early January stays in the same year.
        #expect(parse("Jan 5 at 9am (\(ny))", at: "2027-01-03T12:00:00Z") == utc("2027-01-05T14:00:00Z"))
    }

    @Test func daylightSavingChange() {
        // US clocks spring forward on 2026-03-08: noon is UTC-4 that day, UTC-5 the day before.
        #expect(parse("Mar 8 at 12pm (\(ny))", at: "2026-03-07T17:00:00Z") == utc("2026-03-08T16:00:00Z"))
        // 3pm EST on Mar 7; the next 9am is 17 hours away because the day is 23 hours long.
        #expect(parse("9am (\(ny))", at: "2026-03-07T20:00:00Z") == utc("2026-03-08T13:00:00Z"))
    }

    @Test func nonexistentLocalTimeIsRejected() {
        // 2:30am does not exist in New York on 2026-03-08.
        #expect(parse("Mar 8 at 2:30am (\(ny))", at: "2026-03-07T17:00:00Z") == nil)
        #expect(parse("Mar 8 at 3:30am (\(ny))", at: "2026-03-07T17:00:00Z") == utc("2026-03-08T07:30:00Z"))
        #expect(parse("Mar 8 at ١٢pm (\(ny))", at: "2026-03-07T17:00:00Z") == nil)
    }

    @Test func otherZones() {
        #expect(parse("Dec 7 at 9am (Asia/Kolkata)", at: "2026-12-06T15:00:00Z") == utc("2026-12-07T03:30:00Z"))
    }

    @Test func rejectsWhatItCannotPlace() {
        #expect(parse("Dec 11 at 12pm (Mars/Olympus)", at: "2026-12-06T15:00:00Z") == nil)
        #expect(parse("Dec 11 at 12pm", at: "2026-12-06T15:00:00Z") == nil)
        #expect(parse("Feb 30 at 12pm (\(ny))", at: "2026-02-27T15:00:00Z") == nil)
        #expect(parse("Dec 11 at 13pm (\(ny))", at: "2026-12-06T15:00:00Z") == nil)
        #expect(parse("soon", at: "2026-12-06T15:00:00Z") == nil)
        // More than 8 days ahead, and more than 12 hours ago.
        #expect(parse("Dec 20 at 12pm (\(ny))", at: "2026-12-06T15:00:00Z") == nil)
        #expect(parse("Dec 5 at 12pm (\(ny))", at: "2026-12-06T15:00:00Z") == nil)
        // A few hours ago is still placed; the status code drops the passed window.
        #expect(parse("Dec 6 at 6am (\(ny))", at: "2026-12-06T15:00:00Z") == utc("2026-12-06T11:00:00Z"))
    }

    @Test func unknownZoneKeepsTheWindowWithoutAReset() throws {
        let reading = try ClaudeDecoder.observation(
            usageText: "Current week (all models): 27% used · resets Dec 11 at 12pm (Mars/Olympus)",
            planName: nil, now: utc("2026-12-06T15:00:00Z"))
        #expect(reading.windows.count == 1)
        #expect(reading.windows[0].resetsAt == nil)
    }
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(executable: URL, arguments: [String], environment: [String: String], directory: URL,
                          directoryExisted: Bool, directoryEmpty: Bool)] = []
    var calls: [(executable: URL, arguments: [String], environment: [String: String], directory: URL,
                 directoryExisted: Bool, directoryEmpty: Bool)] { lock.withLock { _calls } }
    func record(_ call: (executable: URL, arguments: [String], environment: [String: String], directory: URL,
                         directoryExisted: Bool, directoryEmpty: Bool)) { lock.withLock { _calls.append(call) } }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Date
    init(_ now: Date) { _now = now }
    var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
}

final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var _data: Data
    init(_ data: Data) { _data = data }
    var data: Data { get { lock.withLock { _data } } set { lock.withLock { _data = newValue } } }
}

@Suite struct ClaudeProviderTests {
    let usageText = "You are currently using your subscription to power your Claude Code usage\n\n"
        + "Current week (all models): 27% used · resets Dec 11 at 12pm (\(ny))\n\nWhat's contributing to your usage?\n"

    func resultJSON(text: String? = nil, localCommand: String? = "usage", turns: Int = 0, cost: Double = 0,
                    inputTokens: Int = 0, expires: String? = "2026-12-16T09:43:40.989Z", dropping: [String] = []) -> Data {
        var object: [String: Any] = [
            "type": "result", "subtype": "success", "is_error": false, "num_turns": turns, "total_cost_usd": cost,
            "usage": ["input_tokens": inputTokens, "output_tokens": 0, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0],
            "session_id": "00000000-0000-0000-0000-000000000000", "result": text ?? usageText,
        ]
        if let localCommand { object["local_command"] = localCommand }
        if let expires { object["credential_expires_at"] = expires }
        for key in dropping {
            if key.hasPrefix("usage.") {
                var usage = object["usage"] as! [String: Any]
                usage[String(key.dropFirst("usage.".count))] = nil
                object["usage"] = usage
            } else {
                object[key] = nil
            }
        }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    struct Setup: @unchecked Sendable {
        var home: URL
        var provider: ClaudeProvider
        var recorder: Recorder
        var output: Output
        var clock: TestClock
        var defaults: UserDefaults
        var suite: String
    }

    func makeSetup(version: String = "2.1.337", output: Data? = nil, now: String = "2026-12-06T15:00:00Z",
                   appVersion: String = "1.0.0", timedOut: Bool = false, truncated: Bool = false) throws -> Setup {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tg-claude-\(UUID().uuidString)")
        let versions = home.appendingPathComponent(".local/share/claude/versions")
        try FileManager.default.createDirectory(at: versions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        try install(version: version, in: home)
        try fixture("claude-profile").write(to: home.appendingPathComponent(".claude.json"))

        let suite = "tg-claude-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let recorder = Recorder()
        let out = Output(output ?? resultJSON())
        let clock = TestClock(utc(now))
        let provider = ClaudeProvider(home: home, timeout: 30, clock: { clock.now }, defaults: defaults, appVersion: appVersion) { executable, arguments, environment, directory, _ in
            var isDirectory: ObjCBool = false
            let existed = FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) && isDirectory.boolValue
            let empty = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? ["x"]).isEmpty
            recorder.record((executable, arguments, environment, directory, existed, empty))
            return ProcessRunner.Result(status: timedOut ? 143 : 0, output: out.data, timedOut: timedOut, truncated: truncated)
        }
        return Setup(home: home, provider: provider, recorder: recorder, output: out, clock: clock, defaults: defaults, suite: suite)
    }

    func install(version: String, in home: URL) throws {
        let target = home.appendingPathComponent(".local/share/claude/versions/\(version)")
        try Data("#!/bin/sh\n".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        let launcher = home.appendingPathComponent(".local/bin/claude")
        try? FileManager.default.removeItem(at: launcher)
        try FileManager.default.createSymbolicLink(at: launcher, withDestinationURL: target)
    }

    func cleanUp(_ setup: Setup) {
        try? FileManager.default.removeItem(at: setup.home)
        setup.defaults.removePersistentDomain(forName: setup.suite)
    }

    @Test func readsUsageWithTheLocalCommandInAnEmptyTemporaryDirectory() async throws {
        let setup = try makeSetup()
        defer { cleanUp(setup) }
        let reading = try await setup.provider.fetch(interactive: false)
        #expect(reading.windows.map(\.label) == ["Weekly, all models"])
        #expect(reading.planName == "Claude Ultra")
        let call = try #require(setup.recorder.calls.first)
        #expect(call.arguments == ["-p", "/usage", "--safe-mode", "--no-session-persistence", "--output-format", "stream-json", "--verbose"])
        #expect(call.executable.lastPathComponent == "claude")
        #expect(call.directoryExisted && call.directoryEmpty)
        #expect(!FileManager.default.fileExists(atPath: call.directory.path))
        #expect(Set(call.environment.keys).isSubset(of: ["HOME", "PATH", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR", "SHELL"]))
        #expect(call.environment["PATH"]?.hasSuffix("/usr/bin:/bin:/usr/sbin:/sbin") == true)
        #expect(call.environment["HOME"] != nil)
    }

    @Test func environmentCopiesOnlyTheAllowlist() {
        let home = URL(fileURLWithPath: "/Users/someone")
        let environment = ClaudeUsageCommand.environment(home: home, base: [
            "HOME": "/Users/someone", "USER": "someone", "LANG": "en_US.UTF-8", "PATH": "/custom",
            "ANTHROPIC_API_KEY": "secret", "CLAUDE_CONFIG_DIR": "/elsewhere", "AWS_PROFILE": "x",
        ])
        #expect(Set(environment.keys) == ["HOME", "USER", "LANG", "PATH"])
        #expect(environment["PATH"]?.contains("/custom") == false)
        #expect(environment["PATH"]?.hasPrefix("/Users/someone/.npm-global/bin:") == true)
    }

    @Test func notInstalledWithoutClaude() async throws {
        let setup = try makeSetup()
        defer { cleanUp(setup) }
        try FileManager.default.removeItem(at: setup.home.appendingPathComponent(".local/bin/claude"))
        await #expect(throws: ProviderError.notInstalled) { try await setup.provider.fetch(interactive: false) }
        #expect(setup.recorder.calls.isEmpty)
    }

    @Test func signedOutNeedsNoVersionLockout() async throws {
        let setup = try makeSetup(output: resultJSON(text: "Not logged in · Please run /login", localCommand: nil))
        defer { cleanUp(setup) }
        await #expect(throws: ProviderError.signedOut(for: .claude)) { try await setup.provider.fetch(interactive: false) }
        setup.output.data = resultJSON()
        _ = try await setup.provider.fetch(interactive: false)
        #expect(setup.recorder.calls.count == 2)
    }

    @Test func failureWithoutAModelRunDoesNotLockOut() async throws {
        let setup = try makeSetup(output: resultJSON(text: "Something went wrong", localCommand: nil))
        defer { cleanUp(setup) }
        await #expect(throws: ProviderError.failed("Unexpected Claude response")) { try await setup.provider.fetch(interactive: false) }
        setup.output.data = resultJSON()
        let reading = try await setup.provider.fetch(interactive: false)
        #expect(reading.windows.count == 1)
        #expect(setup.recorder.calls.count == 2)
    }

    @Test(arguments: [
        (nil as String?, 1, 0.0, 0),
        ("usage", 1, 0.0, 0),
        ("usage", 0, 0.0021, 0),
        ("usage", 0, 0.0, 120),
    ])
    func modelRequestStopsTheCommandForThatVersion(localCommand: String?, turns: Int, cost: Double, tokens: Int) async throws {
        let bad = resultJSON(text: "Some model answer", localCommand: localCommand, turns: turns, cost: cost, inputTokens: tokens)
        let setup = try makeSetup(output: bad)
        defer { cleanUp(setup) }
        let message = "Claude Code's /usage changed; update Tokenglass"
        await #expect(throws: ProviderError.unsupported(message)) { try await setup.provider.fetch(interactive: false) }
        #expect(setup.recorder.calls.count == 1)

        // Even if a later run would be fine, the command is not started again for this version.
        setup.output.data = resultJSON()
        await #expect(throws: ProviderError.unsupported(message)) { try await setup.provider.fetch(interactive: false) }
        #expect(setup.recorder.calls.count == 1)

        // The lockout survives a restart (same defaults, new provider).
        let restarted = ClaudeProvider(home: setup.home, timeout: 30, clock: { setup.clock.now }, defaults: setup.defaults, appVersion: "1.0.0") { _, _, _, _, _ in
            setup.recorder.record((URL(fileURLWithPath: "/"), [], [:], URL(fileURLWithPath: "/"), false, false))
            return nil
        }
        await #expect(throws: ProviderError.unsupported(message)) { try await restarted.fetch(interactive: false) }
        #expect(setup.recorder.calls.count == 1)

        // Updating Tokenglass tries again.
        let updatedApp = ClaudeProvider(home: setup.home, timeout: 30, clock: { setup.clock.now }, defaults: setup.defaults, appVersion: "1.1.0") { _, _, _, _, _ in
            setup.recorder.record((URL(fileURLWithPath: "/"), [], [:], URL(fileURLWithPath: "/"), false, false))
            return ProcessRunner.Result(status: 0, output: setup.output.data)
        }
        _ = try await updatedApp.fetch(interactive: false)
        #expect(setup.recorder.calls.count == 2)

        // A new Claude Code version is tried again.
        try install(version: "2.1.400", in: setup.home)
        let reading = try await setup.provider.fetch(interactive: false)
        #expect(reading.windows.count == 1)
        #expect(setup.recorder.calls.count == 3)
    }

    private let changed = ProviderError.unsupported("Claude Code's /usage changed; update Tokenglass")
    private let paused = ProviderError.unsupported("Claude Code isn't answering /usage; trying again tomorrow")

    @Test func threeTimeoutsInARowPauseForADay() async throws {
        let setup = try makeSetup(output: Data(), timedOut: true)
        defer { cleanUp(setup) }
        for _ in 0..<2 {
            await #expect(throws: ProviderError.failed("Claude Code did not answer")) { try await setup.provider.fetch(interactive: false) }
        }
        await #expect(throws: paused) { try await setup.provider.fetch(interactive: false) }
        await #expect(throws: paused) { try await setup.provider.fetch(interactive: false) }
        #expect(setup.recorder.calls.count == 3)

        // The pause is stored, so a restart does not forget it.
        let restarted = ClaudeProvider(home: setup.home, timeout: 30, clock: { setup.clock.now }, defaults: setup.defaults, appVersion: "1.0.0") { _, _, _, _, _ in
            setup.recorder.record((URL(fileURLWithPath: "/"), [], [:], URL(fileURLWithPath: "/"), false, false))
            return nil
        }
        await #expect(throws: paused) { try await restarted.fetch(interactive: false) }
        #expect(setup.recorder.calls.count == 3)

        // A day later the command is tried again (Claude Code may simply have been offline).
        setup.clock.now = setup.clock.now.addingTimeInterval(24 * 60 * 60 + 1)
        // A timed-out run is never accepted, even one carrying a good answer.
        setup.output.data = resultJSON()
        await #expect(throws: ProviderError.failed("Claude Code did not answer")) { try await setup.provider.fetch(interactive: false) }
        #expect(setup.recorder.calls.count == 4)
        let answering = ClaudeProvider(home: setup.home, timeout: 30, clock: { setup.clock.now }, defaults: setup.defaults, appVersion: "1.0.0") { _, _, _, _, _ in
            setup.recorder.record((URL(fileURLWithPath: "/"), [], [:], URL(fileURLWithPath: "/"), false, false))
            return ProcessRunner.Result(status: 0, output: setup.output.data)
        }
        let reading = try await answering.fetch(interactive: false)
        #expect(reading.windows.count == 1)
        #expect(setup.recorder.calls.count == 5)
    }

    func streamWithoutPlanUsage() throws -> Data {
        let lines = try fixture("claude-usage-stream", extension: "jsonl").split(separator: UInt8(ascii: "\n"))
        var events = try lines.map { try #require(try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        events[1]["usage_report"] = ["rate_limits": NSNull()]
        return Data(try events.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").utf8)
    }

    @Test func aPlanUsageReadFailureIsNotAnAmbiguousRun() async throws {
        let setup = try makeSetup(output: try streamWithoutPlanUsage())
        defer { cleanUp(setup) }
        for _ in 0..<4 {
            await #expect(throws: ProviderError.failed(ClaudeProvider.unreadPlanMessage)) { try await setup.provider.fetch(interactive: false) }
        }
        #expect(setup.recorder.calls.count == 4)
    }

    @Test func aCutOffRunIsNotAccepted() async throws {
        let setup = try makeSetup(output: try fixture("claude-usage-stream", extension: "jsonl"), truncated: true)
        defer { cleanUp(setup) }
        await #expect(throws: ProviderError.failed("Unexpected Claude response")) { try await setup.provider.fetch(interactive: false) }
    }

    @Test func theStreamFixtureGivesTheReportReading() async throws {
        let setup = try makeSetup(output: try fixture("claude-usage-stream", extension: "jsonl"))
        defer { cleanUp(setup) }
        let reading = try await setup.provider.fetch(interactive: false)
        #expect(reading.windows.map(\.label) == ["Weekly limit", "Fable (up to 50% of weekly)"])
        #expect(reading.planName == "Claude Ultra")
    }

    @Test func aStreakAcrossARestartStillCounts() async throws {
        let setup = try makeSetup(output: Data("not json".utf8))
        defer { cleanUp(setup) }
        await #expect(throws: ProviderError.failed("Unexpected Claude response")) { try await setup.provider.fetch(interactive: false) }
        let restarted = ClaudeProvider(home: setup.home, timeout: 30, clock: { setup.clock.now }, defaults: setup.defaults, appVersion: "1.0.0") { _, _, _, _, _ in
            setup.recorder.record((URL(fileURLWithPath: "/"), [], [:], URL(fileURLWithPath: "/"), false, false))
            return ProcessRunner.Result(status: 1, output: Data("not json".utf8))
        }
        await #expect(throws: ProviderError.failed("Unexpected Claude response")) { try await restarted.fetch(interactive: false) }
        await #expect(throws: paused) { try await restarted.fetch(interactive: false) }
    }

    @Test func ambiguousRunsCountOverADayEvenWithGoodRunsBetween() async throws {
        let setup = try makeSetup(output: Data("not json".utf8))
        defer { cleanUp(setup) }
        for _ in 0..<2 { await #expect(throws: ProviderError.failed("Unexpected Claude response")) { try await setup.provider.fetch(interactive: false) } }
        setup.output.data = resultJSON()
        _ = try await setup.provider.fetch(interactive: false)
        setup.output.data = Data("not json".utf8)
        // A good run in between does not reset the count: the third ambiguous run in a day pauses.
        await #expect(throws: paused) { try await setup.provider.fetch(interactive: false) }
        #expect(setup.recorder.calls.count == 4)
    }

    @Test func ambiguousRunsOlderThanADayDoNotCount() async throws {
        let setup = try makeSetup(output: Data("not json".utf8))
        defer { cleanUp(setup) }
        for _ in 0..<2 { await #expect(throws: ProviderError.failed("Unexpected Claude response")) { try await setup.provider.fetch(interactive: false) } }
        setup.clock.now = setup.clock.now.addingTimeInterval(24 * 60 * 60 + 1)
        await #expect(throws: ProviderError.failed("Unexpected Claude response")) { try await setup.provider.fetch(interactive: false) }
        #expect(setup.recorder.calls.count == 3)
    }

    @Test(arguments: [
        ["num_turns"], ["total_cost_usd"], ["usage"], ["usage.input_tokens"], ["usage.output_tokens"],
        ["usage.cache_creation_input_tokens"], ["usage.cache_read_input_tokens"], ["local_command"],
    ])
    func missingCountersAreNotAccepted(missing: [String]) throws {
        let output = resultJSON(dropping: missing)
        #expect(ClaudeUsageCommand.interpret(output, complete: true) == .unreadable)
        // Nor does a missing counter count as proof of a model run.
        let spoofedBool = try JSONSerialization.data(withJSONObject: ["type": "result", "local_command": "usage", "num_turns": false,
            "total_cost_usd": 0, "usage": ["input_tokens": 0, "output_tokens": 0, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0]])
        #expect(ClaudeUsageCommand.interpret(spoofedBool, complete: true) == .unreadable)
    }

    @Test func aRunWithMissingCountersIsAmbiguousUntilItPauses() async throws {
        let setup = try makeSetup(output: resultJSON(dropping: ["usage.input_tokens"]))
        defer { cleanUp(setup) }
        for _ in 0..<2 { await #expect(throws: ProviderError.failed("Unexpected Claude response")) { try await setup.provider.fetch(interactive: false) } }
        await #expect(throws: paused) { try await setup.provider.fetch(interactive: false) }
        #expect(setup.recorder.calls.count == 3)
    }

    @Test func bundleVersionFallsBackToDev() {
        #expect(ClaudeUsageState.appVersion(bundle: Bundle(path: NSTemporaryDirectory()) ?? Bundle()) == "dev")
    }

    @Test func parseFailureStillHonoursTheRenewalWindow() async throws {
        let setup = try makeSetup(output: resultJSON(text: "Current week (all models): 27% used\nSomething new: here\n",
                                                     expires: "2026-12-06T15:05:00Z"))
        defer { cleanUp(setup) }
        await #expect(throws: ProviderError.failed("Unexpected Claude response")) { try await setup.provider.fetch(interactive: false) }
        #expect(setup.recorder.calls.count == 1)

        // 15:00 is inside the quiet window that the failed read's expiry opened.
        setup.clock.now = utc("2026-12-06T15:01:00Z")
        await #expect(throws: ProviderError.rateLimited(retryAfter: 64 * 60)) { try await setup.provider.fetch(interactive: false) }
        #expect(setup.recorder.calls.count == 1)
    }

    @Test func unparseableOutputIsAFailureWithoutLockout() async throws {
        let setup = try makeSetup(output: Data("not json".utf8))
        defer { cleanUp(setup) }
        await #expect(throws: ProviderError.failed("Unexpected Claude response")) { try await setup.provider.fetch(interactive: false) }
        setup.output.data = resultJSON(text: "Something else entirely")
        await #expect(throws: ProviderError.failed("Unexpected Claude response")) { try await setup.provider.fetch(interactive: false) }
        setup.output.data = resultJSON()
        _ = try await setup.provider.fetch(interactive: false)
        #expect(setup.recorder.calls.count == 3)
    }

    @Test func staysOutOfTheWayWhileClaudeCodeRenewsItsSignIn() async throws {
        // Sign-in expires at 2026-12-06T18:00:00Z; the quiet window is 17:50 to 19:00.
        let setup = try makeSetup(output: resultJSON(expires: "2026-12-06T18:00:00Z"))
        defer { cleanUp(setup) }
        let first = try await setup.provider.fetch(interactive: false)
        #expect(setup.recorder.calls.count == 1)

        setup.clock.now = utc("2026-12-06T17:49:59Z")
        _ = try await setup.provider.fetch(interactive: false)
        #expect(setup.recorder.calls.count == 2)

        // Only the engine retains a prior reading, so an uninstall cannot resurrect it.
        setup.clock.now = utc("2026-12-06T17:50:00Z")
        await #expect(throws: ProviderError.rateLimited(retryAfter: 70 * 60)) { try await setup.provider.fetch(interactive: false) }
        #expect(first.observedAt == utc("2026-12-06T15:00:00Z"))
        setup.clock.now = utc("2026-12-06T18:59:59Z")
        await #expect(throws: ProviderError.rateLimited(retryAfter: 1)) { try await setup.provider.fetch(interactive: false) }
        #expect(setup.recorder.calls.count == 2)

        setup.output.data = resultJSON(expires: "2026-12-20T00:00:00Z")
        setup.clock.now = utc("2026-12-06T19:00:00Z")
        let after = try await setup.provider.fetch(interactive: false)
        #expect(setup.recorder.calls.count == 3)
        #expect(after.observedAt == utc("2026-12-06T19:00:00Z"))
    }

    @Test func deferralWithoutAPreviousReadingAsksToTryLater() async throws {
        let setup = try makeSetup()
        defer { cleanUp(setup) }
        setup.defaults.set(utc("2026-12-06T15:05:00Z").timeIntervalSince1970, forKey: ClaudeUsageState.expiryKey)
        let provider = ClaudeProvider(home: setup.home, timeout: 30, clock: { setup.clock.now }, defaults: setup.defaults) { _, _, _, _, _ in
            setup.recorder.record((URL(fileURLWithPath: "/"), [], [:], URL(fileURLWithPath: "/"), false, false))
            return nil
        }
        // 15:00 is five minutes before expiry; the window ends an hour after it, at 16:05.
        await #expect(throws: ProviderError.rateLimited(retryAfter: 65 * 60)) { try await provider.fetch(interactive: false) }
        #expect(setup.recorder.calls.isEmpty)
    }
}
