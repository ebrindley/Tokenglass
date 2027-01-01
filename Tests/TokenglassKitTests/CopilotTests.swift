import Foundation
import Testing
@testable import TokenglassKit

@Suite struct CopilotTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func reading(_ quotas: String) throws -> UsageReading {
        let data = Data(#"{"quotaSnapshots":{\#(quotas)}}"#.utf8)
        return try JSONDecoder().decode(CopilotQuota.self, from: data).reading(now: now)
    }

    @Test func monthlyAllowancesAndUnlimitedFeatures() throws {
        let result = try reading(#"""
            "completions":{"isUnlimitedEntitlement":true},
            "chat":{"entitlementRequests":50,"remainingPercentage":80},
            "premium_interactions":{"entitlementRequests":300,"usedRequests":40,"remainingPercentage":65.5,"resetDate":"2027-02-01T00:00:00.000Z"}
            """#)
        #expect(result.windows.map(\.label) == ["Premium interactions", "Chat"])
        #expect(result.windows[0].remaining == 0.655)
        #expect(result.windows[0].resetsAt == ISO8601DateFormatter().date(from: "2027-02-01T00:00:00Z"))
        #expect(result.windows[1].resetsAt == nil)
        #expect(result.lines == ["Completions: unlimited"])
    }

    @Test func noFalsePercentageForAnUnlimitedAccount() throws {
        let reading = try reading(#""premium_interactions":{"entitlementRequests":-1,"remainingPercentage":0}"#)
        let unlimited = ProviderSnapshot(provider: .copilot, available: true, observation: reading)
        let overall = OverallStatus.compute([unlimited], now: now, policy: .default)
        #expect(overall.focusRemaining == nil)
        let unused = UsageWindow(id: "week", label: "Weekly", remaining: 1, resetsAt: nil)
        let metered = ProviderSnapshot(provider: .codex, available: true, observation:
            UsageReading(provider: .codex, planName: nil, observedAt: now, windows: [unused]))
        #expect(OverallStatus.compute([unlimited, metered], now: now, policy: .default).focus == .codex)
    }

    @Test func exhaustionRequiresConfirmationAcrossFeatures() throws {
        let exhausted = #""chat":{"entitlementRequests":50,"remainingPercentage":0,"usageAllowedWithExhaustedQuota":false,"overageAllowedWithExhaustedQuota":false}"#
        let incomplete = try reading(exhausted)
        #expect(incomplete.windows.first?.limitReached == false)
        let snapshot = ProviderSnapshot(provider: .copilot, available: true, observation: incomplete)
        #expect(UsageAlerts().due(snapshot, now: now, policy: .default)?.playsSound == false)
        let blocked = try reading(exhausted + #","completions":{"entitlementRequests":0},"premium_interactions":{"entitlementRequests":0}"#)
        #expect(blocked.windows.first?.limitReached == true)
        let partial = try reading(exhausted + #","completions":{"entitlementRequests":2000,"remainingPercentage":46}"#)
        #expect(partial.windows.allSatisfy { !$0.limitReached })
        let included = try reading(#""premium_interactions":{"remainingPercentage":0,"overageAllowedWithExhaustedQuota":true}"#)
        #expect(included.windows.first?.includedUsageExhausted == true)
        #expect(included.windows.first?.limitReached == false)
    }

    @Test(arguments: [
        "", #""other":{"remainingPercentage":100}"#, #""chat":{"entitlementRequests":0,"remainingPercentage":0}"#,
        #""chat":{"remainingPercentage":101}"#, #""chat":{"remainingPercentage":50,"resetDate":"invalid"}"#
    ])
    func unusableReportsFail(_ quotas: String) {
        #expect(throws: ProviderError.self) { try reading(quotas) }
    }

    // Read exactly one framed request at a time. Sending a prompt or opening a session fails the exchange.
    let server = #"""
        test "$*" = "--headless --stdio --no-auto-update --log-level none --no-custom-instructions --disable-builtin-mcps --disable-client-telemetry"
        test "$PWD" = /
        test -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${COPILOT_GITHUB_TOKEN:-}"
        read_request() {
            IFS= read -r header
            IFS= read -r blank
            count=${header#Content-Length: }
            body=$(/bin/dd bs=1 count="${count%?}" 2>/dev/null)
            test "$body" = "{\"jsonrpc\":\"2.0\",\"id\":$1,\"method\":\"$2\",\"params\":{}}"
        }
        reply() {
            printf 'Content-Length: %s\r\nContent-Type: application/json\r\n\r\n%s' "${#1}" "$1"
        }
        read_request 1 connect
        reply '{"jsonrpc":"2.0","method":"status.changed","params":{}}'
        reply '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":4}}'
        read_request 2 auth.getStatus

        """#

    @Test func usesOnlyAccountRPCs() async throws {
        let home = try usageToolHome("copilot", script: server + #"""
            reply '{"jsonrpc":"2.0","id":2,"result":{"isAuthenticated":true}}'
            read_request 3 account.getQuota
            reply '{"jsonrpc":"2.0","id":3,"result":{"quotaSnapshots":{"chat":{"remainingPercentage":75}}}}'
            """#)
        defer { try? FileManager.default.removeItem(at: home) }
        let provider = CopilotProvider(home: home)
        #expect(provider.isAvailable())
        let report = try await provider.fetch(interactive: false)
        #expect(report.provider == .copilot)
        #expect(report.windows.first?.remaining == 0.75)
    }

    @Test func signedOutNeedsTheCLIOnly() async throws {
        let home = try usageToolHome("copilot", script: server + #"""
            reply '{"jsonrpc":"2.0","id":2,"result":{"isAuthenticated":false}}'
            """#)
        defer { try? FileManager.default.removeItem(at: home) }
        let provider = CopilotProvider(home: home)
        await #expect(throws: ProviderError.signedOut(command: "copilot login", expired: false)) {
            try await provider.fetch(interactive: false)
        }
    }

    /// A home with npm's layout: the launcher links to a script, with the native package at `folder` if given.
    func npmHome(nativeIn folder: String?) throws -> (home: URL, launcher: URL, native: URL?) {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("tg-copilot-\(UUID().uuidString)").resolvingSymlinksInPath()
        let scope = home.appendingPathComponent(".npm-global/lib/node_modules/@github")
        func install(_ path: String) throws -> URL {
            let url = scope.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        let script = try install("copilot/npm-loader.js")
        let launcher = home.appendingPathComponent(".npm-global/bin/copilot")
        try fm.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: launcher, withDestinationURL: script)
        #if arch(arm64)
        let package = "copilot-darwin-arm64"
        #else
        let package = "copilot-darwin-x64"
        #endif
        return (home, launcher, try folder.map { try install("\($0)\(package)/copilot") })
    }

    @Test(arguments: ["copilot/node_modules/@github/", ""])
    func npmInstallRunsTheNativeBinary(folder: String) throws {
        let (home, _, native) = try npmHome(nativeIn: folder)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(CopilotProvider(home: home).executable()?.path == native?.path)
    }

    @Test func npmInstallWithoutANativeBinaryRunsTheLauncher() throws {
        let (home, launcher, _) = try npmHome(nativeIn: nil)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(CopilotProvider(home: home).executable()?.path == launcher.path)
    }

    @Test func inheritedPipeDoesNotBypassTheDeadline() async throws {
        let home = try usageToolHome("copilot", script: "sleep 4 & exit 0")
        defer { try? FileManager.default.removeItem(at: home) }
        let start = ContinuousClock.now
        let provider = CopilotProvider(home: home, timeout: .milliseconds(200))
        await #expect(throws: ProviderError.failed("Copilot CLI did not answer")) { try await provider.fetch(interactive: false) }
        #expect(start.duration(to: .now) < .seconds(2))
    }

    @Test func rejectsOversizedFrames() async throws {
        let home = try usageToolHome("copilot", script: server + #"printf 'Content-Length: 999999999\r\n\r\n'"#)
        defer { try? FileManager.default.removeItem(at: home) }
        let provider = CopilotProvider(home: home)
        await #expect(throws: ProviderError.failed("Invalid Copilot response")) { try await provider.fetch(interactive: false) }
    }
}
