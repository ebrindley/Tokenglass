import AppKit
import SwiftUI
import TokenglassKit

/// Closes the menu bar panel. StatusItemController supplies it; anywhere else it does nothing.
struct ClosePanel {
    var run: @MainActor () -> Void = {}

    init(_ run: @escaping @MainActor () -> Void = {}) { self.run = run }
}

extension EnvironmentValues {
    @Entry var closePanel = ClosePanel()
    /// True while the card header is hovered or focused, which shows the arrow beside the name.
    @Entry fileprivate var headerLinkActive = false
}

/// Makes the top row of a provider's card open that provider: its usage page or dashboard in the
/// browser, or its desktop app where the vendor shows limits only there. The row stays as it was
/// when the provider has nowhere to go.
struct CardHeaderLink: ViewModifier {
    let provider: ProviderID
    @Environment(\.openURL) private var openURL
    @Environment(\.closePanel) private var closePanel
    // Read when the panel is shown: the app can be installed or removed while Tokenglass runs.
    @State private var appURL: URL?
    @State private var hovering = false
    @FocusState private var focused: Bool

    private var webURL: URL? { provider.homePageURL }
    private var isLink: Bool { webURL != nil }

    func body(content: Content) -> some View {
        Group {
            if webURL != nil || appURL != nil {
                Button(action: open) {
                    content
                        .environment(\.headerLinkActive, hovering || focused)
                        .padding(.horizontal, 5).padding(.vertical, 4)
                        .contentShape(.rect)
                        .onHover { hovering = $0 }
                }
                .buttonStyle(HeaderLinkStyle(active: hovering || focused))
                .focused($focused)
                .focusEffectDisabled()
                .padding(.horizontal, -5).padding(.vertical, -4)
                .help(tooltip)
                .pointerStyle(isLink ? .link : .default)
                .accessibilityAddTraits(isLink ? .isLink : [])
                .accessibilityRemoveTraits(isLink ? .isButton : [])
            } else {
                content
            }
        }
        .onAppear(perform: refresh)
        // The panel's view may stay in its window between openings, so this fires on every opening too.
        .onReceive(NotificationCenter.default.publisher(for: NSPopover.willShowNotification)) { _ in refresh() }
    }

    private func refresh() {
        hovering = false
        if webURL == nil { appURL = DesktopApps.system.appURL(for: provider) }
    }

    private func open() {
        let close = closePanel
        if let webURL {
            // SwiftUI may call this off the main actor. @Sendable keeps the closure from inheriting
            // main-actor isolation, which would stop the app as soon as it ran.
            openURL(webURL) { @Sendable accepted in
                guard accepted else { return }
                Task { @MainActor in close.run() }
            }
        } else if let appURL {
            Task {
                // macOS shows its own alert when the app cannot be opened, so the panel only stays open.
                guard (try? await NSWorkspace.shared.openApplication(at: appURL, configuration: .init())) != nil else { return }
                close.run()
            }
        }
    }

    private var tooltip: String {
        switch provider {
        // Limit resets the user can claim are offered only there; no source Tokenglass reads reports them.
        case .claude: "Open Claude usage and limit resets"
        case .codex: "Open Codex usage page"
        case .cursor: "Open Cursor dashboard"
        case .openCode: "Open OpenCode Console"
        case .antigravity: "Open Antigravity"
        }
    }
}

private struct HeaderLinkStyle: ButtonStyle {
    let active: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : active ? 0.06 : 0)))
    }
}

/// The small arrow that follows the provider name while its row is hovered or focused. It takes no
/// room in the layout, so the row looks the same at rest.
private struct HeaderLinkArrow: ViewModifier {
    @Environment(\.headerLinkActive) private var active

    func body(content: Content) -> some View {
        content.overlay(alignment: .trailing) {
            Image(systemName: "arrow.up.right")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .alignmentGuide(.trailing) { $0[.leading] - 4 }
                .opacity(active ? 1 : 0)
                .accessibilityHidden(true)
        }
    }
}

extension View {
    func headerLinkArrow() -> some View { modifier(HeaderLinkArrow()) }
}
