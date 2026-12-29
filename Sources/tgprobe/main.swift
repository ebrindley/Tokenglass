import Foundation
import TokenglassKit

// Developer probe: fetch one provider without Keychain prompts and print the reading.
// "installed" means the command-line tool Tokenglass reads through is found.
let name = CommandLine.arguments.dropFirst().first ?? "codex"
guard let id = ProviderID(probeName: name) else {
    let names = ProviderID.allCases.map { $0.rawValue.lowercased() }.joined(separator: ", ")
    FileHandle.standardError.write(Data("Unknown provider. Choose one of \(names).\n".utf8))
    exit(64)
}
let provider = id.descriptor.makeProvider()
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
