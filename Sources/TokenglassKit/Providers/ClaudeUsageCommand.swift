import Foundation

/// Runs `claude -p /usage` and decides whether the answer can be trusted.
///
/// `/usage` is a local command: no model request, no cost. In `-p` mode an unknown slash command
/// is sent to the model instead, so a Claude Code version that no longer answers `/usage` locally
/// would turn every refresh into a paid request. Only a run that proves it stayed local is
/// accepted; evidence of a model request stops the command for that Claude Code version.
///
/// The output is stream-json so that the run carries `usage_report`, the structured form of the
/// /usage answer documented for the Agent SDK. The text answer is still read when it is missing.
enum ClaudeUsageCommand {
    typealias Run = @Sendable (_ executable: URL, _ arguments: [String], _ environment: [String: String],
                               _ directory: URL, _ timeout: TimeInterval) async -> ProcessRunner.Result?

    static let arguments = ["-p", "/usage", "--safe-mode", "--no-session-persistence", "--output-format", "stream-json", "--verbose"]

    static let processRun: Run = { executable, arguments, environment, directory, timeout in
        await ProcessRunner.runAsync(executable: executable, arguments: arguments, environment: environment,
                                     currentDirectory: directory, timeout: timeout)
    }

    /// The installed version, from the launcher symlink (`…/versions/2.1.337`). An install that
    /// does not name its version that way is told apart by file date, so an update still counts
    /// as a new version.
    static func versionKey(of executable: URL) -> String {
        let resolved = executable.resolvingSymlinksInPath()
        let name = resolved.lastPathComponent
        if name.first?.isNumber == true { return name }
        let modified = (try? FileManager.default.attributesOfItem(atPath: resolved.path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        return "\(resolved.path)@\(Int(modified))"
    }

    /// Only what Claude Code needs to find its own sign-in; nothing else from the app's environment.
    static func environment(home: URL, base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR", "SHELL"] {
            if let value = base[key], !value.isEmpty { environment[key] = value }
        }
        if environment["HOME"] == nil { environment["HOME"] = home.path }
        environment["PATH"] = (CodexLocator.searchDirectories(home: home).map(\.path) + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
            .joined(separator: ":")
        return environment
    }

    /// Runs in a fresh empty directory so Claude Code finds no project to load, removed afterwards.
    static func execute(_ claude: URL, home: URL, timeout: TimeInterval, run: Run) async -> ProcessRunner.Result? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenglass-claude-\(UUID().uuidString)", isDirectory: true)
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) } catch { return nil }
        defer { try? FileManager.default.removeItem(at: directory) }
        return await run(claude, arguments, environment(home: home), directory, timeout)
    }

    enum Outcome: Equatable {
        case usage(report: Report, text: String, expiresAt: Date?)
        /// Claude Code reports no subscription sign-in.
        case signedOut
        /// The prompt reached the model.
        case modelRequest
        /// Nothing proves a local run and nothing proves a model run: a timeout, a cut-off or
        /// unparseable stream, or a result that lacks `local_command` or an explicit zero counter.
        case unreadable
    }

    /// The structured `usage_report` of a verified run.
    enum Report: Equatable {
        /// This Claude Code does not send one; read the text instead.
        case absent
        /// The report object, as JSON.
        case present(Data)
        /// Sent, but not an object.
        case malformed
    }

    private static let tokenFields = ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
    /// The model Claude Code names on a message it wrote itself.
    private static let localModel = "<synthetic>"

    /// `complete` is false when the process failed, timed out or its output was cut off: such a
    /// run can still prove a model request, but never a good reading.
    static func interpret(_ output: Data, complete: Bool) -> Outcome {
        var events: [[String: Any]] = []
        var malformed = false
        for line in output.split(separator: UInt8(ascii: "\n")) where !line.allSatisfy({ $0 == 32 || $0 == 13 || $0 == 9 }) {
            if let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] { events.append(event) } else { malformed = true }
        }
        // Evidence of a model request wins over anything else in the stream.
        if events.contains(where: madeModelRequest) { return .modelRequest }

        let results = events.filter { $0["type"] as? String == "result" }
        guard !malformed, results.count == 1, let result = results.first else { return .unreadable }
        let text = result["result"] as? String ?? ""
        guard hasExplicitZeroCounters(result) else { return .unreadable }

        if complete, result["subtype"] as? String == "success", result["local_command"] as? String == "usage" {
            let reports = events.filter { $0["usage_report"] != nil }
            guard reports.count <= 1 else { return .unreadable }
            var report = Report.absent
            if let carrier = reports.first {
                // The message carrying the report must itself be the local command's answer.
                guard carrier["type"] as? String == "assistant",
                      (carrier["local_command_run"] as? [String: Any])?["command"] as? String == "usage",
                      let message = carrier["message"] as? [String: Any], message["model"] as? String == localModel,
                      let usage = message["usage"] as? [String: Any], tokenFields.allSatisfy({ isZero(usage[$0]) })
                else { return .unreadable }
                if let object = carrier["usage_report"] as? [String: Any],
                   let data = try? JSONSerialization.data(withJSONObject: object) {
                    report = .present(data)
                } else {
                    report = .malformed
                }
            }
            return .usage(report: report, text: text, expiresAt: (result["credential_expires_at"] as? String).flatMap(parseDate))
        }
        // A sign-in complaint that made no model request is not a changed command.
        if ClaudeDecoder.signedOutText(text.components(separatedBy: .newlines)) { return .signedOut }
        return .unreadable
    }

    /// A missing counter is not a zero: every counter must be present and zero.
    private static func hasExplicitZeroCounters(_ root: [String: Any]) -> Bool {
        guard isZero(root["num_turns"]), isZero(root["total_cost_usd"]), let usage = root["usage"] as? [String: Any] else { return false }
        return tokenFields.allSatisfy { isZero(usage[$0]) }
    }

    /// Positive counters, time spent calling the API, or a message a real model wrote. A message
    /// that names no model proves nothing either way.
    private static func madeModelRequest(_ event: [String: Any]) -> Bool {
        let positive = { (value: Any?) in (number(value)?.doubleValue ?? 0) > 0 }
        let usage = event["usage"] as? [String: Any] ?? [:]
        if positive(event["num_turns"]) || positive(event["total_cost_usd"]) || positive(event["duration_api_ms"])
            || tokenFields.contains(where: { positive(usage[$0]) }) { return true }
        if let message = event["message"] as? [String: Any] {
            if let model = message["model"] as? String, model != localModel { return true }
            let messageUsage = message["usage"] as? [String: Any] ?? [:]
            if tokenFields.contains(where: { positive(messageUsage[$0]) }) { return true }
        }
        return false
    }

    private static func number(_ value: Any?) -> NSNumber? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number
    }

    private static func isZero(_ value: Any?) -> Bool { number(value)?.doubleValue == 0 }

    static func parseDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

/// What Tokenglass remembers between runs: the Claude Code version it must not run again, when
/// Claude Code's own sign-in renews, and the last good reading.
final class ClaudeUsageState: @unchecked Sendable {
    private let lock = NSLock()
    private let defaults: UserDefaults
    private var reading: UsageReading?
    private var expiry: Date?

    static let disabledKey = "claudeUsageDisabledVersion"
    static let ambiguousKey = "claudeUsageAmbiguousRuns"
    static let pausedKey = "claudeUsagePausedUntil"
    /// How long repeated ambiguous runs stop the command. Unlike a proven model request, they can
    /// also mean Claude Code was offline, so they pause rather than lock the version out.
    static let ambiguousPause: TimeInterval = 24 * 60 * 60
    static let expiryKey = "claudeCredentialExpiresAt"
    /// Runs within a day that prove neither a local answer nor a model request before the command pauses.
    static let ambiguousLimit = 3
    /// Claude Code renews its sign-in shortly before it expires; stay out of its way around that.
    static let renewalLead: TimeInterval = 10 * 60
    static let renewalLag: TimeInterval = 60 * 60

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let stored = defaults.object(forKey: Self.expiryKey) as? Double { expiry = Date(timeIntervalSince1970: stored) }
    }

    /// The lockout is per Claude Code version and per Tokenglass version, so updating either retries.
    static func lockKey(claudeVersion: String, appVersion: String) -> String { "\(claudeVersion) | Tokenglass \(appVersion)" }

    /// Tokenglass's own version; "dev" when run outside an app bundle.
    static func appVersion(bundle: Bundle = .main) -> String {
        (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "dev"
    }

    func isLockedOut(key: String) -> Bool { lock.withLock { defaults.string(forKey: Self.disabledKey) == key } }

    func lockOut(key: String) {
        lock.withLock {
            defaults.set(key, forKey: Self.disabledKey)
            defaults.removeObject(forKey: Self.ambiguousKey)
        }
    }

    /// When the command may run again for `key`, if repeated ambiguous runs paused it.
    func pausedUntil(key: String, now: Date) -> Date? {
        lock.withLock {
            guard let stored = defaults.dictionary(forKey: Self.pausedKey), stored["key"] as? String == key,
                  let until = (stored["until"] as? Double).map(Date.init(timeIntervalSince1970:)), until > now else { return nil }
            return until
        }
    }

    /// Counts one more ambiguous run; the command pauses for a day once the limit is reached
    /// within the past day. Verified runs in between do not reset the count, so a Claude Code
    /// that answers only some of the time still runs ambiguously at most three times a day.
    /// Returns whether it is now paused.
    @discardableResult
    func recordAmbiguousRun(key: String, now: Date) -> Bool {
        lock.withLock {
            let stored = defaults.dictionary(forKey: Self.ambiguousKey)
            let since = now.addingTimeInterval(-Self.ambiguousPause).timeIntervalSince1970
            let previous = (stored?["key"] as? String == key ? stored?["runs"] as? [Double] ?? [] : []).filter { $0 > since }
            let runs = previous + [now.timeIntervalSince1970]
            if runs.count >= Self.ambiguousLimit {
                defaults.set(["key": key, "until": now.addingTimeInterval(Self.ambiguousPause).timeIntervalSince1970],
                             forKey: Self.pausedKey)
                defaults.removeObject(forKey: Self.ambiguousKey)
                return true
            }
            defaults.set(["key": key, "runs": runs], forKey: Self.ambiguousKey)
            return false
        }
    }


    var lastReading: UsageReading? { lock.withLock { reading } }

    /// When the run may resume, if `now` falls in the renewal window.
    func renewalDeferral(now: Date) -> Date? {
        lock.withLock {
            guard let expiry, now >= expiry.addingTimeInterval(-Self.renewalLead),
                  now < expiry.addingTimeInterval(Self.renewalLag) else { return nil }
            return expiry.addingTimeInterval(Self.renewalLag)
        }
    }

    func recordExpiry(_ expiresAt: Date?) {
        guard let expiresAt else { return }
        lock.withLock {
            expiry = expiresAt
            defaults.set(expiresAt.timeIntervalSince1970, forKey: Self.expiryKey)
        }
    }

    func accept(_ new: UsageReading) { lock.withLock { reading = new } }
}
