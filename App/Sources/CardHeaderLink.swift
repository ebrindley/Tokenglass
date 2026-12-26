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
}

/// Makes the top row of a provider's card open that provider: its usage page or dashboard in the
/// browser, or its desktop app where the vendor shows limits only there. Passes whether the row is
/// hovered or focused to the content so the arrow shows beside the name. The row stays as it was
/// when the provider has nowhere to go.
struct CardHeaderLink<Content: View>: View {
    let provider: ProviderID
    @ViewBuilder let content: (_ active: Bool) -> Content
    @Environment(\.openURL) private var openURL
    @Environment(\.closePanel) private var closePanel
    // Read when the panel is shown: the app can be installed or removed while Tokenglass runs.
    @State private var appURL: URL?
    @State private var hovering = false
    @FocusState private var focused: Bool

    private var webURL: URL? { provider.homePageURL }
    private var isLink: Bool { webURL != nil }

    var body: some View {
        let active = hovering || focused
        Group {
            if webURL != nil || appURL != nil {
                Button(action: open) {
                    content(active)
                        .padding(.horizontal, 5).padding(.vertical, 4)
                        .contentShape(.rect)
                        .background(
                            HoverTracker { inside in
                                if hovering != inside { hovering = inside }
                            }
                            .accessibilityHidden(true)
                        )
                }
                .buttonStyle(HeaderLinkStyle(active: active))
                .focused($focused)
                .focusEffectDisabled()
                .padding(.horizontal, -5).padding(.vertical, -4)
                .help(tooltip)
                .pointerStyle(.link)
                .accessibilityAddTraits(isLink ? .isLink : [])
                .accessibilityRemoveTraits(isLink ? .isButton : [])
            } else {
                content(false)
            }
        }
        .onAppear(perform: refresh)
        // The panel's view may stay in its window between openings, so this fires on every opening too.
        .onReceive(NotificationCenter.default.publisher(for: NSPopover.willShowNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSPopover.didCloseNotification)) { _ in hovering = false }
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

/// Tracks pointer entry and exit with AppKit directly; SwiftUI's `.onHover` can miss events
/// inside a button within a masked scroll view in a reused popover.
private struct HoverTracker: NSViewRepresentable {
    var onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView(onChange: onChange) }
    func updateNSView(_ view: TrackingView, context: Context) { view.onChange = onChange }

    final class TrackingView: NSView {
        var onChange: @MainActor (Bool) -> Void

        init(onChange: @escaping @MainActor (Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            // macOS 14+ defaults clipsToBounds to false, which would let visibleRect expand past
            // this view's bounds into the enclosing scroll clip view.
            clipsToBounds = true
            addTrackingArea(NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            ))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                Task { @MainActor [weak self] in self?.onChange(false) }
            }
        }

        override func mouseEntered(with event: NSEvent) { onChange(true) }
        override func mouseExited(with event: NSEvent) { onChange(false) }
    }
}

extension View {
    /// The small arrow that follows the provider name while its row is hovered or focused. It
    /// takes no room in the layout, so the row looks the same at rest.
    func headerLinkArrow(visible: Bool) -> some View {
        overlay(alignment: .trailing) {
            Image(systemName: "arrow.up.right")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .alignmentGuide(.trailing) { $0[.leading] - 4 }
                .opacity(visible ? 1 : 0)
                .accessibilityHidden(true)
        }
    }
}
