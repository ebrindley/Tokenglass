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

/// Status colours for the cards.
extension ProviderStatus {
    var color: Color { Color(nsColor: nsColor) }

    var nsColor: NSColor {
        switch self {
        case .ok: .systemGreen
        case .low: .systemOrange
        case .out: .systemRed
        case .signedOut, .needsAccess, .error, .unsupported: .systemYellow
        case .stale, .noData: .systemGray
        }
    }
}

struct ProviderLogo: View {
    let id: ProviderID
    var size: CGFloat = 18

    var body: some View {
        Image(Brand.logoName(id))
            .resizable()
            .renderingMode(.template)
            .scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(Brand.tint(id).map { Color(nsColor: $0) } ?? Color.primary)
            .accessibilityHidden(true)
    }
}
