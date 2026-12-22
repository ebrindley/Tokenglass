import Foundation
import TokenglassKit

// Developer probe: fetch one provider without Keychain prompts and print the reading.
// "installed" means the command-line tool Tokenglass reads through is found.
// Usage: swift run tgprobe codex|claude|antigravity|cursor|opencode
let name = CommandLine.arguments.dropFirst().first ?? "codex"
let provider: any UsageProvider = switch name {
case "claude": ClaudeProvider()
case "antigravity", "agy": AntigravityProvider()
case "cursor": CursorProvider()
case "opencode": OpenCodeProvider()
default: CodexProvider()
}
print("installed:", provider.isAvailable(), "desktop app:", provider.hasDesktopApp())
guard provider.isAvailable() else {
    print("not installed:", (provider.hasDesktopApp() ? provider.id.commandLineSetupURL : provider.id.downloadURL).absoluteString)
    exit(0)
}
do throws(ProviderError) {
    let reading = try await provider.fetch(interactive: false)
    print("plan:", reading.planName ?? "-", "blocked:", reading.blocked)
    for window in reading.windows {
        let left = window.remaining.map { "\(Int(((1 - $0) * 100).rounded()))% used" } ?? "?"
        let reset = window.note ?? window.resetsAt.map { "resets " + DurationText.reset($0, now: Date()) } ?? "-"
        print(" ", window.label, left, reset, window.limitReached ? "LIMIT" : "", "[\(window.display)]")
        for line in window.detail { print("     ", line) }
    }
    for line in reading.lines + reading.notes { print(" ", line) }
} catch {
    if case .signedOut(_, expired: true) = error, let hint = provider.id.renewalHint {
        print("error:", hint)
    } else {
        print("error:", error.message)
    }
}
