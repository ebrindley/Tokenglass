import Foundation

public enum ProviderID: String, Codable, CaseIterable, Sendable, Identifiable {
    case claude, codex, antigravity, cursor, openCode

    public var id: String { rawValue }

    /// Turns a saved list of raw IDs into a full order: unknown and repeated IDs are dropped,
    /// and providers missing from the list (a newer one) follow in default order.
    public static func ordered(_ raw: [String]) -> [ProviderID] {
        var seen = Set<ProviderID>()
        var result = raw.compactMap(ProviderID.init(rawValue:)).filter { seen.insert($0).inserted }
        result += allCases.filter { !seen.contains($0) }
        return result
    }

    public var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .cursor: "Cursor"
        case .openCode: "OpenCode"
        }
    }

    /// What the user runs in Terminal to sign in. Tokenglass never runs it.
    public var signInCommand: String {
        switch self {
        case .claude: "claude auth login"
        case .codex: "codex login"
        case .antigravity: "agy"
        case .cursor: "cursor-agent login"
        case .openCode: "opencode auth login"
        }
    }

    /// What to do about an expired sign-in where the tool renews its own, so signing in again is not needed.
    public var renewalHint: String? { self == .openCode ? "Open OpenCode to renew its sign-in" : nil }

    /// Every limit it reports is monthly. The menu bar compares weekly limits among providers
    /// that are fine, so a monthly share leads only when no weekly one is there.
    var monthlyOnly: Bool { self == .cursor }

    /// Desktop apps from the same vendor. They do not give Tokenglass a usage source,
    /// but they tell the empty states to point at the command-line tool instead.
    var desktopBundleIDs: [String] {
        switch self {
        case .claude: ["com.anthropic.claudefordesktop"]
        case .codex: ["com.openai.codex"]
        case .antigravity: ["com.google.antigravity", "com.google.antigravity-ide"]
        case .cursor: ["com.todesktop.230313mzl4w4u92"]
        case .openCode: ["ai.opencode.desktop"]
        }
    }

    public var downloadURL: URL {
        switch self {
        case .claude: URL(string: "https://claude.com/product/claude-code")!
        case .codex: URL(string: "https://chatgpt.com/codex")!
        case .antigravity: URL(string: "https://antigravity.google/download")!
        case .cursor: URL(string: "https://cursor.com/download")!
        case .openCode: URL(string: "https://opencode.ai/download")!
        }
    }

    public var commandLineSetupURL: URL {
        switch self {
        case .claude: URL(string: "https://code.claude.com/docs/en/setup")!
        case .codex: URL(string: "https://learn.chatgpt.com/docs/cli")!
        case .antigravity: URL(string: "https://antigravity.google/docs/cli")!
        case .cursor: URL(string: "https://cursor.com/cli")!
        case .openCode: URL(string: "https://opencode.ai/docs/")!
        }
    }

    /// The vendor's own page for usage, where its resets and extra usage are offered. Tokenglass only
    /// opens it. Nil where no such page is confirmed: Antigravity shows usage only in its app.
    public var usagePageURL: URL? {
        switch self {
        case .claude: URL(string: "https://claude.ai/settings/usage")!
        case .codex: URL(string: "https://chatgpt.com/settings/usage?tab=overview")!
        case .antigravity, .cursor, .openCode: nil
        }
    }

    /// Where the top of a provider's card leads. It is separate from `usagePageURL`, which also drives
    /// the near-limit link and notification clicks. Nil for Antigravity, which shows usage only in its app.
    public var homePageURL: URL? {
        switch self {
        case .claude, .codex: usagePageURL
        case .cursor: URL(string: "https://cursor.com/dashboard/")!
        case .openCode: URL(string: "https://opencode.ai/console/")!
        case .antigravity: nil
        }
    }

    /// Shown with the usage page link on an organization plan, where members cannot buy more themselves.
    public func usagePageNote(planName: String?) -> String? {
        let plan = planName?.lowercased() ?? ""
        switch self {
        case .claude where plan.hasSuffix("team") || plan.hasSuffix("enterprise"):
            return "Your organization's owners manage extra usage"
        case .codex where ["business", "enterprise", "edu"].contains { plan.hasSuffix($0) }:
            return "Your workspace admins manage credits"
        default:
            return nil
        }
    }
}

/// One usage window, such as Claude's 5-hour limit or Codex's weekly limit.
public struct UsageWindow: Sendable, Equatable, Identifiable {
    public var id: String
    public var label: String
    /// Fraction left, 0...1. Nil when the source gives no number.
    public var remaining: Double?
    public var resetsAt: Date?
    /// The source says this window is exhausted and blocking.
    public var limitReached: Bool
    /// Where the card shows this window. Every window counts for status either way.
    public var display: Display
    /// Lines shown under the bar, such as the models that used this allowance.
    public var detail: [String]
    /// Replaces the reset time, e.g. "not used yet".
    public var note: String?
    /// False for a limit on one model or surface: it is shown, but the provider's headline,
    /// colour, menu bar and notifications follow only the limits that cover everything.
    public var affectsProviderStatus: Bool
    /// The start of the bar drawn in a lighter shade, as a share of the whole limit: the part of
    /// Claude's weekly limit that Fable used, or all of Fable's own bar.
    public var lighterPart: Double?

    public enum Display: Sendable, Equatable {
        /// Its own bar on the card.
        case bar
        /// One compact line under the bar with this id.
        case companion(of: String)
        /// Only in the card's expanded section.
        case more
    }

    public init(id: String, label: String, remaining: Double?, resetsAt: Date?, limitReached: Bool = false,
                display: Display = .bar, detail: [String] = [], note: String? = nil, affectsProviderStatus: Bool = true) {
        self.id = id
        self.label = label
        self.remaining = remaining.map { min(max($0, 0), 1) }
        self.resetsAt = resetsAt
        self.limitReached = limitReached
        self.display = display
        self.detail = detail
        self.note = note
        self.affectsProviderStatus = affectsProviderStatus
    }

    /// Builds a window from a "percent used" value that may exceed 100.
    public static func fromUsedPercent(id: String, label: String, usedPercent: Double?, resetsAt: Date?, limitReached: Bool = false,
                                       display: Display = .bar, detail: [String] = [], affectsProviderStatus: Bool = true) -> UsageWindow {
        UsageWindow(id: id, label: label, remaining: usedPercent.map { 1 - $0 / 100 }, resetsAt: resetsAt,
                    limitReached: limitReached, display: display, detail: detail, affectsProviderStatus: affectsProviderStatus)
    }
}

public struct UsageReading: Sendable, Equatable {
    public var provider: ProviderID
    public var planName: String?
    public var observedAt: Date
    public var windows: [UsageWindow]
    /// The source confirms ordinary use is blocked (not just a window at 0%).
    public var blocked: Bool
    /// A spending cap can remain in force even after a quota window resets.
    var spendCapped = false
    var accountBlocked: Bool {
        spendCapped || (blocked && !windows.contains { $0.affectsProviderStatus && $0.limitReached })
    }
    /// Lines shown on the card under the bars, such as limit resets and a credit balance.
    public var lines: [String]
    /// Extra detail lines for the expanded card.
    public var notes: [String]

    public init(provider: ProviderID, planName: String?, observedAt: Date, windows: [UsageWindow], blocked: Bool = false,
                lines: [String] = [], notes: [String] = []) {
        self.provider = provider
        self.planName = planName
        self.observedAt = observedAt
        self.windows = windows
        self.blocked = blocked
        self.lines = lines
        self.notes = notes
    }

    /// The window with the least left; this drives the card's main bar.
    public var mostConstrained: UsageWindow? {
        windows.filter { $0.remaining != nil && $0.affectsProviderStatus }.min { ($0.remaining ?? 1) < ($1.remaining ?? 1) }
    }
}

public enum ProviderError: Error, Sendable, Equatable {
    /// The tool is not installed or not set up on this Mac.
    case notInstalled
    /// Sign-in missing or expired; `command` is what the user runs in Terminal to fix it.
    case signedOut(command: String, expired: Bool)
    /// The Keychain needs the user to click Allow; only an explicit button may prompt.
    case keychainNeedsAccess
    case rateLimited(retryAfter: TimeInterval?)
    case failed(String)
    /// The tool's interface changed in a way Tokenglass will not work around; the message says what to update.
    case unsupported(String)

    public static func signedOut(for provider: ProviderID, expired: Bool = false) -> ProviderError {
        .signedOut(command: provider.signInCommand, expired: expired)
    }

    public var message: String {
        switch self {
        case .notInstalled: "Not installed"
        case .signedOut(let command, let expired): "\(expired ? "Session expired" : "Not signed in"). Run \(command) in Terminal"
        case .keychainNeedsAccess: "Allow Keychain access"
        case .rateLimited: "Rate limited, retrying later"
        case .failed(let detail), .unsupported(let detail): detail
        }
    }
}

public protocol UsageProvider: Sendable {
    var id: ProviderID { get }
    /// Cheap local check: is the command-line tool Tokenglass reads through on this Mac?
    func isAvailable() -> Bool
    /// The vendor's desktop app is on this Mac (which is not enough to read usage).
    func hasDesktopApp() -> Bool
    /// `interactive` is true only after the user clicked a button that may show a Keychain prompt.
    func fetch(interactive: Bool) async throws(ProviderError) -> UsageReading
    /// Drops details kept between refreshes, so a manual refresh reads everything again.
    func forgetCachedDetails() async
}

extension UsageProvider {
    public func hasDesktopApp() -> Bool { false }
    public func forgetCachedDetails() async {}
}
