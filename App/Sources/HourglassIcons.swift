import AppKit
import TokenglassKit

/// Draws the menu bar image and the app icon artwork.
enum HourglassIcons {
    // MARK: Shape

    /// Glass outline in `rect` (flipped coordinates, y grows downward).
    static func glassPath(in rect: CGRect) -> NSBezierPath {
        let left = rect.minX, right = rect.maxX, top = rect.minY, bottom = rect.maxY
        let midX = rect.midX, midY = rect.midY
        let neck = rect.width * 0.09
        let path = NSBezierPath()
        path.move(to: CGPoint(x: left, y: top))
        path.curve(to: CGPoint(x: midX - neck, y: midY),
                   controlPoint1: CGPoint(x: left, y: top + rect.height * 0.30),
                   controlPoint2: CGPoint(x: midX - neck, y: midY - rect.height * 0.12))
        path.curve(to: CGPoint(x: left, y: bottom),
                   controlPoint1: CGPoint(x: midX - neck, y: midY + rect.height * 0.12),
                   controlPoint2: CGPoint(x: left, y: bottom - rect.height * 0.30))
        path.line(to: CGPoint(x: right, y: bottom))
        path.curve(to: CGPoint(x: midX + neck, y: midY),
                   controlPoint1: CGPoint(x: right, y: bottom - rect.height * 0.30),
                   controlPoint2: CGPoint(x: midX + neck, y: midY + rect.height * 0.12))
        path.curve(to: CGPoint(x: right, y: top),
                   controlPoint1: CGPoint(x: midX + neck, y: midY - rect.height * 0.12),
                   controlPoint2: CGPoint(x: right, y: top + rect.height * 0.30))
        path.close()
        return path
    }

    /// Sand: `fraction` of the top bulb still full, the rest piled at the bottom.
    static func drawSand(in rect: CGRect, glass: NSBezierPath, fraction: Double, color: NSColor, falling: Bool) {
        let f = CGFloat(min(max(fraction, 0), 1))
        NSGraphicsContext.saveGraphicsState()
        glass.addClip()
        color.setFill()
        let half = rect.height / 2
        // Top bulb: sand sits at the bottom of the top half, against the neck.
        let topHeight = half * f * 0.92
        CGRect(x: rect.minX, y: rect.midY - topHeight, width: rect.width, height: topHeight).fill()
        // Bottom pile.
        let pileHeight = half * (1 - f) * 0.92
        if pileHeight > 0.5 {
            CGRect(x: rect.minX, y: rect.maxY - pileHeight, width: rect.width, height: pileHeight).fill()
        }
        // Stream through the neck while sand is still running.
        if falling, f > 0.02, f < 0.999 {
            let stream = max(rect.width * 0.05, 0.8)
            CGRect(x: rect.midX - stream / 2, y: rect.midY - 1, width: stream, height: rect.maxY - pileHeight - rect.midY + 1).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: Menu bar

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

    // MARK: App icon

    static let gold = NSColor(srgbRed: 0.93, green: 0.74, blue: 0.38, alpha: 1)

    /// Finder's icon: a part-full gold hourglass.
    static func appIconImage() -> NSImage {
        hourglassTile(fraction: 0.62, sand: gold)
    }

    /// 512 pt tile, flipped coordinates.
    static func hourglassTile(fraction: Double, sand: NSColor) -> NSImage {
        let size: CGFloat = 512
        return NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
            let canvas = CGRect(x: 0, y: 0, width: size, height: size).insetBy(dx: 46, dy: 46)
            let background = NSBezierPath(roundedRect: canvas, xRadius: canvas.width * 0.225, yRadius: canvas.width * 0.225)
            NSGradient(starting: NSColor(srgbRed: 0.16, green: 0.18, blue: 0.25, alpha: 1),
                       ending: NSColor(srgbRed: 0.08, green: 0.09, blue: 0.13, alpha: 1))?
                .draw(in: background, angle: 90)

            let glassRect = CGRect(x: canvas.midX - 104, y: canvas.midY - 136, width: 208, height: 272)
            let glass = glassPath(in: glassRect)
            NSColor(white: 1, alpha: 0.06).setFill()
            glass.fill()
            drawSand(in: glassRect, glass: glass, fraction: fraction, color: sand, falling: false)
            NSColor(white: 1, alpha: 0.8).setStroke()
            glass.lineWidth = 10
            glass.stroke()
            gold.setFill()
            for y in [glassRect.minY - 20, glassRect.maxY + 4] {
                NSBezierPath(roundedRect: CGRect(x: glassRect.minX - 24, y: y, width: glassRect.width + 48, height: 18),
                             xRadius: 9, yRadius: 9).fill()
            }

            return true
        }
    }
}

extension NSImage {
    /// Draws correctly inside the flipped drawing handlers used above.
    func drawUpright(in rect: CGRect) {
        draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}
