import CoreServices
import Foundation

/// Finds desktop apps by bundle ID. Injected so tests do not depend on what is installed here.
public struct DesktopApps: Sendable {
    let lookup: @Sendable (String) -> URL?

    public init(lookup: @escaping @Sendable (String) -> URL?) {
        self.lookup = lookup
    }

    /// Asks LaunchServices, which finds an app wherever it lives, not only in /Applications.
    /// A copy in an Applications folder comes first, so a stray one elsewhere cannot hide it.
    public static let system = DesktopApps { bundleID in
        let urls = LSCopyApplicationURLsForBundleIdentifier(bundleID as CFString, nil)?.takeRetainedValue() as? [URL]
        let home = FileManager.default.homeDirectoryForCurrentUser
        return urls?.first { CodexLocator.isInApplications($0, home: home) } ?? urls?.first
    }

    public static let none = DesktopApps { _ in nil }

    public func url(bundleID: String) -> URL? { lookup(bundleID) }

    /// The first installed app among the provider's bundle IDs, which are listed in order of preference.
    public func appURL(for provider: ProviderID) -> URL? {
        provider.desktopBundleIDs.lazy.compactMap { lookup($0) }.first
    }

    public func isPresent(_ provider: ProviderID) -> Bool {
        provider.desktopBundleIDs.contains { lookup($0) != nil }
    }
}

/// Finds the command-line tools Tokenglass reads through. GUI apps do not inherit the shell
/// PATH, so only the usual install places are searched.
enum CommandLineTool {
    static func find(_ name: String, home: URL) -> URL? {
        findAll(name, home: home).first
    }

    /// Every match in search order, for names more than one product installs.
    static func findAll(_ name: String, home: URL) -> [URL] {
        CodexLocator.searchDirectories(home: home)
            .map { $0.appendingPathComponent(name) }
            .filter { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
