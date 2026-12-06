import Foundation

/// Claude subscription usage from Claude Code's own `/usage` command, run headless. Tokenglass
/// never reads Claude's sign-in and never calls Anthropic itself; Claude Code owns both.
public struct ClaudeProvider: UsageProvider {
    public let id = ProviderID.claude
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
            if let previous = state.lastReading { return previous }
            throw .rateLimited(retryAfter: resume.timeIntervalSince(now))
        }

        let plan = ClaudeDecoder.planName(profileJSON: try? Data(contentsOf: profileFile))
        guard let result = await ClaudeUsageCommand.execute(claude, home: home, timeout: timeout, run: run) else {
            throw .failed("Could not start claude")
        }

        let outcome = ClaudeUsageCommand.interpret(result.output)
        switch outcome {
        case .usage(let text, let expiresAt):
            state.recordVerifiedRun()
            // Kept before parsing: a quota line this build cannot read must not let the next
            // refresh start Claude Code during its renewal.
            state.recordExpiry(expiresAt)
            let reading: UsageReading
            do {
                reading = try ClaudeDecoder.observation(usageText: text, planName: plan, now: clock())
            } catch let error as ProviderError {
                throw error
            } catch {
                throw .failed("Unexpected Claude response")
            }
            state.accept(reading)
            return reading
        case .signedOut:
            state.recordVerifiedRun()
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
            windows.append(.fromUsedPercent(id: id, label: label, usedPercent: used, resetsAt: reset, limitReached: used >= 100))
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

        // Time only: the next occurrence.
        let today = calendar.dateComponents([.year, .month, .day], from: now)
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) else { return nil }
        let next = calendar.dateComponents([.year, .month, .day], from: tomorrow)
        return [today, next]
            .compactMap { moment($0.year!, $0.month!, $0.day!) }
            .first { $0 >= now }
    }
}
