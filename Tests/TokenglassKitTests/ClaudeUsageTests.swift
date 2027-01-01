import Foundation
import Testing
@testable import TokenglassKit

private func utc(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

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
    static func report(percent: Any = 27) -> [String: Any] {
        ["rate_limits": ["limits": [["kind": "weekly_all", "group": "weekly", "percent": percent, "resets_at": "2026-12-11T17:00:00+00:00"]]]]
    }

    /// The result event, after the message that carries the report when the run is a local `/usage`.
    func resultJSON(text: String = "You are currently using your subscription to power your Claude Code usage",
                    report: [String: Any]? = Self.report(), localCommand: String? = "usage", turns: Int = 0, cost: Double = 0,
                    inputTokens: Int = 0, expires: String? = "2026-12-16T09:43:40.989Z", dropping: [String] = []) -> Data {
        var object: [String: Any] = [
            "type": "result", "subtype": "success", "is_error": false, "num_turns": turns, "total_cost_usd": cost,
            "usage": ["input_tokens": inputTokens, "output_tokens": 0, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0],
            "session_id": "00000000-0000-0000-0000-000000000000", "result": text,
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
        var events = [object]
        if localCommand == "usage", let report {
            let zeros = ["input_tokens": 0, "output_tokens": 0, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0]
            events.insert(["type": "assistant", "local_command_run": ["command": "usage"], "usage_report": report,
                           "message": ["model": "<synthetic>", "usage": zeros]], at: 0)
        }
        return Data(events.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").utf8)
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

        // A path keeps the settings file in the folder that cleanUp removes, not in ~/Library/Preferences.
        let suite = home.appendingPathComponent("defaults").path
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
        setup.defaults.removePersistentDomain(forName: setup.suite)
        try? FileManager.default.removeItem(at: setup.home)
    }

    @Test func readsUsageWithTheLocalCommandInAnEmptyTemporaryDirectory() async throws {
        let setup = try makeSetup()
        defer { cleanUp(setup) }
        let reading = try await setup.provider.fetch(interactive: false)
        #expect(reading.windows.map(\.label) == ["Weekly limit"])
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
        // A local answer without a report is checked for a missing sign-in first.
        setup.output.data = resultJSON(text: "You are currently using your API key to power your Claude Code usage", report: nil)
        await #expect(throws: ProviderError.signedOut(for: .claude)) { try await setup.provider.fetch(interactive: false) }
        setup.output.data = resultJSON()
        _ = try await setup.provider.fetch(interactive: false)
        #expect(setup.recorder.calls.count == 3)
    }

    @Test(arguments: [
        ("Not logged in · Please run /login", true),
        ("You are currently using your API key to power your Claude Code usage\n\n/usage is only available for subscription plans", true),
        ("You are currently using your Console account", true),
        ("You are currently using your subscription to power your Claude Code usage", false),
        ("Usage is unavailable right now", false),
    ])
    func signedOutWording(text: String, signedOut: Bool) {
        #expect(ClaudeDecoder.signedOutText(text) == signedOut)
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
        let setup = try makeSetup(output: resultJSON(report: Self.report(percent: "27"), expires: "2026-12-06T15:05:00Z"))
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
        setup.output.data = resultJSON(report: nil)
        await #expect(throws: ProviderError.failed(ClaudeProvider.noReportMessage)) { try await setup.provider.fetch(interactive: false) }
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
