import Foundation
import Testing
@testable import TokenglassKit

func fixture(_ name: String, extension ext: String = "json") throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

@Suite struct CodexDecoderTests {
    @Test func proAccountHasOnlyWeeklyWindowAndPlan() throws {
        let obs = try CodexDecoder.observation(account: fixture("codex-account"), rateLimits: fixture("codex-ratelimits-pro"), now: Date(),
                                               timeZone: TimeZone(identifier: "America/New_York")!, locale: Locale(identifier: "en_US"))
        #expect(obs.planName == "ChatGPT Pro")
        #expect(obs.windows.count == 1)
        let weekly = try #require(obs.windows.first)
        #expect(weekly.label == "Weekly limit")
        #expect(abs((weekly.remaining ?? 0) - 0.59) < 0.0001)
        #expect(weekly.resetsAt == Date(timeIntervalSince1970: 1_797_024_081))
        #expect(!obs.blocked)
        // A used reset is not offered; the available one shows when it expires.
        #expect(obs.lines == ["Full reset · expires Dec 26 at 12:57\u{202F}AM EST", "58,777 credits remaining"])
    }

    @Test func blockedPlusAccountIsOutAndClampsOverHundred() throws {
        let account = Data(#"{"account":{"type":"chatgpt","planType":"plus"}}"#.utf8)
        let now = Date(timeIntervalSince1970: 1_796_999_900)
        let obs = try CodexDecoder.observation(account: account, rateLimits: fixture("codex-ratelimits-plus-out"), now: now)
        #expect(obs.planName == "ChatGPT Plus")
        #expect(obs.blocked)
        // Weekly is the bar; the 5-hour limit is a line under it and still blocks.
        #expect(obs.windows.map(\.label) == ["Weekly limit", "5h limit"])
        #expect(obs.windows[1].display == .companion(of: obs.windows[0].id))
        #expect(obs.windows[1].remaining == 0)
        #expect(obs.windows[1].limitReached)
        #expect(!obs.windows[0].limitReached)
        let snapshot = ProviderSnapshot(provider: .codex, available: true, observation: obs)
        #expect(StatusEvaluator.status(of: snapshot, now: now, policy: .default) == .out)
    }

    @Test func namedLimitDoesNotBlockOrdinaryUsage() throws {
        let data = Data("""
        {"ordinaryUsageAllowed":true,"rateLimitsByLimitId":{
          "codex":{"primary":{"usedPercent":28}},
          "codex.models":{"rateLimitReachedType":"primary","primary":{"windowDurationMins":300,"usedPercent":100},
                          "secondary":{"windowDurationMins":10080,"usedPercent":45}},
          "codex.other":{"primary":{"windowDurationMins":300,"usedPercent":50},
                         "secondary":{"windowDurationMins":10080,"usedPercent":30}}
        }}
        """.utf8)
        let obs = try CodexDecoder.observation(account: fixture("codex-account"), rateLimits: data, now: Date())
        #expect(!obs.blocked)
        #expect(obs.mostConstrained?.id == "codex.primary")
        #expect(obs.windows.last?.display == .companion(of: "codex.other.secondary"))
    }

    @Test(arguments: [
        (#""primary":{"windowDurationMins":43200,"usedPercent":60}"#, true),
        (#""primary":{"windowDurationMins":44640,"usedPercent":60},"secondary":{"windowDurationMins":10080,"usedPercent":5}"#, false),
        (#""primary":{"usedPercent":60}"#, false),
        (#""planType":"free""#, false),
    ])
    func onlyAMonthlyLimitMakesThePlanMonthly(limits: String, monthly: Bool) throws {
        let data = Data("{\"rateLimits\":{\(limits)}}".utf8)
        let obs = try CodexDecoder.observation(account: fixture("codex-account"), rateLimits: data, now: Date())
        #expect(obs.monthlyOnly == monthly)
    }

    @Test func spendingCapSurvivesAQuotaReset() throws {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        let data = Data(#"{"rateLimits":{"spendControlReached":true,"primary":{"usedPercent":25,"resetsAt":1797000001}}}"#.utf8)
        let obs = try CodexDecoder.observation(account: fixture("codex-account"), rateLimits: data, now: now)
        let snapshot = ProviderSnapshot(provider: .codex, available: true, observation: obs)
        #expect(OverallStatus.compute([snapshot], now: now, policy: .default).resetsAt == nil)
        #expect(StatusEvaluator.status(of: snapshot, now: now.addingTimeInterval(2), policy: .default) == .out)
    }

    /// Codex 0.179.0's own messages.
    @Test(arguments: [
        "codex account authentication required to read rate limits",
        "chatgpt authentication required to read rate limits",
        "failed to fetch codex rate limits: GET https://chatgpt.com/backend-api/wham/usage failed: 401 Unauthorized; content-type=application/json; body={}",
        "Your access token could not be refreshed because your refresh token was revoked. Please log out and sign in again.",
    ])
    func aMissingSignInIsSignedOut(message: String) {
        #expect(CodexProvider.error(for: message) == .signedOut(for: .codex))
    }

    @Test(arguments: [
        "failed to fetch codex rate limits: GET https://chatgpt.com/backend-api/wham/usage failed: 503 Service Unavailable; content-type=text/html; body=<a href=/login>Sign in again</a> author",
        "failed to fetch codex rate limits: GET https://chatgpt.com/backend-api/wham/usage failed: 407 Proxy Authentication Required; content-type=text/html; body=",
        "failed to fetch codex rate limits: error sending request for url (https://chatgpt.com/backend-api/wham/usage)",
        "failed to fetch codex rate limits: no snapshots returned",
        "Request failed",
    ])
    func anOutageIsNotASignOut(message: String) {
        #expect(CodexProvider.error(for: message) == .failed("Could not read Codex usage"))
    }

    @Test func unknownPlanTypeIsCapitalized() {
        #expect(CodexDecoder.planName(planType: "team") == "ChatGPT Business")
        #expect(CodexDecoder.planName(planType: "prolite") == "ChatGPT Prolite")
        #expect(CodexDecoder.planName(planType: nil) == nil)
    }
}

@Suite struct ClaudeDecoderTests {
    @Test func planFromProfile() throws {
        #expect(ClaudeDecoder.planName(profileJSON: try fixture("claude-profile")) == "Claude Ultra")
        let fallback = Data(#"{"oauthAccount":{"organizationType":"claude_max"}}"#.utf8)
        #expect(ClaudeDecoder.planName(profileJSON: fallback) == "Claude Max")
        #expect(ClaudeDecoder.planName(profileJSON: Data("{}".utf8)) == nil)
    }
}

@Suite struct CursorDecoderTests {
    @Test func autoAndApiWindowsResetAtCycleEnd() throws {
        let obs = try CursorDecoder.observation(usageJSON: fixture("cursor-usage"),
                                                planName: CursorDecoder.planName(planJSON: fixture("cursor-plan")), now: Date())
        #expect(obs.planName == "Cursor Pro")
        #expect(obs.windows.map(\.label) == ["Cursor Models", "Other Models"])
        #expect(abs((obs.windows[1].remaining ?? 0) - 0.8122) < 0.001)
        #expect(obs.windows[0].resetsAt == Date(timeIntervalSince1970: 1_797_060_277))
        #expect(obs.notes == ["This cycle: $68.34 used, $48.34 of it bonus usage"])
    }

    @Test func modelBreakdownSplitsCursorModelsFromOthers() throws {
        let obs = try CursorDecoder.observation(usageJSON: fixture("cursor-usage"), planName: nil,
                                                modelsJSON: fixture("cursor-models"), now: Date())
        #expect(obs.windows.flatMap(\.detail).isEmpty)
        let own = try #require(obs.notes.firstIndex(of: "Cursor models:"))
        let other = try #require(obs.notes.firstIndex(of: "Other models:"))
        #expect(own < other)
        #expect(obs.notes[own + 1].hasPrefix("  Composer 2.5"))
        // Tokens and each model's share of its group, no dollars.
        let rows = obs.notes.filter { $0.hasPrefix("  ") }
        #expect(rows.allSatisfy { $0.contains(" tokens · ") && $0.hasSuffix("%") && !$0.contains("$") })
    }

    private func usage(pools: String = #""autoPercentUsed":100,"apiPercentUsed":42.5"#, spend: String? = nil) -> Data {
        let limit = spend.map { #","spendLimitUsage":\#($0)"# } ?? ""
        return Data(#"{"billingCycleEnd":"1797060277000","planUsage":{\#(pools)}\#(limit)}"#.utf8)
    }

    @Test func fullPoolShowsZeroLeftWithoutBlocking() throws {
        let obs = try CursorDecoder.observation(usageJSON: usage(), planName: nil, now: Date(timeIntervalSince1970: 1_790_000_000))
        #expect(obs.windows.map(\.limitReached) == [false, false])
        #expect(obs.windows[0].remaining == 0)
        #expect(obs.windows[0].includedUsageExhausted)
        #expect(!obs.windows[1].includedUsageExhausted)
        #expect(obs.windows[0].detail == ["Included usage used up"])
        #expect(obs.windows[1].detail.isEmpty)
        let snapshot = ProviderSnapshot(provider: .cursor, available: true, observation: obs)
        let status = StatusEvaluator.status(of: snapshot, now: obs.observedAt, policy: .default)
        #expect(status == .critical)
    }

    @Test func fullMonthlyFallbackPoolIsNotBlocking() throws {
        let obs = try CursorDecoder.observation(usageJSON: usage(pools: #""totalPercentUsed":130"#), planName: nil, now: Date())
        #expect(obs.windows.map(\.label) == ["Monthly"])
        #expect(!obs.windows[0].limitReached)
        #expect(obs.windows[0].detail == ["Included usage used up"])
    }

    @Test(arguments: [
        (#"{"limitType":"user","individualLimit":5000,"individualUsed":964,"individualRemaining":4036}"#, "On-demand: $9.64 of $50.00 used"),
        (#"{"limitType":"user","individualLimit":"5000","individualRemaining":"4036"}"#, "On-demand: $9.64 of $50.00 used"),
        (#"{"limitType":"user","individualLimit":"5e3","individualRemaining":"4036"}"#, "On-demand: $9.64 of $50.00 used"),
        (#"{"limitType":"team","pooledLimit":"100000","pooledRemaining":25000}"#, "On-demand: $750.00 of $1000.00 used"),
        // Nothing left, and nothing used: Cursor leaves the zero out.
        (#"{"limitType":"user","individualLimit":5000,"individualUsed":5000}"#, "On-demand: $50.00 of $50.00 used"),
        (#"{"limitType":"user","individualLimit":5000,"individualRemaining":5000}"#, "On-demand: $0.00 of $50.00 used"),
        (#"{"limitType":"team","pooledLimit":100000,"pooledUsed":75000}"#, "On-demand: $750.00 of $1000.00 used"),
    ])
    func onDemandLineFromSpendLimit(spend: String, line: String) throws {
        let obs = try CursorDecoder.observation(usageJSON: usage(spend: spend), planName: nil, now: Date())
        #expect(obs.lines == [line])
    }

    @Test(arguments: [
        #"{"limitType":"user"}"#,
        #"{"limitType":"user","individualLimit":5000}"#,
        #"{"limitType":"user","individualLimit":0,"individualUsed":0,"individualRemaining":0}"#,
        #"{"limitType":"team","individualLimit":5000,"individualRemaining":4000}"#,
        #"{"limitType":"user","individualLimit":"lots","individualRemaining":"4036"}"#,
        #"{"limitType":"user","individualLimit":"NaN","individualRemaining":"4036"}"#,
        #"{"limitType":"user","individualLimit":true,"individualRemaining":4036}"#,
        #"[]"#,
    ])
    func noOnDemandLineWithoutALimitAndAnAmount(spend: String) throws {
        let obs = try CursorDecoder.observation(usageJSON: usage(spend: spend), planName: nil, now: Date())
        #expect(!obs.windows.flatMap(\.detail).contains { $0.hasPrefix("On-demand") })
        #expect(obs.lines.isEmpty)
    }

    @Test func jwtExpiryReadsExpClaim() {
        let payload = Data(#"{"exp":1797060277}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        #expect(CursorDecoder.jwtExpiry("h.\(payload).s") == Date(timeIntervalSince1970: 1_797_060_277))
    }
}

@Suite struct AntigravityDecoderTests {
    @Test func groupsBecomeLabelledWindows() throws {
        let obs = try AntigravityDecoder.observation(usageJSON: fixture("agy-usage"), planName: "Google AI Pro", now: Date())
        // Each group's weekly limit is its bar; the 5-hour limit is a line under it.
        #expect(obs.windows.map(\.label) == ["Gemini Models", "5h limit", "Claude and GPT models"])
        #expect(obs.windows[0].id == "gemini-weekly")
        #expect(obs.windows[1].display == .companion(of: "gemini-weekly"))
        // Gemini's empty 5-hour limit still blocks.
        #expect(obs.windows[1].limitReached)
        // The epoch is no reset time.
        #expect(obs.windows[2].resetsAt == nil)
        #expect(obs.windows[2].remaining == 1)
    }

    @Test func onlyAnUnusedFiveHourLimitHasNoCountdown() throws {
        func windows(_ fraction: String) throws -> [UsageWindow] {
            let data = Data("""
            {"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
              {"id":"w","window":"weekly","remaining_fraction":\(fraction),"reset_time":"2026-12-18T14:40:00Z"},
              {"id":"s","window":"5h","remaining_fraction":\(fraction),"reset_time":"2026-12-11T19:40:00Z"}
            ]}]}}}
            """.utf8)
            return try AntigravityDecoder.observation(usageJSON: data, planName: nil, now: Date(timeIntervalSince1970: 1_797_000_000)).windows
        }
        let unused = try windows("1")
        #expect(unused.map(\.remaining) == [1, 1])
        #expect(unused[0].resetsAt != nil, "a weekly limit keeps its reset time")
        #expect(unused[1].resetsAt == nil)
        // Used, though it still rounds to 0%.
        #expect(try windows("0.9991").allSatisfy { $0.resetsAt != nil })
    }

    @Test func fractionalResetKeepsItsDeadline() throws {
        let data = Data("""
        {"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[
          {"window":"5h","remaining_fraction":0,"reset_time":"2026-12-11T14:40:00.500Z"}
        ]}]}}}
        """.utf8)
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        let obs = try AntigravityDecoder.observation(usageJSON: data, planName: nil, now: now)
        #expect(obs.windows.first?.resetsAt == now.addingTimeInterval(0.5))
    }

    @Test(arguments: [
        #"{"status":"SUCCESS"}"#,
        #"{"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly"}]}]}}}"#,
    ])
    func anAnswerWithoutLimitsIsNotASignOut(answer: String) {
        #expect(throws: ProviderError.failed("Unexpected agy response")) {
            try AntigravityDecoder.observation(usageJSON: Data(answer.utf8), planName: nil, now: Date())
        }
    }

    @Test func weeklyIsTheBarWhicheverHasLessLeft() {
        let weekly = UsageWindow(id: "w", label: "Weekly limit", remaining: 0.96, resetsAt: Date())
        let session = UsageWindow(id: "s", label: "5h limit", remaining: 0.87, resetsAt: Date())
        let arranged = AntigravityDecoder.arrange([session, weekly], group: "Gemini Models")
        #expect(arranged.map(\.id) == ["w", "s"])
        #expect(arranged.map(\.label) == ["Gemini Models", "5h limit"])
        #expect(arranged[1].display == .companion(of: "w"))
        #expect(arranged.allSatisfy { $0.affectsProviderStatus })
    }

    @Test func planNameFromCachedUserStatus() {
        func field(_ number: Int, _ bytes: [UInt8]) -> [UInt8] {
            var length = bytes.count, varint: [UInt8] = []
            repeat { varint.append(UInt8(length & 0x7F) | (length > 0x7F ? 0x80 : 0)); length >>= 7 } while length > 0
            var key = number << 3 | 2, keyBytes: [UInt8] = []
            repeat { keyBytes.append(UInt8(key & 0x7F) | (key > 0x7F ? 0x80 : 0)); key >>= 7 } while key > 0
            return keyBytes + varint + bytes
        }
        let tier = field(36, field(1, Array("g1-pro-tier".utf8)) + field(2, Array("Google AI Pro".utf8)))
        let status = [0x10, 0x01] + tier
        let inner = Array(Data(status).base64EncodedString().utf8)
        let outer = field(1, field(1, Array("userStatusSentinelKey".utf8)) + field(2, field(1, inner)))
        #expect(AntigravityPlan.planName(stateValue: Data(outer).base64EncodedString()) == "Google AI Pro")
    }
}

@Suite struct RobustnessTests {
    @Test func aCorruptLengthIsSkippedNotTrapped() {
        // Field 1, length-delimited, with a length near UInt64.max.
        let bytes: [UInt8] = [0x0A] + Array(repeating: 0xFF, count: 9) + [0x01]
        #expect(Protobuf.firstBytes(Data(bytes), field: 1) == nil)
    }

    @Test func cursorPlanKeyFollowsTheCycleAndAllowance() {
        func key(_ end: String, _ allowance: Int, spent: Int = 0) -> String? {
            CursorDecoder.planKey(usageJSON: Data(#"{"billingCycleEnd":"\#(end)","planUsage":{"includedSpend":\#(spent),"limit":\#(allowance)}}"#.utf8))
        }
        #expect(key("1", 2000) == key("1", 2000, spent: 500), "spending does not")
        #expect(key("1", 2000) != key("2", 2000), "a new cycle reads the plan again")
        #expect(key("1", 2000) != key("1", 7000), "an upgrade reads the plan again")
        #expect(CursorDecoder.planKey(usageJSON: Data("{}".utf8)) == nil)
    }
}
