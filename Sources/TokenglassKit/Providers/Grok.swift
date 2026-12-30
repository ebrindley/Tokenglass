import Foundation

public struct GrokProvider: UsageProvider {
    static let descriptor = ProviderDescriptor(
        id: .grok, displayName: "Grok Build", aliases: ["grok-build", "grokbuild"],
        signInCommand: "grok login", desktopBundleIDs: [],
        downloadURL: URL(string: "https://docs.grok.com/build/overview")!,
        commandLineSetupURL: URL(string: "https://docs.grok.com/build/whats-new")!,
        downloadLinkTitle: "Get Grok Build CLI",
        homePageURL: URL(string: "https://grok.com/dashboard/billing")!, headerTooltip: "Open Grok billing",
        logoName: "logo-grok", colorLogoName: nil, tint: nil,
        primaryBar: .init(0x363A40, dark: 0xECEDEF, contrastLight: 0x15181B, contrastDark: 0xFFFFFF),
        secondaryBar: nil,
        makeProvider: { GrokProvider() }
    )

    public var id: ProviderID { Self.descriptor.id }
    let home: URL
    let timeout: TimeInterval

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, timeout: TimeInterval = 15) {
        self.home = home
        self.timeout = timeout
    }

    // The legacy agent and cursor-agent commands belong to the Cursor integration.
    public func isAvailable() -> Bool { CommandLineTool.find("grok", home: home) != nil }

    public func fetch(interactive: Bool) async throws(ProviderError) -> UsageReading {
        guard let cli = CommandLineTool.find("grok", home: home) else { throw .notInstalled }
        let environment = CommandLineTool.loginEnvironment(home: home)
        let root = URL(fileURLWithPath: "/")
        guard let version = await ProcessRunner.runAsync(executable: cli, arguments: ["--version"],
            environment: environment, currentDirectory: root, timeout: min(5, timeout)),
              version.status == 0, !version.timedOut, !version.truncated else {
            throw .failed("Could not check Grok Build CLI version")
        }
        let text = String(decoding: version.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // Older agents can prune idle sessions during initialization. The 1.0.45 handler no longer does.
        guard let version = text.wholeMatch(of: #/(?i)(?:grok(?:[ -]build)?(?:[ -]cli)?[: ]+)?v?([12]\.\d+\.\d+)(?:[-+ ].*)?/#),
              String(version.1).compare("1.0.45", options: .numeric) != .orderedAscending else {
            throw .unsupported("Use Grok Build CLI 1.x (1.0.45 or later) or 2.x to show plan usage")
        }
        if version.1.hasPrefix("1.") {
            return try await legacyUsage(cli, environment: environment)
        }
        guard let result = await ProcessRunner.runAsync(executable: cli, arguments: ["usage", "--json"],
            environment: environment, currentDirectory: root, timeout: timeout), !result.timedOut, !result.truncated else {
            throw .failed("Grok Build did not return complete usage")
        }
        return try GrokDecoder.observation(result.output, succeeded: result.status == 0, now: Date())
    }

    // Legacy Grok's shell command can only direct users to /usage. Its ACP billing request
    // works without starting a chat. Keep the process out of the user's project and its settings.
    private func legacyUsage(_ cli: URL, environment: [String: String]) async throws(ProviderError) -> UsageReading {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenglass-grok-\(UUID().uuidString)", isDirectory: true)
        var environment = environment
        environment["GROK_DISABLE_AUTOUPDATER"] = "1"
        environment["GROK_WORKTREE_AUTO_GC"] = "0"
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            // Grok stops waiting for sign-in renewal after five seconds. Give a pending
            // exchange time to save its replacement token before closing the process.
            return try await JSONLineRPC.withProcess(
                executable: cli, arguments: ["agent", "--no-leader", "stdio"], environment: environment,
                currentDirectory: directory, timeout: .seconds(timeout), shutdownGrace: (.seconds(5), 20)
            ) { input, reader, deadline in
                let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false}}}"#
                let hello = try await JSONLineRPC.readLines(input: input, reader: reader, deadline: deadline,
                                                            requests: [initialize], awaiting: [1])
                _ = try GrokDecoder.legacyResult(hello[1])
                let billing = #"{"jsonrpc":"2.0","id":2,"method":"_x.ai/billing","params":{}}"#
                let reply = try await JSONLineRPC.readLines(input: input, reader: reader, deadline: deadline,
                                                            requests: [billing], awaiting: [2])
                return try GrokDecoder.legacyObservation(reply[2], now: Date())
            }
        } catch let error as ProviderError {
            throw error
        } catch {
            throw .failed("Grok Build did not answer. Check /usage in Grok")
        }
    }
}

enum GrokDecoder {
    static func legacyResult(_ data: Data?) throws(ProviderError) -> [String: Any] {
        guard let data, let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw .failed("Grok Build did not return complete usage")
        }
        if let error = response["error"] as? [String: Any] {
            switch error["code"] as? Int {
            case -32000: throw .signedOut(for: .grok)
            case -32601: throw .unsupported("Check /usage in Grok or update to the unified Grok Build CLI")
            default: throw .failed("Grok Build could not read plan usage")
            }
        }
        guard let result = response["result"] as? [String: Any] else {
            throw .failed("Grok Build did not return complete usage")
        }
        return result
    }

    static func legacyObservation(_ data: Data?, now: Date) throws(ProviderError) -> UsageReading {
        let billing = try legacyResult(data)
        guard let config = billing["config"] as? [String: Any] else {
            throw .unsupported("Grok Build has no plan usage to report. Check /usage in Grok")
        }
        let period = config["currentPeriod"] as? [String: Any]
        let raw = config["creditUsagePercent"]
        let percent = raw == nil || raw is NSNull ? nil : try percentage(raw)
        let start = try emptyPeriodStart(config, period: period)
        return try reading(plan: billing["subscription_tier"] as? String, period: period?["type"] as? String,
                           percent: percent, reset: period?["end"] ?? config["billingPeriodEnd"], now: now,
                           emptySince: start)
    }

    // Legacy Grok can omit zero-valued fields. Mirror its zero only for the current
    // credits format, without legacy amounts or evidence of paid use.
    private static func emptyPeriodStart(_ config: [String: Any], period: [String: Any]?) throws(ProviderError) -> Date? {
        guard config["creditUsagePercent"] == nil, config["monthlyLimit"] == nil, config["used"] == nil,
              let period, let type = period["type"] as? String,
              type == "USAGE_PERIOD_TYPE_WEEKLY" || type == "USAGE_PERIOD_TYPE_MONTHLY",
              let rawStart = period["start"], !(rawStart is NSNull), period["end"] != nil else { return nil }
        if let paid = config["onDemandUsed"] {
            guard let amount = paid as? [String: Any] else { return nil }
            if !amount.isEmpty {
                guard let value = amount["val"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                      value.doubleValue == 0 else { return nil }
            }
        }
        guard let start = date(rawStart) else { throw .unsupported("Unexpected Grok Build period start") }
        return start
    }

    static func observation(_ data: Data, succeeded: Bool, now: Date) throws(ProviderError) -> UsageReading {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = root["status"] as? String else {
            if !succeeded { throw .failed("Check Grok Build with grok usage --json in Terminal") }
            throw .unsupported("Unexpected Grok Build usage format")
        }
        switch status {
        case "unauthenticated", "notLoggedIn", "notSignedIn", "signedOut": throw .signedOut(for: .grok)
        case "modelEndpoint": throw .unsupported("Grok's configured model endpoint has no plan usage")
        case "rateLimited": throw .rateLimited(retryAfter: nil)
        case "ok": break
        default: throw .failed("Grok Build could not read plan usage")
        }

        guard succeeded, root["partialFailure"] is NSNull else {
            throw .failed("Grok Build did not return complete usage")
        }
        return try reading(plan: root["plan"] as? String, period: root["period"] as? String,
                           percent: percentage(root["usedPercent"]), reset: root["resetsAt"], now: now)
    }

    private static func percentage(_ raw: Any?) throws(ProviderError) -> Double {
        guard let percent = raw as? NSNumber, CFGetTypeID(percent) != CFBooleanGetTypeID(),
              percent.doubleValue.isFinite, (0...100).contains(percent.doubleValue) else {
            throw .unsupported("Unexpected Grok Build usage percentage")
        }
        return percent.doubleValue
    }

    private static func date(_ raw: Any) -> Date? {
        guard let value = raw as? String else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions.insert(.withFractionalSeconds)
        return iso.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    private static func reading(plan: String?, period: String?, percent: Double?, reset raw: Any?,
                                now: Date, emptySince: Date? = nil) throws(ProviderError) -> UsageReading {
        let (label, monthlyOnly) = switch period?.lowercased() {
        case "weekly", "usage_period_type_weekly": ("Weekly limit", false)
        case "monthly", "usage_period_type_monthly": ("Monthly limit", true)
        default: ("Included usage", false)
        }
        var reset: Date?
        if let raw, !(raw is NSNull) {
            guard let date = date(raw) else { throw .unsupported("Unexpected Grok Build reset date") }
            reset = date
        }
        guard percent != nil || reset != nil else {
            throw .failed("Grok Build did not return complete usage")
        }
        var allowance = UsageWindow.includedUsage(id: "plan", label: label, usedPercent: percent, resetsAt: reset)
        if percent == nil {
            if let start = emptySince, let reset, start <= now, now < reset {
                allowance.remaining = 1
                allowance.missingUsage = .inferredZero(since: start)
            } else {
                allowance.missingUsage = .unknown
                allowance.detail = ["Grok did not report a usage percentage"]
            }
        }
        var reading = UsageReading(provider: .grok, planName: plan, observedAt: now, windows: [allowance])
        reading.monthlyOnly = monthlyOnly
        return reading
    }
}
