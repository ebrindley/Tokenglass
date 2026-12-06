import AppKit
import TokenglassKit

/// Developer aid: `Tokenglass --render-icons <dir>` writes PNGs of every icon state and exits.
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
            ("low", OverallStatus(status: .low, focus: .claude, lowestRemaining: 0.12, resetsAt: nil, focusRemaining: 0.12)),
            ("out", OverallStatus(status: .out, focus: .codex, lowestRemaining: 0, resetsAt: now.addingTimeInterval(42 * 60), focusRemaining: 0)),
            ("signedout", OverallStatus(status: .signedOut(command: "claude auth login", expired: false), focus: .claude, lowestRemaining: 0.8, resetsAt: nil)),
        ]
        for (name, overall) in states {
            let image = HourglassIcons.menuBarImage(overall: overall, showPercent: true, now: now)
            write(image, scale: 6, background: NSColor(white: 0.93, alpha: 1), to: directory.appendingPathComponent("menu-\(name).png"))
        }

        // App icon set: icon_<points>x<points>[@2x].png, drawn from the 512 pt artwork.
        let appIcon = HourglassIcons.appIconImage()
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let suffix = scale == 2 ? "@2x" : ""
                write(appIcon, scale: CGFloat(points * scale) / 512, background: nil,
                      to: directory.appendingPathComponent("icon_\(points)x\(points)\(suffix).png"))
            }
        }
        exit(0)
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
