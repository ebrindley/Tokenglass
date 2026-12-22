import Foundation

/// Decodes `account/read` and `account/rateLimits/read` results from `codex app-server`.
public enum CodexDecoder {
    struct AccountResult: Decodable {
        struct Account: Decodable { var type: String?; var planType: String? }
        var account: Account?
    }

    struct Window: Decodable {
        var usedPercent: Double?
        var windowDurationMins: Int?
        var resetsAt: Double?
    }

    struct Credits: Decodable {
        var hasCredits: Bool?
        var unlimited: Bool?
        var balance: String?
    }

    struct Limit: Decodable {
        var limitId: String?
        var limitName: String?
        var primary: Window?
        var secondary: Window?
        var credits: Credits?
        var spendControlReached: Bool?
        var planType: String?
        var rateLimitReachedType: String?
    }

    struct ResetCredits: Decodable {
        struct Credit: Decodable { var status: String?; var expiresAt: Double?; var title: String? }
        var credits: [Credit]?
    }

    struct ResetCreditsResult: Decodable { var rateLimitResetCredits: ResetCredits? }

    struct RateLimitsResult: Decodable {
        var ordinaryUsageAllowed: Bool?
        var rateLimits: Limit?
        var rateLimitsByLimitId: [String: Limit]?
    }

    public static func planName(planType: String?) -> String? {
        guard let planType, !planType.isEmpty else { return nil }
        let known = ["free": "Free", "go": "Go", "plus": "Plus", "pro": "Pro", "team": "Business",
                     "business": "Business", "enterprise": "Enterprise", "edu": "Edu"]
        let name = known[planType.lowercased()] ?? planType.capitalized
        return "ChatGPT \(name)"
    }

    static func windowLabel(minutes: Int?) -> String {
        switch minutes {
        case 300: "5h limit"
        case 10_080: "Weekly limit"
        case 43_200, 44_640: "Monthly"
        case let m? where m % 1_440 == 0: "\(m / 1_440)-day"
        case let m? where m % 60 == 0: "\(m / 60)-hour"
        case let m?: "\(m)-minute"
        case nil: "Limit"
        }
    }

    /// The weekly window is the bar; a 5-hour window of the same bucket is a line under it.
    /// Both still count for status.
    static func weeklyFirst(_ windows: [UsageWindow]) -> [UsageWindow] {
        func bucket(_ window: UsageWindow) -> Substring { window.id.prefix(upTo: window.id.lastIndex(of: ".") ?? window.id.endIndex) }
        var result: [UsageWindow] = []
        for window in windows where !window.label.hasSuffix("5h limit") { result.append(window) }
        for window in windows where window.label.hasSuffix("5h limit") {
            var line = window
            if let parent = result.first(where: { bucket($0) == bucket(window) && $0.label.hasSuffix("Weekly limit") }) {
                line.label = "5h limit"
                line.display = .companion(of: parent.id)
            }
            result.append(line)
        }
        return result
    }

    /// "Full reset · expires Dec 26, 12:57 AM EST", one line per kind of reset still available.
    static func resetLines(_ resets: ResetCredits?, timeZone: TimeZone, locale: Locale) -> [String] {
        let available = (resets?.credits ?? []).filter { $0.status == "available" }
        let formatter = DateFormatter()
        formatter.timeZone = timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate("MMMdjmmz")
        var titles: [String] = []
        for credit in available {
            let title = credit.title ?? "Limit reset"
            if !titles.contains(title) { titles.append(title) }
        }
        return titles.map { title in
            let group = available.filter { ($0.title ?? "Limit reset") == title }
            let first = group.compactMap(\.expiresAt).min().map { formatter.string(from: Date(timeIntervalSince1970: $0)) }
            let count = group.count > 1 ? " · \(group.count) available" : ""
            let expiry = first.map { " · \(group.count > 1 ? "first expires" : "expires") \($0)" } ?? ""
            return title + count + expiry
        }
    }

    public static func observation(account: Data, rateLimits: Data, now: Date,
                                   timeZone: TimeZone = .current, locale: Locale = .current) throws -> UsageReading {
        let decoder = JSONDecoder()
        let accountResult = try decoder.decode(AccountResult.self, from: account)
        let limits = try decoder.decode(RateLimitsResult.self, from: rateLimits)

        var buckets: [(String, Limit)] = []
        if let byID = limits.rateLimitsByLimitId, !byID.isEmpty {
            buckets = byID.sorted { $0.key < $1.key }
        } else if let single = limits.rateLimits {
            buckets = [(single.limitId ?? "codex", single)]
        }

        let multipleBuckets = buckets.count > 1
        var windows: [UsageWindow] = []
        var lines: [String] = []
        var anyReached = false
        var spendCapped = false
        for (key, limit) in buckets {
            let reached = limit.rateLimitReachedType != nil
            // A named allowance can be exhausted while the ordinary Codex bucket is usable.
            let scoped = key != "codex" && limits.ordinaryUsageAllowed == true && limits.rateLimitsByLimitId?["codex"] != nil
            if !scoped {
                anyReached = anyReached || reached
                spendCapped = spendCapped || (limit.spendControlReached ?? false)
            }
            let prefix = multipleBuckets && key != "codex" ? "\(limit.limitName ?? key) " : ""
            for (slot, window) in [("primary", limit.primary), ("secondary", limit.secondary)] {
                guard let window else { continue }
                let used = window.usedPercent
                windows.append(.fromUsedPercent(
                    id: "\(key).\(slot)",
                    label: prefix + windowLabel(minutes: window.windowDurationMins),
                    usedPercent: used,
                    resetsAt: window.resetsAt.map { Date(timeIntervalSince1970: $0) },
                    limitReached: reached && (used ?? 0) >= 100, affectsProviderStatus: !scoped
                ))
            }
            if let credits = limit.credits, credits.hasCredits == true, let balance = credits.balance,
               let value = Double(balance), !multipleBuckets || key == "codex" {
                let number = NumberFormatter()
                number.numberStyle = .decimal
                number.maximumFractionDigits = 0
                number.locale = locale
                let amount = number.string(from: NSNumber(value: value.rounded())) ?? "\(Int(value.rounded()))"
                lines.append(credits.unlimited == true ? "Credits: unlimited" : "\(amount) credits remaining")
            }
        }
        windows = weeklyFirst(windows)
        // Resets are optional detail: a shape this build does not know never hides the limits.
        let resets = (try? decoder.decode(ResetCreditsResult.self, from: rateLimits))?.rateLimitResetCredits
        lines = resetLines(resets, timeZone: timeZone, locale: locale) + lines

        let blocked = limits.ordinaryUsageAllowed == false || spendCapped || anyReached
        let planType = accountResult.account?.planType ?? limits.rateLimits?.planType
        var reading = UsageReading(provider: .codex, planName: planName(planType: planType), observedAt: now,
                                   windows: windows, blocked: blocked, lines: lines)
        reading.spendCapped = spendCapped
        return reading
    }
}

/// Talks to `codex app-server` over stdio, one short-lived process per refresh.
/// Codex owns its sign-in and token renewal; Tokenglass only asks for the account and limits.
public struct CodexProvider: UsageProvider {
    public let id = ProviderID.codex
    let home: URL
    let timeout: Duration
    let apps: DesktopApps

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, timeout: Duration = .seconds(20),
                apps: DesktopApps = .system) {
        self.home = home
        self.timeout = timeout
        self.apps = apps
    }

    public func isAvailable() -> Bool { CodexLocator.executable(home: home, apps: apps) != nil }
    public func hasDesktopApp() -> Bool { apps.isPresent(id) }

    public func fetch(interactive: Bool) async throws(ProviderError) -> UsageReading {
        guard let launch = CodexLocator.executable(home: home, apps: apps) else { throw .notInstalled }
        let responses: [Int: Data]
        do {
            responses = try await JSONLineRPC.run(
                executable: launch.url,
                arguments: launch.arguments + ["app-server", "--listen", "stdio://"],
                environment: launch.environment,
                requests: [
                    #"{"id":0,"method":"initialize","params":{"clientInfo":{"name":"tokenglass","version":"1"}}}"#,
                    #"{"method":"initialized"}"#,
                    #"{"id":1,"method":"account/read","params":{"refreshToken":false}}"#,
                    #"{"id":2,"method":"account/rateLimits/read"}"#,
                ],
                awaiting: [1, 2],
                timeout: timeout
            )
        } catch {
            throw .failed("Codex did not answer")
        }

        guard let account = responses[1], let limits = responses[2] else {
            throw .failed("Codex did not answer")
        }
        if let message = JSONLineRPC.errorMessage(limits) ?? JSONLineRPC.errorMessage(account) {
            throw Self.error(for: message)
        }
        do {
            let observation = try CodexDecoder.observation(
                account: JSONLineRPC.result(account) ?? Data("{}".utf8),
                rateLimits: JSONLineRPC.result(limits) ?? Data("{}".utf8),
                now: Date()
            )
            if observation.windows.isEmpty, observation.planName == nil {
                throw ProviderError.signedOut(for: .codex)
            }
            return observation
        } catch let error as ProviderError {
            throw error
        } catch {
            throw .failed("Unexpected Codex response")
        }
    }
}

extension CodexProvider {
    /// Signed out only when Codex says its sign-in is missing, refused or cannot be renewed. Codex
    /// appends the server's response to some errors; that text is neither searched nor shown.
    static func error(for message: String) -> ProviderError {
        let own = message.lowercased().components(separatedBy: "; content-type=")[0]
        let signedOut = ["authentication required to read", "sign in again", "failed: 401"].contains(where: own.contains)
        return signedOut ? .signedOut(for: .codex) : .failed("Could not read Codex usage")
    }
}

/// Finds a runnable codex. GUI apps do not inherit the shell PATH, so look in the usual
/// install places and prefer npm's native binary, which needs no node.
enum CodexLocator {
    struct Launch {
        var url: URL
        var arguments: [String]
        var environment: [String: String]
    }

    static func searchDirectories(home: URL) -> [URL] {
        let h = home.path
        return ["\(h)/.npm-global/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(h)/.local/bin",
                "\(h)/.bun/bin", "\(h)/.volta/bin", "\(h)/.cargo/bin"].map { URL(fileURLWithPath: $0) }
    }

    /// GUI apps start with a minimal PATH; tools launched from here need the usual install places.
    static func environment(home: URL) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let extraPath = searchDirectories(home: home).map(\.path).joined(separator: ":")
        environment["PATH"] = extraPath + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        return environment
    }

    /// The Codex desktop app (never the ChatGPT app) bundles the same CLI.
    static let desktopAppBundleID = "com.openai.codex"

    /// A codex on disk wins over the desktop app's bundled one.
    static func executable(home: URL, apps: DesktopApps) -> Launch? {
        if let launch = executable(home: home) { return launch }
        guard let app = apps.url(bundleID: desktopAppBundleID),
              isInApplications(app, home: home) else { return nil }
        let bundled = app.appendingPathComponent("Contents/Resources/codex-cli/bin/codex")
        guard FileManager.default.isExecutableFile(atPath: bundled.path) else { return nil }
        return Launch(url: bundled, arguments: [], environment: environment(home: home))
    }

    /// LaunchServices also lists apps that were never opened, such as one inside a download or
    /// a mounted disk image, and Tokenglass runs the bundled CLI without asking. Only an app the
    /// user installed in an Applications folder is trusted with that.
    static func isInApplications(_ app: URL, home: URL) -> Bool {
        let parent = app.resolvingSymlinksInPath().deletingLastPathComponent().path
        return [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
            .contains { $0.resolvingSymlinksInPath().path == parent }
    }

    static func executable(home: URL) -> Launch? {
        let fm = FileManager.default
        let environment = environment(home: home)

        for directory in searchDirectories(home: home) {
            let candidate = directory.appendingPathComponent("codex")
            guard fm.isExecutableFile(atPath: candidate.path) else { continue }
            let resolved = candidate.resolvingSymlinksInPath()
            if resolved.pathExtension == "js", let native = nativeBinary(nearScript: resolved) {
                return Launch(url: native, arguments: [], environment: environment)
            }
            return Launch(url: candidate, arguments: [], environment: environment)
        }
        return nil
    }

    /// npm installs ship the real binary under node_modules/@openai/codex-darwin-*/vendor/*/bin/codex.
    static func nativeBinary(nearScript script: URL) -> URL? {
        let fm = FileManager.default
        let packageRoot = script.deletingLastPathComponent().deletingLastPathComponent()
        let scoped = packageRoot.appendingPathComponent("node_modules/@openai")
        guard let platforms = try? fm.contentsOfDirectory(atPath: scoped.path) else { return nil }
        for platform in platforms where platform.hasPrefix("codex-darwin") {
            let vendor = scoped.appendingPathComponent(platform).appendingPathComponent("vendor")
            guard let triples = try? fm.contentsOfDirectory(atPath: vendor.path) else { continue }
            for triple in triples {
                for relative in ["bin/codex", "codex/codex"] {
                    let binary = vendor.appendingPathComponent(triple).appendingPathComponent(relative)
                    if fm.isExecutableFile(atPath: binary.path) { return binary }
                }
            }
        }
        return nil
    }
}
