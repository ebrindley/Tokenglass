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
        // Version 1 advertises usage but cannot return a plan reading. Never pass a session or prompt.
        guard let version = await ProcessRunner.runAsync(executable: cli, arguments: ["--version"],
            environment: environment, currentDirectory: root, timeout: min(5, timeout)),
              version.status == 0, !version.timedOut, !version.truncated else {
            throw .failed("Could not check Grok Build CLI version")
        }
        let text = String(decoding: version.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.range(of: #"^(?:grok(?:[ -]build)?(?:[ -]cli)?[: ]+)?v?2\.\d+\.\d+(?:[-+ ].*)?$"#,
                         options: [.regularExpression, .caseInsensitive]) != nil else {
            throw .unsupported("Use the unified Grok Build CLI 2.x to show plan usage")
        }
        guard let result = await ProcessRunner.runAsync(executable: cli, arguments: ["usage", "--json"],
            environment: environment, currentDirectory: root, timeout: timeout), !result.timedOut, !result.truncated else {
            throw .failed("Grok Build did not return complete usage")
        }
        return try GrokDecoder.observation(result.output, succeeded: result.status == 0, now: Date())
    }
}

enum GrokDecoder {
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
        guard let percent = root["usedPercent"] as? NSNumber, CFGetTypeID(percent) != CFBooleanGetTypeID(),
              percent.doubleValue.isFinite, (0...100).contains(percent.doubleValue) else {
            throw .unsupported("Unexpected Grok Build usage percentage")
        }
        let period = (root["period"] as? String)?.lowercased()
        let label = switch period {
        case "weekly": "Weekly limit"
        case "monthly": "Monthly limit"
        default: "Included usage"
        }
        var reset: Date?
        if let raw = root["resetsAt"], !(raw is NSNull) {
            let iso = ISO8601DateFormatter()
            iso.formatOptions.insert(.withFractionalSeconds)
            guard let value = raw as? String, let date = iso.date(from: value) ?? ISO8601DateFormatter().date(from: value)
            else { throw .unsupported("Unexpected Grok Build reset date") }
            reset = date
        }
        let allowance = UsageWindow.includedUsage(id: "plan", label: label, usedPercent: percent.doubleValue, resetsAt: reset)
        var reading = UsageReading(provider: .grok, planName: root["plan"] as? String, observedAt: now, windows: [allowance])
        reading.monthlyOnly = period == "monthly"
        return reading
    }
}
