import Foundation

/// One usage window, such as Claude's 5-hour limit or Codex's weekly limit.
public struct UsageWindow: Sendable, Equatable, Identifiable {
    public var id: String
    public var label: String
    /// Fraction left, 0...1. Nil when usage is unknown.
    public var remaining: Double?
    /// An omitted amount can be unknown or displayed as zero for a specific period.
    enum MissingUsage: Sendable, Equatable { case unknown, inferredZero(since: Date) }
    var missingUsage: MissingUsage?
    public var resetsAt: Date?
    /// The source says this window is exhausted and blocking.
    public var limitReached: Bool
    /// Included usage can run out while the service keeps working on paid credits.
    public enum Allowance: Sendable, Equatable { case quota, includedUsage }
    public var allowance: Allowance = .quota
    public var includedUsageExhausted: Bool { allowance == .includedUsage && remaining == 0 }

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

    static let includedUsedUp = "Included usage used up"

    static func includedUsage(id: String, label: String, usedPercent: Double?, resetsAt: Date?,
                              display: Display = .bar) -> UsageWindow {
        var window = fromUsedPercent(id: id, label: label, usedPercent: usedPercent, resetsAt: resetsAt, display: display)
        window.allowance = .includedUsage
        if window.includedUsageExhausted { window.detail = [includedUsedUp] }
        return window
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
    /// Some providers report a different period depending on the signed-in plan.
    var monthlyOnly = false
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

    /// Keep measured usage for the same period when a later reply omits the amount.
    /// The earlier reset bounds how long that reading is still useful.
    func resetForRetainedUsage(from previous: UsageReading) -> Date? {
        if let planName, let priorPlan = previous.planName, planName != priorPlan { return nil }
        for window in windows {
            guard let missing = window.missingUsage, let end = window.resetsAt, end > observedAt,
                  let old = previous.windows.first(where: { $0.id == window.id }), (old.remaining ?? 1) < 1
            else { continue }
            if let reset = old.resetsAt {
                // Allow small timing corrections without treating overlapping weeks as identical.
                if reset > observedAt, abs(reset.timeIntervalSince(end)) <= 300 { return min(reset, end) }
            } else if case .inferredZero(let start) = missing, (start..<end).contains(previous.observedAt) {
                return end
            }
        }
        return nil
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
