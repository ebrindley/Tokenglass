import AppKit
import TokenglassKit

/// The menu bar item: the logo of the provider closest to its limit, and how much of it is used.
enum HourglassIcons {
    static let glyphSize: CGFloat = 15
    static var font: NSFont { .monospacedDigitSystemFont(ofSize: 13, weight: .medium) }

    /// One-colour (template) logo for every provider and state, so the menu bar draws it black or
    /// white; only the text carries the warning colour.
    static func menuBarGlyph(overall: OverallStatus) -> NSImage? {
        let glyph = overall.focus.flatMap { Brand.logo($0, color: .black, size: glyphSize) }
            ?? NSImage(systemSymbolName: "hourglass", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        glyph?.isTemplate = true
        return glyph
    }

    static func menuBarText(overall: OverallStatus, showPercent: Bool, now: Date) -> String? {
        switch overall.status {
        case .out:
            overall.resetsAt.map { DurationText.compact(until: $0, now: now) }
        case .signedOut, .needsAccess, .error, .unsupported:
            "!"
        default:
            showPercent ? overall.focusRemaining.map { "\(Int(((1 - $0) * 100).rounded()))%" } : nil
        }
    }
}
