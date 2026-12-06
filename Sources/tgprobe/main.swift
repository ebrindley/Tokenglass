import Foundation
import TokenglassKit

// Developer probe: fetch one provider without Keychain prompts and print the reading.
// Usage: swift run tgprobe codex|claude|antigravity|cursor
let name = CommandLine.arguments.dropFirst().first ?? "codex"
let provider: any UsageProvider = switch name {
case "claude": ClaudeProvider()
case "antigravity", "agy": AntigravityProvider()
case "cursor": CursorProvider()
default: CodexProvider()
}
print("available:", provider.isAvailable())
do throws(ProviderError) {
    let reading = try await provider.fetch(interactive: false)
    print("plan:", reading.planName ?? "-", "blocked:", reading.blocked)
    for window in reading.windows {
        let left = window.remaining.map { "\(Int(($0 * 100).rounded()))% left" } ?? "?"
        let reset = window.note ?? window.resetsAt.map { "resets " + DurationText.reset($0, now: Date()) } ?? "-"
        print(" ", window.label, left, reset, window.limitReached ? "LIMIT" : "", "[\(window.display)]")
        for line in window.detail { print("     ", line) }
    }
    for note in reading.notes { print(" ", note) }
} catch {
    print("error:", error.message)
}
