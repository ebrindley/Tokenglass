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

    /// A warning keeps some text even with the percent hidden or no reset time known: the logo
    /// never changes colour, so the text is the only place the menu bar shows it.
    static func menuBarText(overall: OverallStatus, showPercent: Bool, now: Date) -> String? {
        let percent = showPercent ? overall.focusRemaining.map { "\(Int(((1 - $0) * 100).rounded()))%" } : nil
        let warning = "\u{26A0}\u{FE0E}"
        return switch overall.status {
        case .out: showPercent ? overall.resetsAt.map { DurationText.compact(until: $0, now: now) } ?? warning : warning
        case .stale: "?"
        case .low, .critical: percent ?? warning
        case .signedOut, .needsAccess, .error, .unsupported: "!"
        default: percent
        }
    }

    static func accessibilityLabel(overall: OverallStatus, text: String?) -> String {
        let label = ["Tokenglass", overall.focus?.displayName].compactMap { $0 }.joined(separator: ", ")
        let state: String? = switch overall.status {
        case .out: "Limit reached"
        case .low: "Running low"
        case .critical: "Nearly out"
        case .stale: "Reading is old"
        case .noData: "Waiting for usage"
        case .signedOut: "Not signed in"
        case .needsAccess: "Allow access"
        case .error, .unsupported: "Usage unavailable"
        case .ok: nil
        }
        let number = text.flatMap { $0.first?.isNumber == true ? $0 : nil }
        let old = overall.focusStale ? "Reading is old" : nil
        return [label, state, old, number].compactMap { $0 }.joined(separator: ", ")
    }
}
