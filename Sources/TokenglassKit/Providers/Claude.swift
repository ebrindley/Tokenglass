import Foundation
import Security

/// Claude subscription usage from `api.anthropic.com/api/oauth/usage`, using the access token
/// Claude Code already keeps in the Keychain. Read-only: the token is never refreshed here,
/// because Claude Code's refresh tokens are single-use and a refresh would sign Claude Code out.
public struct ClaudeProvider: UsageProvider {
    public let id = ProviderID.claude
    let home: URL
    let session: URLSession
    let apps: DesktopApps

    /// Default sign-in only (one account per provider): `~/.claude.json` and the
    /// `Claude Code-credentials` Keychain item.
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, session: URLSession = .shared,
                apps: DesktopApps = .system) {
        self.home = home
        self.session = session
        self.apps = apps
    }

    static let keychainService = "Claude Code-credentials"

    var profileFile: URL { home.appendingPathComponent(".claude.json") }

    public func isAvailable() -> Bool { CommandLineTool.find("claude", home: home) != nil }
    public func hasDesktopApp() -> Bool { apps.isPresent(id) }

    public func fetch(interactive: Bool) async throws(ProviderError) -> UsageReading {
        let plan = ClaudeDecoder.planName(profileJSON: try? Data(contentsOf: profileFile))

        let credentials: ClaudeKeychain.Credentials
        switch ClaudeKeychain.read(service: Self.keychainService, interactive: interactive) {
        case .success(let value): credentials = value
        case .failure(let error): throw error
        }
        if let expiresAt = credentials.expiresAt, expiresAt <= Date() {
            throw .signedOut(for: .claude, expired: true)
        }

        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.timeoutInterval = 20
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("claude-code/\(ClaudeDecoder.installedVersion(home: home) ?? "2.1.0")", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw .failed("Could not reach Anthropic")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200: break
        case 401, 403: throw .signedOut(for: .claude, expired: true)
        case 429:
            let retry = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            throw .rateLimited(retryAfter: retry)
        default: throw .failed("Anthropic returned \(status)")
        }

        do {
            return try ClaudeDecoder.observation(usageJSON: data, planName: plan, now: Date())
        } catch {
            throw .failed("Unexpected Claude response")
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

    static let labels: [String: String] = [
        "five_hour": "5-hour",
        "seven_day": "Weekly",
        "seven_day_opus": "Weekly Opus",
        "seven_day_sonnet": "Weekly Sonnet",
        "seven_day_oauth_apps": "Weekly apps",
        "extra_usage": "Extra usage",
    ]
    static let order = ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", "seven_day_oauth_apps", "extra_usage"]

    public static func observation(usageJSON: Data, planName: String?, now: Date) throws -> UsageReading {
        guard let root = try JSONSerialization.jsonObject(with: usageJSON) as? [String: Any] else {
            throw CocoaError(.coderReadCorrupt)
        }
        let windows: [UsageWindow]
        if let limits = root["limits"] as? [[String: Any]], !limits.isEmpty {
            windows = limitWindows(limits)
        } else {
            windows = legacyWindows(root)
        }
        return UsageReading(provider: .claude, planName: planName, observedAt: now, windows: windows,
                            notes: notes(root, limits: root["limits"] as? [[String: Any]] ?? []))
    }

    /// `limits[]` lists every limit that applies, including per-model ones such as Fable's,
    /// so a limit Claude adds later shows up without a code change.
    static func limitWindows(_ limits: [[String: Any]]) -> [UsageWindow] {
        let scoped = limits.contains { $0["scope"] is [String: Any] }
        return limits.enumerated().compactMap { index, limit in
            guard let used = ((limit["percent_precise"] ?? limit["percent"]) as? NSNumber)?.doubleValue else { return nil }
            let label = limitLabel(limit, anyScoped: scoped)
            return .fromUsedPercent(
                id: (limit["kind"] as? String ?? "limit") + "-\(index)", label: label, usedPercent: used,
                resetsAt: date(limit["resets_at"]), limitReached: used >= 100
            )
        }
    }

    /// "Weekly, all models", "Weekly, Fable", "5-hour".
    static func limitLabel(_ limit: [String: Any], anyScoped: Bool) -> String {
        let group = limit["group"] as? String ?? ""
        let period = switch group {
        case "weekly": "Weekly"
        case "five_hour", "session", "5h": "5-hour"
        case "": "Limit"
        default: group.replacingOccurrences(of: "_", with: " ").capitalized
        }
        if let scope = limit["scope"] as? [String: Any] {
            let model = (scope["model"] as? [String: Any])?["display_name"] as? String
            let surface = (scope["surface"] as? [String: Any])?["display_name"] as? String ?? scope["surface"] as? String
            if let name = model ?? surface { return "\(period), \(name)" }
        }
        return anyScoped ? "\(period), all models" : period
    }

    /// Older response shape: one object per window key.
    static func legacyWindows(_ root: [String: Any]) -> [UsageWindow] {
        var windows: [UsageWindow] = []
        let keys = root.keys.sorted { (order.firstIndex(of: $0) ?? 99, $0) < (order.firstIndex(of: $1) ?? 99, $1) }
        for key in keys where labels[key] != nil {
            guard let entry = root[key] as? [String: Any] else { continue }
            if key == "extra_usage", (entry["is_enabled"] as? Bool) != true { continue }
            guard let utilization = (entry["utilization"] as? NSNumber)?.doubleValue else { continue }
            windows.append(.fromUsedPercent(
                id: key, label: labels[key]!, usedPercent: utilization,
                resetsAt: date(entry["resets_at"]),
                limitReached: utilization >= 100 && key != "extra_usage"
            ))
        }
        return windows
    }

    /// Lines for the expanded card: where the week went, per-model allowances, extra usage.
    static func notes(_ root: [String: Any], limits: [[String: Any]]) -> [String] {
        var notes: [String] = []
        if let rows = (root["seven_day_breakdown"] as? [String: Any])?["rows"] as? [[String: Any]], !rows.isEmpty {
            let parts = rows.compactMap { row -> String? in
                guard let name = row["display_name"] as? String,
                      let share = (row["percent_of_limit"] as? NSNumber)?.intValue else { return nil }
                return "\(name) \(share)%"
            }
            if !parts.isEmpty { notes.append("This week: " + parts.joined(separator: " · ")) }
        }
        for share in root["weekly_scoped_shares"] as? [[String: Any]] ?? [] {
            guard let index = (share["limit_index"] as? NSNumber)?.intValue, limits.indices.contains(index),
                  let allowance = (share["allowance_percent_of_weekly"] as? NSNumber)?.intValue,
                  let used = (share["used_percent_of_weekly"] as? NSNumber)?.intValue else { continue }
            let scope = limits[index]["scope"] as? [String: Any]
            let name = (scope?["model"] as? [String: Any])?["display_name"] as? String ?? "This model"
            notes.append("\(name) can use up to \(allowance)% of the weekly limit (\(used)% used so far)")
        }
        if let extra = root["extra_usage"] as? [String: Any] {
            if (extra["is_enabled"] as? Bool) == true {
                let used = (extra["utilization"] as? NSNumber).map { " (\(Int($0.doubleValue.rounded()))% of monthly limit used)" } ?? ""
                notes.append("Extra usage: on\(used)")
            } else {
                notes.append("Extra usage: off")
            }
        }
        return notes
    }

    static func date(_ value: Any?) -> Date? {
        if let text = value as? String {
            // The API sends microseconds ("…:59.943648+00:00"), which ISO8601DateFormatter
            // rejects; reset times need no sub-second precision.
            let trimmed = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
            return ISO8601DateFormatter().date(from: trimmed)
        }
        if let seconds = value as? Double { return Date(timeIntervalSince1970: seconds) }
        return nil
    }

    /// Version from the `claude` launcher symlink (…/versions/2.1.337), for the User-Agent.
    static func installedVersion(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let launcher = home.appendingPathComponent(".local/bin/claude")
        let target = launcher.resolvingSymlinksInPath().lastPathComponent
        return target.first?.isNumber == true ? target : nil
    }
}

enum ClaudeKeychain {
    struct Credentials {
        var accessToken: String
        var expiresAt: Date?
    }

    static func read(service: String, interactive: Bool) -> Result<Credentials, ProviderError> {
        KeychainItem.read(service: service, interactive: interactive, provider: .claude).flatMap(parse)
    }

    static func parse(_ data: Data) -> Result<Credentials, ProviderError> {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else {
            return .failure(.signedOut(for: .claude))
        }
        let expires = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return .success(Credentials(accessToken: token, expiresAt: expires))
    }
}
