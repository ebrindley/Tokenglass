import Foundation

public enum ProviderID: String, Codable, CaseIterable, Sendable, Identifiable {
    case claude, codex, antigravity, cursor, openCode, copilot, grok

    public var id: String { rawValue }

    /// Card order is independent of the registration order that breaks ties in the menu bar.
    public static let defaultCardOrder: [ProviderID] = {
        let preferred: [ProviderID] = [.claude, .codex, .antigravity, .copilot, .openCode, .cursor, .grok]
        return preferred + allCases.filter { !preferred.contains($0) }
    }()

    /// Turns a saved list of raw IDs into a full order: unknown and repeated IDs are dropped,
    /// and providers missing from the list (a newer one) follow in default order.
    public static func ordered(_ raw: [String]) -> [ProviderID] {
        var seen = Set<ProviderID>()
        var result = raw.compactMap(ProviderID.init(rawValue:)).filter { seen.insert($0).inserted }
        result += defaultCardOrder.filter { !seen.contains($0) }
        return result
    }

    public var descriptor: ProviderDescriptor {
        switch self {
        case .claude: ClaudeProvider.descriptor
        case .codex: CodexProvider.descriptor
        case .antigravity: AntigravityProvider.descriptor
        case .cursor: CursorProvider.descriptor
        case .openCode: OpenCodeProvider.descriptor
        case .copilot: CopilotProvider.descriptor
        case .grok: GrokProvider.descriptor
        }
    }

    /// Probe names are case-insensitive. Saved preferences keep the exact raw ID.
    public init?(probeName: String) {
        let name = probeName.lowercased()
        guard let id = Self.allCases.first(where: { $0.rawValue.lowercased() == name || $0.descriptor.aliases.contains(name) })
        else { return nil }
        self = id
    }

    public var displayName: String { descriptor.displayName }
    public var signInCommand: String { descriptor.signInCommand }
    public var downloadURL: URL { descriptor.downloadURL }
    public var commandLineSetupURL: URL { descriptor.commandLineSetupURL }
    public var renewalHint: String? { descriptor.renewalHint }
    var monthlyOnly: Bool { descriptor.monthlyOnly }
    public var usagePageURL: URL? { descriptor.usagePageURL }
    public var homePageURL: URL? { descriptor.homePageURL ?? usagePageURL }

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

/// Reading metadata must not start a provider or create another copy of its caches.
public struct ProviderDescriptor: Identifiable, Sendable {
    public let id: ProviderID
    public let displayName: String
    let aliases: [String]
    /// Shown to the user for use in Terminal. Tokenglass never runs this command.
    public let signInCommand: String
    let desktopBundleIDs: [String]
    public let downloadURL: URL
    public let commandLineSetupURL: URL
    public let downloadLinkTitle: String?
    var renewalHint: String?
    var monthlyOnly = false
    var usagePageURL: URL?
    var homePageURL: URL?
    public internal(set) var headerTooltip: String?
    /// The menu bar uses the monochrome mark even when the panel has a colour variant.
    public let logoName: String?
    public let colorLogoName: String?
    public let tint: UInt32?
    public let primaryBar: BarColor
    /// A missing secondary colour uses a translucent primary colour.
    public let secondaryBar: BarColor?
    public let makeProvider: @Sendable () -> any UsageProvider

    public struct BarColor: Sendable {
        public let light: UInt32
        public let dark: UInt32
        public let contrastLight: UInt32
        public let contrastDark: UInt32

        init(_ light: UInt32, dark: UInt32? = nil, contrastLight: UInt32, contrastDark: UInt32) {
            self.light = light
            self.dark = dark ?? light
            self.contrastLight = contrastLight
            self.contrastDark = contrastDark
        }
    }
}
