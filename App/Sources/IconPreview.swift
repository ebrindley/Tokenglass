import AppKit
import TokenglassKit

/// Developer aid: `Tokenglass --render-icons <dir>` writes PNGs of every menu bar icon state and exits.
enum IconPreview {
    @MainActor
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--render-icons"), flag + 1 < args.count else { return }
        let directory = URL(fileURLWithPath: args[flag + 1])
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date()

        let states: [(String, OverallStatus)] = [
            ("ok", OverallStatus(status: .ok, focus: .codex, lowestRemaining: 0.59, resetsAt: nil, focusRemaining: 0.59)),
            ("low", OverallStatus(status: .low, focus: .claude, lowestRemaining: 0.22, resetsAt: nil, focusRemaining: 0.22)),
            ("critical", OverallStatus(status: .critical, focus: .antigravity, lowestRemaining: 0.08, resetsAt: nil, focusRemaining: 0.08)),
            ("out", OverallStatus(status: .out, focus: .codex, lowestRemaining: 0, resetsAt: now.addingTimeInterval(42 * 60), focusRemaining: 0)),
            ("signedout", OverallStatus(status: .signedOut(command: "claude auth login", expired: false), focus: .claude, lowestRemaining: 0.8, resetsAt: nil)),
        ]
        let bars: [(String, NSAppearance.Name, NSColor)] = [
            ("light", .aqua, NSColor(white: 0.93, alpha: 1)), ("dark", .darkAqua, NSColor(white: 0.17, alpha: 1)),
        ]
        for (name, overall) in states {
            for (mode, appearanceName, background) in bars {
                guard let appearance = NSAppearance(named: appearanceName) else { continue }
                let image = menuBarItem(overall: overall, appearance: appearance, now: now)
                write(image, scale: 6, background: background, to: directory.appendingPathComponent("menu-\(name)-\(mode).png"))
            }
        }

        exit(0)
    }

    /// The status item as the menu bar draws it: the template logo in the bar's text colour, then the title.
    private static func menuBarItem(overall: OverallStatus, appearance: NSAppearance, now: Date) -> NSImage {
        let size = HourglassIcons.glyphSize, height: CGFloat = 18
        let text = HourglassIcons.menuBarText(overall: overall, showPercent: true, now: now).map { " \($0)" } ?? ""
        var ink = NSColor.black, color: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            ink = NSColor.labelColor.usingColorSpace(.sRGB) ?? .black
            color = StatusPalette.text(overall.status)?.usingColorSpace(.sRGB)
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: HourglassIcons.font, .foregroundColor: color ?? ink]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let glyph = HourglassIcons.menuBarGlyph(overall: overall)
        return NSImage(size: NSSize(width: ceil(size + 2 + textSize.width), height: height), flipped: false) { _ in
            let rect = CGRect(x: 1, y: (height - size) / 2, width: size, height: size)
            glyph?.draw(in: rect)
            ink.set()
            rect.fill(using: .sourceAtop)
            (text as NSString).draw(at: CGPoint(x: size + 2, y: (height - textSize.height) / 2), withAttributes: attributes)
            return true
        }
    }

    private static func write(_ image: NSImage, scale: CGFloat, background: NSColor?, to url: URL) {
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        if let background { background.setFill(); NSRect(origin: .zero, size: size).fill() }
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
