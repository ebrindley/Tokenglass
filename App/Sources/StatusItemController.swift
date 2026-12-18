import AppKit
import SwiftUI
import TokenglassKit

/// The menu bar hourglass and its popover.
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let engine: UsageEngine
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var timer: Timer?
    private struct Display: Equatable {
        let provider: ProviderID?
        let status: ProviderStatus
        let title: String
        let stale: Bool
    }
    private var lastDisplay: Display?

    init(engine: UsageEngine) {
        self.engine = engine
        super.init()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: UsagePanel(engine: engine)
            .environment(\.closePanel, ClosePanel { [weak self] in self?.popover.performClose(nil) }))
        if let button = item.button {
            button.target = self
            button.action = #selector(toggle)
            button.setAccessibilityLabel("Tokenglass")
        }
        track()
        // Countdown text and staleness change with time, not only with new readings.
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.render() }
        }
        timer?.tolerance = 5
    }

    // The popover keeps its opening and closing animation, but while it is open a new height
    // (a reading arrives, More opens) applies at once instead of sliding.
    func popoverDidShow(_ notification: Notification) { popover.animates = false }
    func popoverDidClose(_ notification: Notification) { popover.animates = true }

    @objc private func toggle() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            show()
        }
    }

    func show() {
        guard let button = item.button, !popover.isShown else { return }
        engine.refreshAll(reason: .menuOpened)
        render()
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func track() {
        withObservationTracking {
            render()
        } onChange: { [weak self] in
            Task { @MainActor in self?.track() }
        }
    }

    /// Settings such as the percent text change the image without any new reading.
    func refreshImage() { render() }

    private func render() {
        let now = Date()
        let overall = engine.overall
        let showPercent = UserDefaults.standard.object(forKey: Prefs.showPercent) as? Bool ?? true
        let text = HourglassIcons.menuBarText(overall: overall, showPercent: showPercent, now: now)
        let display = Display(provider: overall.focus, status: overall.status, title: text ?? "", stale: overall.focusStale)
        guard display != lastDisplay, let button = item.button else { return }
        lastDisplay = display
        button.setAccessibilityLabel(HourglassIcons.accessibilityLabel(overall: overall, text: text))
        button.image = HourglassIcons.menuBarGlyph(overall: overall)
        button.imagePosition = .imageLeading
        button.font = HourglassIcons.font
        // A leading space sets the text off from the logo.
        let title = text.map { " \($0)" } ?? ""
        // Amber when low, red when nearly out or out; dimmed when the number is an old reading;
        // otherwise the plain title, which the menu bar draws in its own text colour.
        if let color = StatusPalette.text(overall.status) ?? (overall.focusStale ? .secondaryLabelColor : nil) {
            button.attributedTitle = NSAttributedString(string: title, attributes: [.font: HourglassIcons.font, .foregroundColor: color])
        } else {
            button.title = title
        }
    }
}
