import Foundation

/// Claude subscription usage from Claude Code's own `/usage` command, run headless. Tokenglass
/// never reads Claude's sign-in and never calls Anthropic itself; Claude Code owns both.
public struct ClaudeProvider: UsageProvider {
    static let descriptor = ProviderDescriptor(
        id: .claude, displayName: "Claude", aliases: [],
        signInCommand: "claude auth login", desktopBundleIDs: ["com.anthropic.claudefordesktop"],
        downloadURL: URL(string: "https://claude.com/product/claude-code")!,
        commandLineSetupURL: URL(string: "https://code.claude.com/docs/en/setup")!,
        downloadLinkTitle: "Claude Code (Pro or higher)",
        usagePageURL: URL(string: "https://claude.ai/settings/usage")!,
        headerTooltip: "Open Claude usage and limit resets",
        logoName: "logo-claude", colorLogoName: nil, tint: 0xD97757,
        primaryBar: .init(0x2C92E6, contrastLight: 0x1F7BD0, contrastDark: 0x5BB0F5),
        secondaryBar: .init(0x7BBBF4, contrastLight: 0x4C9BE8, contrastDark: 0xA6D2FA),
        makeProvider: { ClaudeProvider() }
    )

    public var id: ProviderID { Self.descriptor.id }
    let home: URL
    let timeout: TimeInterval
    let clock: @Sendable () -> Date
    let state: ClaudeUsageState
    let run: ClaudeUsageCommand.Run
    let apps: DesktopApps
    let appVersion: String

    /// Default sign-in only (one account per provider); the plan name comes from `~/.claude.json`.
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, apps: DesktopApps = .system) {
        self.init(home: home, timeout: 30, clock: { Date() }, defaults: .standard, run: ClaudeUsageCommand.processRun, apps: apps)
    }

    init(home: URL, timeout: TimeInterval, clock: @escaping @Sendable () -> Date, defaults: UserDefaults,
         appVersion: String = ClaudeUsageState.appVersion(), run: @escaping ClaudeUsageCommand.Run, apps: DesktopApps = .none) {
        self.home = home
        self.timeout = timeout
        self.clock = clock
        self.state = ClaudeUsageState(defaults: defaults)
        self.run = run
        self.apps = apps
        self.appVersion = appVersion
    }

    static let changedMessage = "Claude Code's /usage changed; update Tokenglass"

    static let pausedMessage = "Claude Code isn't answering /usage; trying again tomorrow"

    static let unreadPlanMessage = "Claude Code couldn't read your plan usage"

    /// Versions before 2.1.273 send no report, and later ones leave it out for an account without plan limits.
    static let noReportMessage = "Claude Code reported no plan limits (needs 2.1.273 or later)"

    var profileFile: URL { home.appendingPathComponent(".claude.json") }

    public func isAvailable() -> Bool { CommandLineTool.find("claude", home: home) != nil }
    public func hasDesktopApp() -> Bool { apps.isPresent(id) }

    public func fetch(interactive: Bool) async throws(ProviderError) -> UsageReading {
        guard let claude = CommandLineTool.find("claude", home: home) else { throw .notInstalled }
        let version = ClaudeUsageState.lockKey(claudeVersion: ClaudeUsageCommand.versionKey(of: claude), appVersion: appVersion)
        if state.isLockedOut(key: version) { throw .unsupported(Self.changedMessage) }

        let now = clock()
        if state.pausedUntil(key: version, now: now) != nil { throw .unsupported(Self.pausedMessage) }
        if let resume = state.renewalDeferral(now: now) {
            // Claude Code may be renewing its sign-in; running it now could race that renewal.
            // The engine keeps its last reading and can show why a new one is unavailable.
            throw .rateLimited(retryAfter: resume.timeIntervalSince(now))
        }

        let plan = ClaudeDecoder.planName(profileJSON: try? Data(contentsOf: profileFile))
        guard let result = await ClaudeUsageCommand.execute(claude, home: home, timeout: timeout, run: run) else {
            throw .failed("Could not start claude")
        }

        let complete = result.status == 0 && !result.timedOut && !result.truncated
        let outcome = ClaudeUsageCommand.interpret(result.output, complete: complete)
        switch outcome {
        case .usage(let report, let text, let expiresAt):
            // Kept before parsing: a quota line this build cannot read must not let the next
            // refresh start Claude Code during its renewal.
            state.recordExpiry(expiresAt)
            if ClaudeDecoder.signedOutText(text) { throw .signedOut(for: .claude) }
            let reading: UsageReading
            do {
                switch report {
                case .present(let data):
                    reading = try ClaudeDecoder.observation(reportJSON: data, planName: plan, now: clock())
                case .absent:
                    throw ProviderError.failed(Self.noReportMessage)
                case .malformed:
                    throw ClaudeDecoder.ParseError()
                }
            } catch let error as ProviderError {
                throw error
            } catch {
                throw .failed("Unexpected Claude response")
            }
            return reading
        case .signedOut:
            throw .signedOut(for: .claude)
        case .modelRequest:
            state.lockOut(key: version)
            throw .unsupported(Self.changedMessage)
        case .unreadable:
            if state.recordAmbiguousRun(key: version, now: clock()) { throw .unsupported(Self.pausedMessage) }
            throw .failed(result.timedOut || result.output.isEmpty ? "Claude Code did not answer" : "Unexpected Claude response")
        }
    }
}

public enum ClaudeDecoder {
    /// `oauthAccount.planDisplayName` ("Ultra") -> "Claude Ultra".
    public static func planName(profileJSON: Data?) -> String? {
        guard let profileJSON,
              let root = try? JSONSerialization.jsonObject(with: profileJSON) as? [String: Any],
              let account = root["oauthAccount"] as? [String: Any] else { return nil }
        if let display = account["planDisplayName"] as? String, !display.isEmpty {
            return display.lowercased().hasPrefix("claude") ? display : "Claude \(display)"
        }
        switch account["organizationType"] as? String {
        case "claude_max": return "Claude Max"
        case "claude_pro": return "Claude Pro"
        case "claude_team": return "Claude Team"
        case "claude_enterprise": return "Claude Enterprise"
        default: return nil
        }
    }

    struct ParseError: Error, Equatable {}

    /// Reads `usage_report` from a verified `/usage` run. Its rows are the server's own limits,
    /// rendered as sent so that a new kind of limit needs no update here. A malformed row fails
    /// the whole reading; usage-credits data is optional and never does.
    static func observation(reportJSON: Data, planName: String?, now: Date, locale: Locale = .current) throws -> UsageReading {
        guard let report = try? JSONSerialization.jsonObject(with: reportJSON) as? [String: Any],
              let rateLimitsValue = report["rate_limits"] else { throw ParseError() }
        // Null while Claude Code cannot fetch the plan's usage (offline, rate-limited, no plan).
        if rateLimitsValue is NSNull { throw ProviderError.failed(ClaudeProvider.unreadPlanMessage) }
        guard let rateLimits = rateLimitsValue as? [String: Any] else { throw ParseError() }
        if rateLimits["limits"] == nil || rateLimits["limits"] is NSNull { throw ProviderError.failed(ClaudeProvider.unreadPlanMessage) }
        guard let rows = rateLimits["limits"] as? [Any] else { throw ParseError() }

        struct Row { var kind: String; var group: String; var used: Double; var reset: Date?; var scope: String?; var scoped: Bool }
        let parsed: [Row] = try rows.map { value in
            guard let row = value as? [String: Any], let kind = row["kind"] as? String, !kind.isEmpty,
                  let group = row["group"] as? String, !group.isEmpty,
                  let percent = row["percent"] as? NSNumber, CFGetTypeID(percent) != CFBooleanGetTypeID(),
                  percent.doubleValue.isFinite, percent.doubleValue >= 0 else { throw ParseError() }
            var reset: Date?
            switch row["resets_at"] {
            case nil, is NSNull: reset = nil
            case let text as String:
                guard let date = ClaudeUsageCommand.parseDate(text) else { throw ParseError() }
                reset = date
            default: throw ParseError()
            }
            var scope: String?, scoped = false
            switch row["scope"] {
            case nil, is NSNull: break
            case let object as [String: Any]:
                scoped = true
                scope = ["model", "surface"].lazy
                    .compactMap { ((object[$0] as? [String: Any])?["display_name"] as? String) }
                    .first { !$0.isEmpty }
            default: throw ParseError()
            }
            return Row(kind: kind, group: group, used: percent.doubleValue, reset: reset, scope: scope, scoped: scoped)
        }

        var seen: Set<String> = []
        func uniqueID(_ base: String) -> String {
            var id = base, n = 2
            while !seen.insert(id).inserted { id = "\(base)-\(n)"; n += 1 }
            return id
        }
        // The bar a model- or surface-specific row sits under: the first unscoped row of its group.
        var parents: [String: String] = [:]
        var ids: [String] = []
        for row in parsed {
            let id = uniqueID(row.kind)
            ids.append(id)
            if !row.scoped, parents[row.group] == nil { parents[row.group] = id }
        }
        let weeklyBar = parents["weekly"]
        var windows = zip(parsed, ids).map { row, id -> UsageWindow in
            let group = groupLabel(row.group)
            guard row.scoped else {
                // The 5-hour limit is a line under the weekly bar; it still counts for status.
                if row.group == "session", let weeklyBar {
                    return .fromUsedPercent(id: id, label: "5h limit", usedPercent: row.used, resetsAt: row.reset,
                                            limitReached: row.used >= 100, display: .companion(of: weeklyBar))
                }
                return .fromUsedPercent(id: id, label: group, usedPercent: row.used, resetsAt: row.reset, limitReached: row.used >= 100)
            }
            // A model's own limit, such as Fable, is its own bar under the overall one. Other models
            // still work when it runs out, so it never colours the card.
            let name = row.scope ?? group + " (" + row.kind.replacingOccurrences(of: "_", with: " ") + ")"
            let underParent = row.scope != nil && parents[row.group] != nil
            return .fromUsedPercent(id: id, label: underParent ? name : "\(group), \(name)", usedPercent: row.used,
                                    resetsAt: row.reset, limitReached: row.used >= 100, affectsProviderStatus: false)
        }
        // Fable's share of the weekly limit is drawn lighter at the start of the weekly bar, and
        // Fable's own bar is all light, as on Anthropic's usage page.
        if let weeklyBar, let fable = zip(parsed, windows.indices).first(where: { $0.0.group == "weekly" && $0.0.scope == "Fable" }),
           let parent = windows.firstIndex(where: { $0.id == weeklyBar }) {
            let fableUsed = min(max(fable.0.used, 0), 100) / 100
            windows[fable.1].lighterPart = fableUsed
            windows[fable.1].label += " (up to \(Int((fableShareOfWeekly * 100).rounded()))% of weekly)"
            windows[parent].lighterPart = min(fableUsed * fableShareOfWeekly, 1 - (windows[parent].remaining ?? 1))
        }
        let credits = usageCreditsLine(rateLimits["extra_usage"], locale: locale)
        return UsageReading(provider: .claude, planName: planName, observedAt: now, windows: windows,
                            lines: credits.map { [$0] } ?? [])
    }

    /// Fable can use up to half of the weekly limit, so all of Fable's allowance is 50% of the
    /// week. Anthropic's usage page states this; Claude Code's report does not carry it.
    static let fableShareOfWeekly = 0.5

    /// "session" -> "5h limit", "weekly" -> "Weekly limit", the names Codex and agy use; anything new -> its words, capitalised.
    static func groupLabel(_ group: String) -> String {
        switch group {
        case "session", "five_hour": "5h limit"
        case "weekly": "Weekly limit"
        case "monthly": "Monthly limit"
        default: group.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// "Usage credits: $12.40 of $50.00 used this month" while usage credits are on. Amounts are
    /// in the currency's minor units; anything missing or odd leaves the line out.
    static func usageCreditsLine(_ value: Any?, locale: Locale) -> String? {
        guard let extra = value as? [String: Any], extra["is_enabled"] as? Bool == true,
              let code = extra["currency"] as? String, Locale.commonISOCurrencyCodes.contains(code),
              let used = minorUnits(extra["used_credits"]) else { return nil }
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.locale = locale
        formatter.currencyCode = code
        let exponent = formatter.maximumFractionDigits
        func money(_ minor: Decimal) -> String? {
            var scaled = minor
            for _ in 0..<exponent { scaled /= 10 }
            return formatter.string(from: scaled as NSDecimalNumber)
        }
        guard let spent = money(used) else { return nil }
        switch extra["monthly_limit"] {
        case nil, is NSNull:
            return "Usage credits: \(spent) used this billing period"
        case let limit:
            guard let cap = minorUnits(limit), let capText = money(cap) else { return nil }
            return "Usage credits: \(spent) of \(capText) used this month"
        }
    }

    private static func minorUnits(_ value: Any?) -> Decimal? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
        return number.decimalValue
    }

    /// A subscription is required. Matches only wording that clearly says the user is not signed
    /// in or is on an API key or Console account.
    static func signedOutText(_ answer: String) -> Bool {
        let text = answer.lowercased()
        if ["not logged in", "not signed in", "please run /login", "run /login", "only available for subscription"]
            .contains(where: text.contains) { return true }
        return text.contains("you are currently using") && !text.contains("subscription")
            && ["api key", "console", "api usage"].contains(where: text.contains)
    }
}
