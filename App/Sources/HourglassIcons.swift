import AppKit
import TokenglassKit

/// Draws the menu bar image.
enum HourglassIcons {
    /// The logo of the provider closest to its limit, and how much of that limit is used.
    /// Monochrome (template) while all is well, so it matches the menu bar; orange when low and
    /// red when out, with the time until reset instead of a percent.
    static func menuBarImage(overall: OverallStatus, showPercent: Bool, now: Date) -> NSImage {
        let height: CGFloat = 18
        let glyphSize: CGFloat = 15
        let color: NSColor = switch overall.status {
        case .low: .systemOrange
        case .out: .systemRed
        default: .black
        }

        var text: String?
        switch overall.status {
        case .out:
            text = overall.resetsAt.map { DurationText.compact(until: $0, now: now) }
        case .signedOut, .needsAccess, .error, .unsupported:
            text = "!"
        default:
            if showPercent, let remaining = overall.focusRemaining { text = "\(Int(((1 - remaining) * 100).rounded()))%" }
        }

        let glyph: NSImage? = overall.focus.flatMap { Brand.logo($0, color: color, size: glyphSize) }
            ?? NSImage(systemSymbolName: "hourglass", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium).applying(.init(paletteColors: [color])))
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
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
