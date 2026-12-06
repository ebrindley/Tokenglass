import Foundation

public enum ProviderID: String, Codable, CaseIterable, Sendable, Identifiable {
    case claude, codex, antigravity, cursor

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .cursor: "Cursor"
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

    public enum Display: Sendable, Equatable {
        /// Its own bar on the card.
        case bar
        /// One compact line under the bar with this id.
        case companion(of: String)
        /// Only in the card's expanded section.
        case more
    }

    public init(id: String, label: String, remaining: Double?, resetsAt: Date?, limitReached: Bool = false,
                display: Display = .bar, detail: [String] = [], note: String? = nil) {
        self.id = id
        self.label = label
        self.remaining = remaining.map { min(max($0, 0), 1) }
        self.resetsAt = resetsAt
        self.limitReached = limitReached
        self.display = display
        self.detail = detail
        self.note = note
    }

    /// Builds a window from a "percent used" value that may exceed 100.
    public static func fromUsedPercent(id: String, label: String, usedPercent: Double?, resetsAt: Date?, limitReached: Bool = false,
                                       display: Display = .bar, detail: [String] = []) -> UsageWindow {
        UsageWindow(id: id, label: label, remaining: usedPercent.map { 1 - $0 / 100 }, resetsAt: resetsAt,
                    limitReached: limitReached, display: display, detail: detail)
    }
}

public struct UsageReading: Sendable, Equatable {
    public var provider: ProviderID
    public var planName: String?
    public var observedAt: Date
    public var windows: [UsageWindow]
    /// The source confirms ordinary use is blocked (not just a window at 0%).
    public var blocked: Bool
    /// Extra detail lines for the expanded card, e.g. a credit balance.
    public var notes: [String]

    public init(provider: ProviderID, planName: String?, observedAt: Date, windows: [UsageWindow], blocked: Bool = false, notes: [String] = []) {
        self.provider = provider
        self.planName = planName
        self.observedAt = observedAt
        self.windows = windows
        self.blocked = blocked
        self.notes = notes
    }

    /// The window with the least left; this drives the card's main bar.
    public var mostConstrained: UsageWindow? {
        windows.filter { $0.remaining != nil }.min { ($0.remaining ?? 1) < ($1.remaining ?? 1) }
    }
}

public enum ProviderError: Error, Sendable, Equatable {
    /// The tool is not installed or not set up on this Mac.
    case notInstalled
    /// Sign-in missing or expired; `fix` is the one-line instruction for the card.
    case signedOut(fix: String)
    /// The Keychain needs the user to click Allow; only an explicit button may prompt.
    case keychainNeedsAccess
    case rateLimited(retryAfter: TimeInterval?)
    case failed(String)

    public var message: String {
        switch self {
        case .notInstalled: "Not installed"
        case .signedOut(let fix): fix
        case .keychainNeedsAccess: "Allow Keychain access"
        case .rateLimited: "Rate limited, retrying later"
        case .failed(let detail): detail
        }
    }
}

public protocol UsageProvider: Sendable {
    var id: ProviderID { get }
    /// Cheap local check: is the tool present on this Mac?
    func isAvailable() -> Bool
    /// `interactive` is true only after the user clicked a button that may show a Keychain prompt.
    func fetch(interactive: Bool) async throws(ProviderError) -> UsageReading
}
