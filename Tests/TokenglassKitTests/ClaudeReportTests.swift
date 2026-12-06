import Foundation
import Testing
@testable import TokenglassKit

private func utc(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

/// The stream-json fixture as editable events: system init, the assistant line with the report, the result.
private func streamEvents() throws -> [[String: Any]] {
    let data = try fixture("claude-usage-stream", extension: "jsonl")
    return try data.split(separator: UInt8(ascii: "\n")).map { try #require(try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
}

private func stream(_ events: [[String: Any]], extraLines: [String] = []) -> Data {
    let lines = events.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) } + extraLines
    return Data((lines.joined(separator: "\n") + "\n").utf8)
}

private func report(limits: Any?, extra: Any? = nil) throws -> Data {
    var rateLimits: [String: Any] = [:]
    rateLimits["limits"] = limits ?? NSNull()
    if let extra { rateLimits["extra_usage"] = extra }
    return try JSONSerialization.data(withJSONObject: ["rate_limits": rateLimits])
}

private func row(_ kind: String, _ group: String, _ percent: Any, resets: Any = "2026-12-11T17:00:00.199706+00:00",
                 scope: Any = NSNull()) -> [String: Any] {
    ["kind": kind, "group": group, "percent": percent, "resets_at": resets, "scope": scope, "severity": "normal", "is_active": true]
}

private var fable: [String: Any] { ["model": ["display_name": "Fable"], "surface": NSNull()] }

@Suite struct ClaudeStreamTests {
    @Test func fixtureIsAVerifiedLocalRunWithAReport() throws {
        let outcome = ClaudeUsageCommand.interpret(try fixture("claude-usage-stream", extension: "jsonl"), complete: true)
        guard case .usage(.present(let data), _, let expiresAt) = outcome else {
            Issue.record("expected a verified run with a report, got \(outcome)")
            return
        }
        #expect(expiresAt != nil)
        let reading = try ClaudeDecoder.observation(reportJSON: data, planName: "Claude Ultra", now: utc("2026-12-06T15:00:00Z"))
        #expect(reading.windows.map(\.label) == ["Weekly limit", "Fable"])
        #expect(reading.windows.map(\.id) == ["weekly_all", "weekly_scoped"])
        #expect(reading.windows[1].display == .bar)
        #expect(reading.windows.map(\.affectsProviderStatus) == [true, false])
        // Fable's 12% of its allowance is 6% of the week: the light start of the weekly bar.
        #expect(abs((reading.windows[0].lighterPart ?? 0) - 0.06) < 0.0001)
        #expect(abs((reading.windows[1].lighterPart ?? 0) - 0.12) < 0.0001)
        #expect(reading.windows[1].subtitle == "Up to 50% of your weekly limit")
        #expect(reading.windows[1].detail.isEmpty)
        #expect(abs((reading.windows[0].remaining ?? 0) - 0.73) < 0.0001)
        #expect(abs((reading.windows[0].resetsAt ?? .distantPast).timeIntervalSince(utc("2026-12-11T17:00:00Z")) - 0.1997) < 0.001)
        #expect(reading.notes.isEmpty)
    }

    @Test func anIncompleteRunIsNeverAccepted() throws {
        #expect(ClaudeUsageCommand.interpret(try fixture("claude-usage-stream", extension: "jsonl"), complete: false) == .unreadable)
    }

    @Test func aRealModelReplyAnywhereLocksOutEvenBesideGarbage() throws {
        var events = try streamEvents()
        var message = events[1]["message"] as! [String: Any]
        message["model"] = "claude-opus-5-5"
        events[1]["message"] = message
        #expect(ClaudeUsageCommand.interpret(stream(events), complete: true) == .modelRequest)
        #expect(ClaudeUsageCommand.interpret(stream(events, extraLines: ["{not json"]), complete: false) == .modelRequest)
    }

    @Test func timeSpentCallingTheAPIIsAModelRequest() throws {
        var events = try streamEvents()
        events[2]["duration_api_ms"] = 812
        #expect(ClaudeUsageCommand.interpret(stream(events), complete: true) == .modelRequest)
    }

    @Test func tokensOnTheReportMessageAreAModelRequest() throws {
        var events = try streamEvents()
        var message = events[1]["message"] as! [String: Any]
        var usage = message["usage"] as! [String: Any]
        usage["output_tokens"] = 12
        message["usage"] = usage
        events[1]["message"] = message
        #expect(ClaudeUsageCommand.interpret(stream(events), complete: true) == .modelRequest)
    }

    @Test func duplicatesGarbageAndUnprovenCarriersAreUnreadable() throws {
        let events = try streamEvents()
        #expect(ClaudeUsageCommand.interpret(stream(events + [events[2]]), complete: true) == .unreadable)
        #expect(ClaudeUsageCommand.interpret(stream(events + [events[1]]), complete: true) == .unreadable)
        #expect(ClaudeUsageCommand.interpret(stream(events, extraLines: ["{not json"]), complete: true) == .unreadable)
        var unnamed = events
        var message = unnamed[1]["message"] as! [String: Any]
        message["model"] = nil
        unnamed[1]["message"] = message
        #expect(ClaudeUsageCommand.interpret(stream(unnamed), complete: true) == .unreadable)
        var otherCommand = events
        otherCommand[1]["local_command_run"] = ["command": "status", "args": ""]
        #expect(ClaudeUsageCommand.interpret(stream(otherCommand), complete: true) == .unreadable)
    }

    @Test func aMissingReportFallsBackToTextAndANullOneIsMalformed() throws {
        var events = try streamEvents()
        events[1]["usage_report"] = nil
        guard case .usage(.absent, let text, _) = ClaudeUsageCommand.interpret(stream(events), complete: true) else {
            Issue.record("expected the text fallback")
            return
        }
        #expect(text.contains("Current week (all models)"))
        events[1]["usage_report"] = NSNull()
        guard case .usage(.malformed, _, _) = ClaudeUsageCommand.interpret(stream(events), complete: true) else {
            Issue.record("expected a malformed report")
            return
        }
    }
}

@Suite struct ClaudeReportDecoderTests {
    let now = utc("2026-12-06T15:00:00Z")

    func decode(_ data: Data, locale: Locale = Locale(identifier: "en_US")) throws -> UsageReading {
        try ClaudeDecoder.observation(reportJSON: data, planName: nil, now: now, locale: locale)
    }

    @Test func sessionWeeklyAndNewKindsAreBarsInServerOrder() throws {
        let reading = try decode(report(limits: [
            row("session", "session", 40.5, resets: "2026-12-06T18:00:00+00:00"),
            row("weekly_all", "weekly", 27),
            row("burst_all", "daily_burst", 5, resets: NSNull()),
        ]))
        #expect(reading.windows.map(\.label) == ["5h limit", "Weekly limit", "Daily Burst"])
        #expect(reading.windows.map(\.display) == [.companion(of: "weekly_all"), .bar, .bar])
        #expect(reading.windows.allSatisfy { $0.affectsProviderStatus })
        #expect(reading.windows[2].resetsAt == nil)
        #expect(abs((reading.windows[0].remaining ?? 0) - 0.595) < 0.0001)
    }

    @Test func aScopedRowWithoutAParentIsItsOwnBarAndRepeatedKindsGetTheirOwnIDs() throws {
        let reading = try decode(report(limits: [
            row("weekly_scoped", "weekly", 10, scope: fable),
            row("weekly_scoped", "weekly", 20, scope: ["model": ["display_name": "Sonnet"]]),
            row("weekly_scoped", "weekly", 30, scope: ["workspace": ["name": "x"]]),
        ]))
        #expect(reading.windows.map(\.id) == ["weekly_scoped", "weekly_scoped-2", "weekly_scoped-3"])
        #expect(reading.windows.map(\.label) == ["Weekly limit, Fable", "Weekly limit, Sonnet", "Weekly limit, Weekly limit (weekly scoped)"])
        #expect(reading.windows.allSatisfy { $0.display == .bar && !$0.affectsProviderStatus })
    }

    @Test func aFullModelLimitDoesNotMakeClaudeOutOrLow() throws {
        let reading = try decode(report(limits: [row("weekly_all", "weekly", 27), row("weekly_scoped", "weekly", 100, scope: fable)]))
        #expect(reading.windows[1].limitReached)
        let snapshot = ProviderSnapshot(provider: .claude, available: true, observation: reading)
        #expect(StatusEvaluator.status(of: snapshot, now: now, policy: .default) == .ok)
        let overall = OverallStatus.compute([snapshot], now: now, policy: .default)
        #expect(abs((overall.focusRemaining ?? 0) - 0.73) < 0.0001)
        #expect(reading.mostConstrained?.id == "weekly_all")
    }

    @Test(arguments: [
        #"{"kind":"weekly_all","group":"weekly","percent":true}"#,
        #"{"kind":"weekly_all","group":"weekly","percent":"27"}"#,
        #"{"kind":"weekly_all","group":"weekly","percent":-1}"#,
        #"{"kind":"","group":"weekly","percent":27}"#,
        #"{"kind":"weekly_all","group":"weekly","percent":27,"resets_at":"next Friday"}"#,
        #"{"kind":"weekly_all","group":"weekly","percent":27,"resets_at":17}"#,
        #"{"kind":"weekly_all","group":"weekly","percent":27,"scope":"Fable"}"#,
    ])
    func aMalformedRowFailsTheReading(bad: String) throws {
        let badRow = try JSONSerialization.jsonObject(with: Data(bad.utf8))
        #expect(throws: ClaudeDecoder.ParseError()) { try decode(report(limits: [row("weekly_all", "weekly", 27), badRow])) }
    }

    @Test func missingPlanUsageIsAFailureAndNoRowsIsAnEmptyReading() throws {
        let unread = ProviderError.failed(ClaudeProvider.unreadPlanMessage)
        #expect(throws: unread) { try decode(JSONSerialization.data(withJSONObject: ["rate_limits": NSNull()])) }
        #expect(throws: unread) { try decode(report(limits: nil)) }
        #expect(throws: ClaudeDecoder.ParseError()) { try decode(JSONSerialization.data(withJSONObject: ["session": [:]])) }
        #expect(try decode(report(limits: [])).windows.isEmpty)
    }

    @Test(arguments: [
        (#"{"is_enabled":true,"monthly_limit":5000,"used_credits":1240,"currency":"USD"}"#, "Usage credits: $12.40 of $50.00 used this month"),
        (#"{"is_enabled":true,"monthly_limit":null,"used_credits":1240,"currency":"USD"}"#, "Usage credits: $12.40 used this billing period"),
        (#"{"is_enabled":true,"monthly_limit":5000,"used_credits":1240,"currency":"JPY"}"#, "Usage credits: ¥1,240 of ¥5,000 used this month"),
        (#"{"is_enabled":true,"monthly_limit":50000,"used_credits":1250,"currency":"KWD"}"#, "Usage credits: KWD\u{00A0}1.250 of KWD\u{00A0}50.000 used this month"),
    ])
    func usageCreditsAreShownInTheirCurrency(extra: String, line: String) throws {
        let value = try JSONSerialization.jsonObject(with: Data(extra.utf8))
        #expect(try decode(report(limits: [row("weekly_all", "weekly", 27)], extra: value)).lines == [line])
    }

    @Test(arguments: [
        #"{"is_enabled":false,"monthly_limit":null,"used_credits":null,"currency":null}"#,
        #"{"is_enabled":true,"monthly_limit":5000,"used_credits":1240,"currency":null}"#,
        #"{"is_enabled":true,"monthly_limit":5000,"used_credits":true,"currency":"USD"}"#,
        #"{"is_enabled":true,"monthly_limit":5000,"used_credits":1240,"currency":"ZZZ"}"#,
        #"{"is_enabled":true,"monthly_limit":"lots","used_credits":1240,"currency":"USD"}"#,
        #"[1, 2]"#,
    ])
    func creditsThatAreOffOrOddAreLeftOutWithoutBreakingTheBars(extra: String) throws {
        let value = try JSONSerialization.jsonObject(with: Data(extra.utf8))
        let reading = try decode(report(limits: [row("weekly_all", "weekly", 27)], extra: value))
        #expect(reading.lines.isEmpty)
        #expect(reading.windows.count == 1)
    }
}
