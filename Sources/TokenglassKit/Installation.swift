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
        return urls?.first { DesktopApps.isInApplications($0, home: home) } ?? urls?.first
    }

    /// LaunchServices also lists apps that were never opened, such as one inside a download or
    /// a mounted disk image, and Tokenglass runs the bundled CLI without asking. Only an app the
    /// user installed in an Applications folder is trusted with that.
    static func isInApplications(_ app: URL, home: URL) -> Bool {
        let parent = app.resolvingSymlinksInPath().deletingLastPathComponent().path
        return [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
            .contains { $0.resolvingSymlinksInPath().path == parent }
    }

    public static let none = DesktopApps { _ in nil }

    public func url(bundleID: String) -> URL? { lookup(bundleID) }

    /// The first installed app among the provider's bundle IDs, which are listed in order of preference.
    public func appURL(for provider: ProviderID) -> URL? {
        provider.descriptor.desktopBundleIDs.lazy.compactMap { lookup($0) }.first
    }

    public func isPresent(_ provider: ProviderID) -> Bool {
        provider.descriptor.desktopBundleIDs.contains { lookup($0) != nil }
    }
}

/// Finds the command-line tools Tokenglass reads through. GUI apps do not inherit the shell
/// PATH, so only the usual install places are searched.
enum CommandLineTool {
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

    /// Inherited keys or endpoint overrides could select a different account from the CLI's saved sign-in.
    static func loginEnvironment(home: URL, base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR", "SHELL"] {
            if let value = base[key], !value.isEmpty { environment[key] = value }
        }
        if environment["HOME"] == nil { environment["HOME"] = home.path }
        environment["PATH"] = (searchDirectories(home: home).map(\.path) + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
            .joined(separator: ":")
        return environment
    }

    static func find(_ name: String, home: URL) -> URL? {
        findAll(name, home: home).first
    }

    /// Every match in search order, for names more than one product installs.
    static func findAll(_ name: String, home: URL) -> [URL] {
        searchDirectories(home: home)
            .map { $0.appendingPathComponent(name) }
            .filter { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
