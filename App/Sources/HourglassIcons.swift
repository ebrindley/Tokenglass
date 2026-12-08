import AppKit
import TokenglassKit

/// Draws the menu bar image.
enum HourglassIcons {
    static let glyphSize: CGFloat = 15
    static var font: NSFont { .monospacedDigitSystemFont(ofSize: 13, weight: .medium) }

    /// The full-colour logo, when the focus provider has one and no warning colour applies.
    /// It cannot be a template image, so the caller shows `menuBarText` as the button title,
    /// which the menu bar colours for its appearance.
    static func menuBarColorGlyph(overall: OverallStatus) -> NSImage? {
        switch overall.status {
        case .low, .out: nil
        default: overall.focus.flatMap { Brand.colorLogo($0, size: glyphSize) }
        }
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

    /// The logo of the provider closest to its limit, and how much of that limit is used.
    /// Monochrome (template) while all is well, so it matches the menu bar; orange when low and
    /// red when out, with the time until reset instead of a percent.
    static func menuBarImage(overall: OverallStatus, showPercent: Bool, now: Date) -> NSImage {
        let height: CGFloat = 18
        let color: NSColor = switch overall.status {
        case .low: .systemOrange
        case .out: .systemRed
        default: .black
        }

        let text = menuBarText(overall: overall, showPercent: showPercent, now: now)

        let glyph: NSImage? = overall.focus.flatMap { Brand.logo($0, color: color, size: glyphSize) }
            ?? NSImage(systemSymbolName: "hourglass", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium).applying(.init(paletteColors: [color])))
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let textSize = text.map { ($0 as NSString).size(withAttributes: attributes) } ?? .zero
        let width = glyphSize + 2 + (text == nil ? 0 : textSize.width + 4)

        let image = NSImage(size: NSSize(width: ceil(width), height: height), flipped: true) { _ in
            glyph?.drawUpright(in: CGRect(x: 1, y: (height - glyphSize) / 2, width: glyphSize, height: glyphSize))
            if let text {
                (text as NSString).draw(at: CGPoint(x: glyphSize + 5, y: (height - textSize.height) / 2), withAttributes: attributes)
            }
            return true
        }
        image.isTemplate = color == .black
        return image
    }
}

extension NSImage {
    /// Draws correctly inside the flipped drawing handlers used above.
    func drawUpright(in rect: CGRect) {
        draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}
