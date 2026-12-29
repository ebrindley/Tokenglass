import Foundation
import Testing
@testable import TokenglassKit

/// A throwaway home directory. Detection also searches /opt/homebrew/bin and /usr/local/bin,
/// so "not found" assertions only cover what the temp home holds.
private func makeHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("tokenglass-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
    return home
}

@discardableResult
private func install(_ relative: String, in root: URL, executable: Bool = true) throws -> URL {
    let url = root.appendingPathComponent(relative)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\n".utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
    return url
}

/// The temporary home must win even on a Mac with the real tool installed system-wide.
func usageToolHome(_ tool: String, script: String) throws -> URL {
    let home = try makeHome()
    let url = try install(".npm-global/bin/\(tool)", in: home)
    try Data(("#!/bin/sh\nset -eu\n" + script + "\n").utf8).write(to: url)
    return home
}

private func apps(_ table: [String: URL]) -> DesktopApps { DesktopApps { table[$0] } }

private func insideHome(_ url: URL?, _ home: URL) -> Bool { url?.path.hasPrefix(home.path) == true }

@Suite struct InstallationTests {
    @Test func claudeNeedsTheCommandNotTheProfileFile() throws {
        let home = try makeHome()
        try Data("{}".utf8).write(to: home.appendingPathComponent(".claude.json"))
        #expect(!insideHome(CommandLineTool.find("claude", home: home), home))
        try install(".local/bin/claude", in: home)
        #expect(ClaudeProvider(home: home, apps: .none).isAvailable())
    }

    @Test func claudeIgnoresANonExecutableFile() throws {
        let home = try makeHome()
        try install(".local/bin/claude", in: home, executable: false)
        #expect(!insideHome(CommandLineTool.find("claude", home: home), home))
    }

    @Test func antigravityNeedsAgy() throws {
        let home = try makeHome()
        #expect(!insideHome(AntigravityProvider(home: home, apps: .none).executable(), home))
        try install(".local/bin/agy", in: home)
        #expect(AntigravityProvider(home: home, apps: .none).isAvailable())
    }

    @Test func cursorAcceptsCursorAgentOrItsAgentAlias() throws {
        let home = try makeHome()
        #expect(!insideHome(CursorProvider(home: home, apps: .none).executable(), home))

        let real = try install(".local/share/cursor-agent/versions/1/cursor-agent", in: home)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".local/bin/agent"), withDestinationURL: real)
        #expect(CursorProvider(home: home, apps: .none).executable()?.lastPathComponent == "agent")

        try install(".local/bin/cursor-agent", in: home)
        #expect(CursorProvider(home: home, apps: .none).executable()?.lastPathComponent == "cursor-agent")
    }

    @Test func cursorFindsItsAgentBehindAnotherProductsAgent() throws {
        let home = try makeHome()
        try install(".npm-global/bin/agent", in: home)
        let real = try install(".local/share/cursor-agent/versions/1/cursor-agent", in: home)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".local/bin/agent"), withDestinationURL: real)
        #expect(CursorProvider(home: home, apps: .none).executable()?.deletingLastPathComponent().lastPathComponent == "bin")
        #expect(CursorProvider(home: home, apps: .none).executable()?.resolvingSymlinksInPath().path.contains("cursor-agent") == true)
    }

    @Test func cursorRejectsAnAgentThatIsAnotherTool() throws {
        let home = try makeHome()
        try install(".local/bin/agent", in: home)
        #expect(!insideHome(CursorProvider(home: home, apps: .none).executable(), home))
    }

    @Test(arguments: ["grok", "agent-host-2.0.25-macos-aarch64"])
    func migratedLauncherDoesNotRunAsCursor(target: String) throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent(".npm-global/bin")
        let grok = try install(".grok/downloads/\(target)", in: home)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["grok", "cursor-agent", "agent"] {
            try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent(name), withDestinationURL: grok)
        }
        let legacy = CursorProvider(home: home, apps: .none).executable()
        #expect(legacy?.resolvingSymlinksInPath().path != grok.resolvingSymlinksInPath().path)
        #expect(GrokProvider(home: home).isAvailable())
    }

    @Test func cursorAppAloneIsNotInstalled() throws {
        let home = try makeHome()
        let app = try install("Cursor.app/Contents/MacOS/Cursor", in: home).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let provider = CursorProvider(home: home, apps: apps(["com.todesktop.230313mzl4w4u92": app]))
        #expect(!insideHome(provider.executable(), home))
        #expect(provider.hasDesktopApp())
    }

    @Test func desktopAppPresenceUsesEachVendorsBundleIDs() throws {
        let somewhere = URL(fileURLWithPath: "/tmp/x.app")
        #expect(apps(["com.anthropic.claudefordesktop": somewhere]).isPresent(.claude))
        #expect(apps(["com.google.antigravity-ide": somewhere]).isPresent(.antigravity))
        #expect(apps(["com.google.antigravity": somewhere]).isPresent(.antigravity))
        #expect(apps(["com.todesktop.230313mzl4w4u92": somewhere]).isPresent(.cursor))
        #expect(!apps(["com.openai.chat": somewhere]).isPresent(.codex), "the ChatGPT app is not Codex")
        #expect(!DesktopApps.none.isPresent(.claude))
    }

    @Test func antigravityOpensItsOwnAppBeforeTheIDE() {
        let app = URL(fileURLWithPath: "/tmp/Antigravity.app"), ide = URL(fileURLWithPath: "/tmp/Antigravity IDE.app")
        #expect(apps(["com.google.antigravity": app, "com.google.antigravity-ide": ide]).appURL(for: .antigravity) == app)
        #expect(apps(["com.google.antigravity-ide": ide]).appURL(for: .antigravity) == ide)
        #expect(DesktopApps.none.appURL(for: .antigravity) == nil)
    }
}

@Suite struct CodexInstallationTests {
    /// With a real codex in a system directory the app is never consulted.
    static let systemHasCodex = CodexLocator.executable(home: URL(fileURLWithPath: "/nonexistent")) != nil

    @Test(.enabled(if: !CodexInstallationTests.systemHasCodex))
    func desktopAppProvidesItsBundledCLI() throws {
        let home = try makeHome()
        let app = home.appendingPathComponent("Applications/Codex.app")
        let bundled = try install("Applications/Codex.app/Contents/Resources/codex-cli/bin/codex", in: home)
        let launch = try #require(CodexLocator.executable(home: home, apps: apps(["com.openai.codex": app])))
        #expect(launch.url.path == bundled.path)
        let provider = CodexProvider(home: home, apps: apps(["com.openai.codex": app]))
        #expect(provider.isAvailable())
        #expect(provider.hasDesktopApp())
    }

    @Test(.enabled(if: !CodexInstallationTests.systemHasCodex))
    func appWithoutABundledCLIIsNotInstalled() throws {
        let home = try makeHome()
        let app = home.appendingPathComponent("Applications/Codex.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        #expect(CodexLocator.executable(home: home, apps: apps(["com.openai.codex": app])) == nil)
        #expect(CodexProvider(home: home, apps: apps(["com.openai.codex": app])).hasDesktopApp())
    }

    @Test(.enabled(if: !CodexInstallationTests.systemHasCodex))
    func appOutsideApplicationsIsNotRun() throws {
        let home = try makeHome()
        let app = home.appendingPathComponent("Downloads/Codex.app")
        try install("Downloads/Codex.app/Contents/Resources/codex-cli/bin/codex", in: home)
        #expect(CodexLocator.executable(home: home, apps: apps(["com.openai.codex": app])) == nil)
    }

    @Test(.enabled(if: !CodexInstallationTests.systemHasCodex))
    func chatGPTAppIsNeverCodex() throws {
        let home = try makeHome()
        let app = home.appendingPathComponent("Applications/ChatGPT.app")
        try install("Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex", in: home)
        #expect(CodexLocator.executable(home: home, apps: apps(["com.openai.chat": app])) == nil)
    }

    @Test(.enabled(if: !CodexInstallationTests.systemHasCodex))
    func aCLIOnDiskWinsOverTheApp() throws {
        let home = try makeHome()
        let onDisk = try install(".local/bin/codex", in: home)
        let app = home.appendingPathComponent("Applications/Codex.app")
        try install("Applications/Codex.app/Contents/Resources/codex-cli/bin/codex", in: home)
        let launch = try #require(CodexLocator.executable(home: home, apps: apps(["com.openai.codex": app])))
        #expect(launch.url.path == onDisk.path)
    }
}
