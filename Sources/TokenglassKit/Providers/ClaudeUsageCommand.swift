import Foundation

/// Runs `claude -p /usage` and decides whether the answer can be trusted.
///
/// `/usage` is a local command: no model request, no cost. In `-p` mode an unknown slash command
/// is sent to the model instead, so a Claude Code version that no longer answers `/usage` locally
/// would turn every refresh into a paid request. Only a result that proves a local run is
/// accepted; anything else stops the command for that Claude Code version.
enum ClaudeUsageCommand {
    typealias Run = @Sendable (_ executable: URL, _ arguments: [String], _ environment: [String: String],
                               _ directory: URL, _ timeout: TimeInterval) async -> ProcessRunner.Result?

    static let arguments = ["-p", "/usage", "--safe-mode", "--no-session-persistence", "--output-format", "json"]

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
        case usage(text: String, expiresAt: Date?)
        /// Claude Code reports no subscription sign-in.
        case signedOut
        /// The prompt reached the model (or cannot be shown not to have).
        case modelRequest
        case unreadable
    }

    static func interpret(_ output: Data) -> Outcome {
        guard let root = try? JSONSerialization.jsonObject(with: output) as? [String: Any] else { return .unreadable }
        let text = root["result"] as? String ?? ""
        let noModelRun = isZero(root["num_turns"]) && isZero(root["total_cost_usd"]) && noTokens(root["usage"])

        if noModelRun, root["type"] as? String == "result", root["local_command"] as? String == "usage" {
            return .usage(text: text, expiresAt: (root["credential_expires_at"] as? String).flatMap(parseDate))
        }
        // A sign-in complaint that made no model request is not a changed command.
        if noModelRun, ClaudeDecoder.signedOutText(text.components(separatedBy: .newlines)) { return .signedOut }
        // Lock the version out only on evidence that the model ran; an error that never reached
        // the model (offline, a crash) must not disable Claude until the next Claude Code update.
        return madeModelRequest(root) ? .modelRequest : .unreadable
    }

    private static func madeModelRequest(_ root: [String: Any]) -> Bool {
        let positive = { (value: Any?) in ((value as? NSNumber)?.doubleValue ?? 0) > 0 }
        let usage = root["usage"] as? [String: Any] ?? [:]
        return positive(root["num_turns"]) || positive(root["total_cost_usd"])
            || ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"].contains { positive(usage[$0]) }
    }

    private static func isZero(_ value: Any?) -> Bool { (value as? NSNumber)?.doubleValue == 0 }

    private static func noTokens(_ usage: Any?) -> Bool {
        guard let usage = usage as? [String: Any] else { return false }
        let keys = ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
        return keys.allSatisfy { ((usage[$0] as? NSNumber)?.doubleValue ?? 0) == 0 }
    }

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
    static let expiryKey = "claudeCredentialExpiresAt"
    /// Claude Code renews its sign-in shortly before it expires; stay out of its way around that.
    static let renewalLead: TimeInterval = 10 * 60
    static let renewalLag: TimeInterval = 60 * 60

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let stored = defaults.object(forKey: Self.expiryKey) as? Double { expiry = Date(timeIntervalSince1970: stored) }
    }

    var disabledVersion: String? { defaults.string(forKey: Self.disabledKey) }

    func disable(version: String) { defaults.set(version, forKey: Self.disabledKey) }

    var lastReading: UsageReading? { lock.withLock { reading } }

    /// When the run may resume, if `now` falls in the renewal window.
    func renewalDeferral(now: Date) -> Date? {
        lock.withLock {
            guard let expiry, now >= expiry.addingTimeInterval(-Self.renewalLead),
                  now < expiry.addingTimeInterval(Self.renewalLag) else { return nil }
            return expiry.addingTimeInterval(Self.renewalLag)
        }
    }

    func accept(_ new: UsageReading, expiresAt: Date?) {
        lock.withLock {
            reading = new
            if let expiresAt {
                expiry = expiresAt
                defaults.set(expiresAt.timeIntervalSince1970, forKey: Self.expiryKey)
            }
        }
    }
}
