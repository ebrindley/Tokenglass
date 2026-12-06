import Foundation
import Testing
@testable import TokenglassKit

func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

@Suite struct CodexDecoderTests {
    @Test func proAccountHasOnlyWeeklyWindowAndPlan() throws {
        let obs = try CodexDecoder.observation(account: fixture("codex-account"), rateLimits: fixture("codex-ratelimits-pro"), now: Date())
        #expect(obs.planName == "ChatGPT Pro")
        #expect(obs.windows.count == 1)
        let weekly = try #require(obs.windows.first)
        #expect(weekly.label == "Weekly")
        #expect(abs((weekly.remaining ?? 0) - 0.59) < 0.0001)
        #expect(weekly.resetsAt == Date(timeIntervalSince1970: 1_797_024_081))
        #expect(!obs.blocked)
        #expect(obs.notes == ["Credits: 58777"])
    }

    @Test func blockedPlusAccountIsOutAndClampsOverHundred() throws {
        let account = Data(#"{"account":{"type":"chatgpt","planType":"plus"}}"#.utf8)
        let obs = try CodexDecoder.observation(account: account, rateLimits: fixture("codex-ratelimits-plus-out"), now: Date())
        #expect(obs.planName == "ChatGPT Plus")
        #expect(obs.blocked)
        #expect(obs.windows.map(\.label) == ["5-hour", "Weekly"])
        #expect(obs.windows[0].remaining == 0)
        #expect(obs.windows[0].limitReached)
        #expect(!obs.windows[1].limitReached)
    }

    @Test func unknownPlanTypeIsCapitalized() {
        #expect(CodexDecoder.planName(planType: "team") == "ChatGPT Business")
        #expect(CodexDecoder.planName(planType: "prolite") == "ChatGPT Prolite")
        #expect(CodexDecoder.planName(planType: nil) == nil)
    }
}

@Suite struct ClaudeDecoderTests {
    @Test func usageWindowsInOrderWithMicrosecondDates() throws {
        let obs = try ClaudeDecoder.observation(usageJSON: fixture("claude-usage"), planName: "Claude Ultra", now: Date())
        #expect(obs.windows.map(\.label) == ["5-hour", "Weekly", "Weekly Sonnet"])
        #expect(obs.windows[0].remaining == 0.88)
        #expect(obs.windows[0].resetsAt == ISO8601DateFormatter().date(from: "2026-12-05T23:00:00Z"))
        #expect(obs.mostConstrained?.id == "seven_day")
    }

    @Test func fullWindowIsLimitReached() throws {
        let json = Data(#"{"five_hour":{"utilization":100.0,"resets_at":"2026-12-05T23:00:00+00:00"}}"#.utf8)
        let obs = try ClaudeDecoder.observation(usageJSON: json, planName: nil, now: Date())
        #expect(obs.windows.first?.limitReached == true)
    }

    @Test func planFromProfile() throws {
        #expect(ClaudeDecoder.planName(profileJSON: try fixture("claude-profile")) == "Claude Ultra")
        let fallback = Data(#"{"oauthAccount":{"organizationType":"claude_max"}}"#.utf8)
        #expect(ClaudeDecoder.planName(profileJSON: fallback) == "Claude Max")
        #expect(ClaudeDecoder.planName(profileJSON: Data("{}".utf8)) == nil)
    }
}

@Suite struct ClaudeLimitsTests {
    @Test func limitsListGivesOverallAndFableBars() throws {
        let obs = try ClaudeDecoder.observation(usageJSON: fixture("claude-limits"), planName: nil, now: Date())
        #expect(obs.windows.map(\.label) == ["Weekly, all models", "Weekly, Fable"])
        #expect(abs((obs.windows[1].remaining ?? 0) - 0.933) < 0.001)
        #expect(obs.notes == ["This week: Claude Code 17% · Chats 0%",
                              "Fable can use up to 50% of the weekly limit (4% used so far)",
                              "Extra usage: off"])
    }
}

@Suite struct CursorDecoderTests {
    @Test func autoAndApiWindowsResetAtCycleEnd() throws {
        let obs = try CursorDecoder.observation(usageJSON: fixture("cursor-usage"), planJSON: fixture("cursor-plan"), now: Date())
        #expect(obs.planName == "Cursor Pro")
        #expect(obs.windows.map(\.label) == ["Cursor models", "Other models"])
        #expect(abs((obs.windows[1].remaining ?? 0) - 0.8122) < 0.001)
        #expect(obs.windows[0].resetsAt == Date(timeIntervalSince1970: 1_797_060_277))
    }

    @Test func modelBreakdownSplitsCursorModelsFromOthers() throws {
        let obs = try CursorDecoder.observation(usageJSON: fixture("cursor-usage"), planJSON: nil,
                                                modelsJSON: fixture("cursor-models"), now: Date())
        #expect(obs.windows.flatMap(\.detail).isEmpty)
        let own = try #require(obs.notes.firstIndex(of: "Cursor models:"))
        let other = try #require(obs.notes.firstIndex(of: "Other models:"))
        #expect(own < other)
        #expect(obs.notes[own + 1].hasPrefix("  Composer 2.5"))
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
        // Gemini's empty 5-hour limit blocks first, so it gets the bar and weekly goes under More.
        #expect(obs.windows.map(\.label) == ["Gemini, 5-hour", "Gemini, weekly", "Claude & GPT"])
        #expect(obs.windows[0].limitReached)
        #expect(obs.windows[1].display == .more)
        // An unused group reports the epoch; that is no reset time.
        #expect(obs.windows[2].resetsAt == nil)
        #expect(obs.windows[2].note == "not used yet")
    }

    @Test func emptyWeeklyLimitWinsOverFiveHour() {
        let weekly = UsageWindow(id: "w", label: "Weekly", remaining: 0, resetsAt: Date(), limitReached: true)
        let session = UsageWindow(id: "s", label: "5-hour", remaining: 0, resetsAt: Date(), limitReached: true)
        let arranged = AntigravityDecoder.arrange([session, weekly], group: "Gemini")
        #expect(arranged[0].id == "w")
        #expect(arranged[0].label == "Gemini, weekly")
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
