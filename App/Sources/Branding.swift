import AppKit
import SwiftUI
import TokenglassKit

/// Provider logos (template vectors in the asset catalog) and their colours.
enum Brand {
    static func logoName(_ id: ProviderID) -> String {
        switch id {
        case .claude: "logo-claude"
        case .codex: "logo-openai"
        case .antigravity: "logo-gemini"
        case .cursor: "logo-cursor"
        case .openCode: "logo-opencode"
        }
    }

    /// Nil means "use the label colour" (OpenAI, Cursor and OpenCode marks are monochrome).
    static func tint(_ id: ProviderID) -> NSColor? {
        switch id {
        case .claude: NSColor(srgbRed: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255, alpha: 1)
        case .antigravity: NSColor(srgbRed: 0x44 / 255, green: 0x7E / 255, blue: 0xF2 / 255, alpha: 1)
        case .codex, .cursor, .openCode: nil
        }
    }

    /// A full-colour mark, drawn as is in the panel, for providers whose logo is multicoloured.
    /// The menu bar keeps the one-colour logo.
    static func colorLogoName(_ id: ProviderID) -> String? {
        id == .antigravity ? "logo-gemini-color" : nil
    }

    static func logoImage(_ id: ProviderID) -> NSImage? {
        NSImage(named: logoName(id))
    }

    /// The logo filled with one colour, for AppKit drawing (the menu bar glyph).
    static func logo(_ id: ProviderID, color: NSColor, size: CGFloat) -> NSImage? {
        guard let base = logoImage(id) else { return nil }
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            base.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        return image
    }
}

/// Warning colours, after claude.ai's usage page: amber from 75% used, red from 90%. Each has
/// a light and a dark shade, and deeper or brighter ones for Increase Contrast.
enum StatusPalette {
    static func bar(_ status: ProviderStatus) -> NSColor? {
        switch status {
        case .low: .adaptive(0xFCBE1E, dark: 0xFCBE1E, contrastLight: 0xA86B00, contrastDark: 0xFFD24D)
        case .critical, .out: .adaptive(0xD44E49, dark: 0xE5534D, contrastLight: 0xB3302B, contrastDark: 0xFF6B66)
        default: nil
        }
    }

    /// The bar's earlier, lighter part (such as Fable's share) in a warning state.
    static func lighterBar(_ status: ProviderStatus) -> NSColor? {
        switch status {
        case .low: bar(status)?.withAlphaComponent(0.6)
        case .critical, .out: .adaptive(0xF68D8B, dark: 0xF68D8B, contrastLight: 0xE06A67, contrastDark: 0xFFA8A6)
        default: nil
        }
    }

    static func track(_ status: ProviderStatus) -> NSColor? {
        switch status {
        case .low: .adaptive(0xFCF1D6, dark: 0x412300, contrastLight: 0xF8E2A8, contrastDark: 0x5A3400)
        case .critical, .out: .adaptive(0xFBECEC, dark: 0x462E2D, contrastLight: 0xF6D4D4, contrastDark: 0x5E3634)
        default: nil
        }
    }

    /// Text and the card's warning symbols: amber is darker on a light background, where the bar's amber is hard to read.
    static func text(_ status: ProviderStatus) -> NSColor? {
        switch status {
        case .low: .adaptive(0xA86B00, dark: 0xFCBE1E, contrastLight: 0x855400, contrastDark: 0xFFD45C)
        case .critical, .out: .adaptive(0xB53834, dark: 0xF68D8B, contrastLight: 0x9B2A27, contrastDark: 0xFFA8A6)
        default: nil
        }
    }
}

extension NSColor {
    /// One colour per appearance, resolved when drawn, so the menu bar's own appearance picks it.
    static func adaptive(_ light: UInt32, dark: UInt32, contrastLight: UInt32, contrastDark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
            case .darkAqua: NSColor(hex: dark)
            case .accessibilityHighContrastAqua: NSColor(hex: contrastLight)
            case .accessibilityHighContrastDarkAqua: NSColor(hex: contrastDark)
            default: NSColor(hex: light)
            }
        }
    }
}

struct ProviderLogo: View {
    let id: ProviderID
    var size: CGFloat = 18

    var body: some View {
        if let color = Brand.colorLogoName(id) {
            Image(color)
                .resizable()
                .renderingMode(.original)
                .scaledToFit()
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            Image(Brand.logoName(id))
                .resizable()
                .renderingMode(.template)
                .scaledToFit()
                .frame(width: size, height: size)
                .foregroundStyle(Brand.tint(id).map { Color(nsColor: $0) } ?? Color.primary)
                .accessibilityHidden(true)
        }
    }
}
