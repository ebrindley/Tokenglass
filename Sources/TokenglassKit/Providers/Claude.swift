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
            if ClaudeDecoder.signedOutText(text.components(separatedBy: .newlines)) { throw .signedOut(for: .claude) }
            let reading: UsageReading
            do {
                switch report {
                case .present(let data):
                    reading = try ClaudeDecoder.observation(reportJSON: data, planName: plan, now: clock())
                case .absent:
                    reading = try ClaudeDecoder.observation(usageText: text, planName: plan, now: clock())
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

    /// Reads the text `/usage` prints. Only the usage section before "What's contributing" is
    /// parsed, and strictly: a line this does not understand fails the whole reading rather than
    /// showing a partial one.
    static func observation(usageText: String, planName: String?, now: Date) throws -> UsageReading {
        let lines = usageText.components(separatedBy: .newlines)
        let end = lines.firstIndex { $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("what's contributing")
            || $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("what\u{2019}s contributing") } ?? lines.endIndex
        let section = lines[..<end].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        if signedOutText(section) { throw ProviderError.signedOut(for: .claude) }

        var windows: [UsageWindow] = []
        var seen: Set<String> = []
        for line in section where !line.isEmpty {
            if line.hasPrefix("You are currently using your subscription") { continue }
            guard let match = line.wholeMatch(of: windowLine) else { throw ParseError() }
            guard let used = Double(match.output.2), used.isFinite else { throw ParseError() }
            let label = displayLabel(String(match.output.1))
            var id = slug(label)
            if !seen.insert(id).inserted {
                var n = 2
                while !seen.insert("\(id)-\(n)").inserted { n += 1 }
                id = "\(id)-\(n)"
            }
            let reset = match.output.3.flatMap { ClaudeResetTime.parse(String($0), now: now) }
            let scoped = label.hasPrefix("Weekly, ") && label.lowercased() != "weekly, all models"
            windows.append(.fromUsedPercent(id: id, label: label, usedPercent: used, resetsAt: reset,
                                            limitReached: used >= 100, affectsProviderStatus: !scoped))
        }
        guard !windows.isEmpty else { throw ParseError() }
        return UsageReading(provider: .claude, planName: planName, observedAt: now, windows: windows)
    }

    // `<label>: <N>% used`, then optionally ` · resets <when>`.
    private static var windowLine: Regex<(Substring, Substring, Substring, Substring?)> { #/(.+?): ([0-9]+(?:\.[0-9]+)?)% used(?: · resets (.+))?/# }

    /// "Current week (all models)" -> "Weekly, all models", "Current session" -> "5-hour".
    static func displayLabel(_ raw: String) -> String {
        if raw == "Current session" { return "5-hour" }
        if raw == "Current week" { return "Weekly" }
        if raw.hasPrefix("Current week ("), raw.hasSuffix(")") {
            return "Weekly, " + raw.dropFirst("Current week (".count).dropLast()
        }
        if raw.hasPrefix("Current ") { return String(raw.dropFirst("Current ".count)) }
        return raw
    }

    static func slug(_ label: String) -> String {
        let parts = label.lowercased().split { !$0.isLetter && !$0.isNumber }
        return parts.isEmpty ? "window" : parts.joined(separator: "-")
    }

    /// A subscription is required. Matches only wording that clearly says the user is not signed
    /// in or is on an API key or Console account; anything else is left to the strict parser.
    static func signedOutText(_ section: [String]) -> Bool {
        let text = section.joined(separator: "\n").lowercased()
        if ["not logged in", "not signed in", "please run /login", "run /login", "only available for subscription"]
            .contains(where: text.contains) { return true }
        return text.contains("you are currently using") && !text.contains("subscription")
            && ["api key", "console", "api usage"].contains(where: text.contains)
    }
}

/// Reset times as `/usage` words them: "Dec 11 at 12pm (America/New_York)", "11:59am (Zone)".
enum ClaudeResetTime {
    private static var form: Regex<(Substring, Substring?, Substring?, Substring, Substring?, Substring, Substring)> { #/(?:([A-Za-z]{3,9}) ([0-9]{1,2}) at )?([0-9]{1,2})(?::([0-9]{2}))? ?([AaPp][Mm]) \(([^)]+)\)/# }
    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// Nil when the text is not understood, the zone is unknown, or the date is not within 12
    /// hours back and 8 days ahead of `now`; the window is still shown, without a reset time.
    static func parse(_ text: String, now: Date) -> Date? {
        guard let match = text.trimmingCharacters(in: .whitespaces).wholeMatch(of: form),
              let zone = TimeZone(identifier: String(match.output.6)),
              let hour12 = Int(match.output.3), (1...12).contains(hour12) else { return nil }
        let minute = match.output.4.flatMap { Int($0) } ?? 0
        guard (0..<60).contains(minute) else { return nil }
        let pm = match.output.5.lowercased() == "pm"
        let hour = hour12 % 12 + (pm ? 12 : 0)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.locale = Locale(identifier: "en_US_POSIX")

        func moment(_ year: Int, _ month: Int, _ day: Int) -> Date? {
            let parts = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
            guard let date = calendar.date(from: parts) else { return nil }
            // Rejects times that do not exist, such as Feb 30 or 2:30am on the spring-forward day,
            // which Calendar would roll over to another date or hour.
            let back = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
            return back.year == year && back.month == month && back.day == day && back.hour == hour && back.minute == minute
                ? date : nil
        }

        if let monthName = match.output.1, let dayText = match.output.2 {
            guard let month = months.firstIndex(of: String(monthName.lowercased().prefix(3))).map({ $0 + 1 }),
                  let day = Int(dayText) else { return nil }
            let year = calendar.component(.year, from: now)
            let earliest = now.addingTimeInterval(-12 * 3_600), latest = now.addingTimeInterval(8 * 86_400)
            return [year - 1, year, year + 1]
                .compactMap { moment($0, month, day) }
                .filter { $0 >= earliest && $0 <= latest }
                .min()
        }

        // A minute-precision reset may have passed while the CLI was answering.
        let today = calendar.dateComponents([.year, .month, .day], from: now)
        let adjacent = [-1, 1].compactMap { calendar.date(byAdding: .day, value: $0, to: now) }
        return ([today] + adjacent.map { calendar.dateComponents([.year, .month, .day], from: $0) })
            .compactMap { moment($0.year!, $0.month!, $0.day!) }
            .filter { $0 >= now.addingTimeInterval(-90) }.min()
    }
}
