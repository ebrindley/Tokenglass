import AppKit
import SwiftUI
import TokenglassKit

/// The menu content: header, one card per provider, footer.
struct UsagePanel: View {
    let engine: UsageEngine
    @State private var cardsHeight: CGFloat = 0
    @State private var moreBelow = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { timeline in
            VStack(alignment: .leading, spacing: 10) {
                Header(engine: engine, now: timeline.date)
                if engine.installed.isEmpty {
                    NothingInstalled(engine: engine)
                } else if engine.visible.isEmpty {
                    VStack(spacing: 8) {
                        Text("All providers are hidden").foregroundStyle(.secondary)
                        SettingsButton()
                    }
                    .frame(maxWidth: .infinity, minHeight: 60)
                } else {
                    // The cards scroll when they are taller than the screen leaves room for. The
                    // scroll bar stays hidden even with a mouse (whose wide bar crowded the cards);
                    // a fade at the bottom shows there is more below.
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(engine.cards, id: \.provider) { snapshot in
                                ProviderCard(engine: engine, snapshot: snapshot, now: timeline.date)
                            }
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardsHeight = $0 }
                    }
                    .scrollIndicators(.never)
                    .scrollBounceBehavior(.basedOnSize)
                    .onScrollGeometryChange(for: Bool.self) { geometry in
                        geometry.contentOffset.y + geometry.containerSize.height < geometry.contentSize.height - 2
                    } action: { _, below in
                        moreBelow = below
                    }
                    .mask {
                        VStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(colors: [.black, moreBelow ? .clear : .black], startPoint: .top, endPoint: .bottom)
                                .frame(height: 28)
                        }
                    }
                    .frame(height: min(cardsHeight, maxCardsHeight))
                    // The panel takes its new height at once rather than sliding to it.
                    .transaction { $0.animation = nil }
                }
                Divider()
                UpdateLine()
                HStack {
                    if engine.installed.isEmpty || !engine.visible.isEmpty { SettingsButton() }
                    Spacer()
                    Button("Quit") { NSApp.terminate(nil) }
                        .keyboardShortcut("q")
                }
                .font(.callout)
            }
            .padding(14)
            .frame(width: 360)
        }
    }
}

extension UsagePanel {
    /// The screen's height less the menu bar, the panel's header and footer, and some margin.
    var maxCardsHeight: CGFloat {
        max((NSScreen.main?.visibleFrame.height ?? 800) - 180, 200)
    }
}

/// "Update available" when automatic installs are off, and any install problem.
private struct UpdateLine: View {
    private var updates = AppUpdates.shared

    var body: some View {
        if updates.state == .installing {
            Label("Installing version \(updates.available ?? "")…", systemImage: "arrow.down.circle")
                .font(.callout).foregroundStyle(.secondary)
        } else if let version = updates.available {
            HStack {
                Label("Update available: \(version)", systemImage: "arrow.down.circle")
                Spacer()
                Button("Install") { Task { await updates.install() } }
                    .disabled(updates.state == .checking)
            }
            .font(.callout)
        }
        if case .failed(let message) = updates.state {
            Text(message).font(.subheadline).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Nothing Tokenglass can read is installed: one row per provider with where to get it.
/// A provider whose desktop app is already here is pointed at its command-line tool instead.
private struct NothingInstalled: View {
    let engine: UsageEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("No supported AI tools found").font(.subheadline.weight(.medium))
            ForEach(ProviderID.allCases) { id in
                HStack(spacing: 10) {
                    ProviderLogo(id: id, size: 18)
                    Text(id.displayName)
                    Spacer()
                    if engine.snapshots[id]?.desktopApp == true {
                        Link("Install the command-line tool", destination: id.commandLineSetupURL)
                    } else {
                        Link(id == .claude ? "Claude Code (Pro or higher)" : "Get \(id.displayName)", destination: id.downloadURL)
                    }
                }
                .font(.callout)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Opens the Settings window in front, even from the menu bar popover.
private struct SettingsButton: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Settings…") {
            NSApp.activate()
            openSettings()
        }
        .keyboardShortcut(",")
    }
}

private struct Header: View {
    let engine: UsageEngine
    let now: Date

    var body: some View {
        // Each card shows its own status, so the header carries only the title and freshness.
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Tokenglass").font(.headline)
                if let updated = engine.lastUpdated {
                    let partial = engine.visible.contains {
                        $0.lastError != nil || ($0.observation != nil && !engine.status(of: $0.provider).isWorking)
                    }
                    Text(partial ? "Some readings unavailable" : "Updated \(DurationText.ago(updated, now: now))")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button {
                engine.refreshAll(reason: .manual)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .symbolEffect(.rotate, isActive: !engine.refreshing.isEmpty)
                    .frame(width: 28, height: 28).contentShape(.rect)
            }
            .buttonStyle(.borderless)
            .help("Refresh now")
            // The larger target extends past the header's edge and height; the icon stays put.
            .padding(.trailing, -8).padding(.vertical, -6)
        }
    }
}

struct ProviderCard: View {
    let engine: UsageEngine
    let snapshot: ProviderSnapshot
    let now: Date
    @State private var expanded = false
    private static let padding: CGFloat = 10

    var body: some View {
        let status = engine.status(of: snapshot.provider)
        let reading = snapshot.observation
        // The headline is the number the menu bar shows for this provider: the bars' number (the
        // weekly limit) unless a line under a bar has taken over. Lines under a bar, such as the
        // 5-hour limit, show their own number and still colour the card. Everything reads as
        // the share used, the way Claude, Cursor and most meters show it.
        let headline = reading.flatMap { StatusEvaluator.headlineWindow($0, now: now, policy: engine.policy) }
        let live = reading.map { StatusEvaluator.liveWindows($0, now: now) } ?? []
        // A companion whose bar is not live (it reset earlier) is shown as a bar of its own.
        let barIDs = Set(live.filter { $0.display == .bar }.map(\.id))
        let bars = live.filter { window in
            if case .companion(let parent) = window.display { return !barIDs.contains(parent) }
            return window.display == .bar
        }

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                ProviderLogo(id: snapshot.provider, size: 22)
                VStack(alignment: .leading, spacing: 0) {
                    Text(snapshot.provider.displayName).font(.headline)
                        .headerLinkArrow()
                    // Plan line stays blank when the source does not report it.
                    Text(reading?.planName ?? " ").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                if let headline, let remaining = headline.remaining {
                    // A symbol carries the warning, so the number keeps full contrast. A headline
                    // taken over by a line under a bar, such as the 5-hour limit, names that line
                    // underneath, where a long name cannot crowd the number. When out, only the
                    // line that was reached is named: a spend cap can block with no line reached.
                    let named = !bars.contains { $0.id == headline.id } && (status != .out || headline.limitReached)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        StatusSymbol(status: status).font(.callout)
                        VStack(alignment: .trailing, spacing: 0) {
                            Text(status == .out ? "Limit reached" : "\(UsedText.percent(remaining)) used")
                                .font(.title3.monospacedDigit().weight(.semibold))
                            if named {
                                Text(headline.label).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                } else if status == .out {
                    Label("Limit reached", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                } else if engine.refreshing.contains(snapshot.provider) {
                    ProgressView().controlSize(.small)
                }
            }
            .modifier(CardHeaderLink(provider: snapshot.provider))

            ForEach(bars) { window in
                VStack(alignment: .leading, spacing: 2) {
                    WindowRow(window: window, status: windowStatus(window), now: now,
                              colors: VendorColors(provider: snapshot.provider, second: window.id != bars.first?.id),
                              usagePage: window.id == bars.first?.id ? usagePage(status) : nil)
                    ForEach(live.filter { $0.display == .companion(of: window.id) }) { companion in
                        CompanionLine(window: companion, status: windowStatus(companion), parentReset: window.resetsAt, now: now)
                        ForEach(companion.detail, id: \.self) { line in
                            Text(line).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(window.detail, id: \.self) { line in
                        Text(line).font(.subheadline).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if status == .noData, let reading, live.isEmpty, !reading.windows.isEmpty {
                Text("Waiting for usage after reset").font(.subheadline).foregroundStyle(.secondary)
            } else if reading?.windows.isEmpty == true, status != .out {
                Text("\(snapshot.provider.displayName) reported no limits").font(.subheadline).foregroundStyle(.secondary)
            }

            let lastRead = reading.map { "Last read \(DurationText.ago($0.observedAt, now: now))" }
            if case .signedOut(let command, let expired) = status {
                SignInNotice(command: command, expired: expired, renewal: expired ? snapshot.provider.renewalHint : nil,
                             lastRead: lastRead)
            } else if let fix = fixText(status) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(fix).font(.subheadline)
                        if let lastRead { Text(lastRead).font(.subheadline).foregroundStyle(.secondary) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if snapshot.lastError == .keychainNeedsAccess {
                        Button("Allow access") {
                            NSApp.activate()
                            engine.allowAccess(snapshot.provider)
                        }
                        .controlSize(.small)
                    }
                }
            }

            // More holds usage, credits and resets, and appears only when there is any.
            let extra = live.filter { $0.display == .more }
            if let reading, !(extra.isEmpty && reading.lines.isEmpty && reading.notes.isEmpty) {
                DisclosureGroup(isExpanded: $expanded.animation(nil)) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(extra) { window in
                            WindowRow(window: window, status: windowStatus(window), now: now,
                                      colors: VendorColors(provider: snapshot.provider, second: true))
                        }
                        ForEach(reading.lines + reading.notes, id: \.self) { note in
                            Text(note).font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("Read \(DurationText.ago(reading.observedAt, now: now))")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } label: {
                    Text("More")
                        .font(.subheadline).foregroundStyle(.secondary)
                        // Every card has one, so VoiceOver says whose it is.
                        .accessibilityLabel("More \(snapshot.provider.displayName) usage details")
                }
                .disclosureGroupStyle(CardRowDisclosureStyle(cardPadding: Self.padding))
            }
        }
        .padding(Self.padding)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    func fixText(_ status: ProviderStatus) -> String? {
        if snapshot.provider == .claude, case .rateLimited(let delay?) = snapshot.lastError,
           let attempt = snapshot.lastAttempt {
            let resume = attempt.addingTimeInterval(delay)
            return "Waiting for Claude Code to renew its sign-in. Next check \(resume.formatted(date: .omitted, time: .shortened))."
        }
        if let error = snapshot.lastError { return error.message }
        switch status {
        case .stale: return "Reading is old"
        default: return nil
        }
    }

    /// The vendor's usage page, offered only once a limit is near or reached.
    func usagePage(_ status: ProviderStatus) -> UsagePage? {
        guard status == .critical || status == .out, let url = snapshot.provider.usagePageURL else { return nil }
        return UsagePage(provider: snapshot.provider, url: url,
                         note: snapshot.provider.usagePageNote(planName: snapshot.observation?.planName))
    }

    func windowStatus(_ window: UsageWindow) -> ProviderStatus {
        if engine.status(of: snapshot.provider) == .stale { return .stale }
        if window.limitReached { return .out }
        return StatusEvaluator.level(remaining: window.remaining, policy: engine.policy)
    }
}

/// A disclosure whose whole row is the control; the system style responds only to its small chevron.
/// The row runs through the card's padding to its side and bottom edges. The spacing above stays
/// outside it, so a click meant for the usage page link on the line above does not land here.
private struct CardRowDisclosureStyle: DisclosureGroupStyle {
    let cardPadding: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        let expanded = configuration.isExpanded
        VStack(alignment: .leading, spacing: 0) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 8)
                        .accessibilityHidden(true)
                    configuration.label
                }
                .padding(.horizontal, cardPadding)
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, -cardPadding)
            .padding(.bottom, expanded ? 0 : -cardPadding)
            if expanded { configuration.content }
        }
    }
}

private struct WindowRow: View {
    let window: UsageWindow
    let status: ProviderStatus
    let now: Date
    let colors: VendorColors
    var usagePage: UsagePage? = nil
    @State private var linkWidth = UsagePageLink.estimatedWidth

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(window.label).font(.body)
                Spacer()
                // Red from 90% used; amber shows in the bar and symbols only, as on claude.ai.
                Text(window.note ?? percentText)
                    .font(.body.monospacedDigit())
                    .foregroundStyle(status == .low ? Color.primary : StatusPalette.text(status).map { Color(nsColor: $0) } ?? .primary)
            }
            GeometryReader { proxy in
                let used = CGFloat(1 - (window.remaining ?? 1))
                let lighter = min(CGFloat(window.lighterPart ?? 0), used)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color(nsColor: StatusPalette.track(status) ?? .tokenglassTrack))
                    HStack(spacing: 0) {
                        Rectangle().fill(StatusPalette.lighterBar(status).map { Color(nsColor: $0) } ?? colors.light)
                            .frame(width: proxy.size.width * lighter)
                        Rectangle().fill(barColor).frame(width: proxy.size.width * (used - lighter))
                    }
                    .clipShape(Capsule())
                }
            }
            .frame(height: 6)
            // The reset gets its own line so the local time and zone are never cut off.
            let reset = window.note == nil ? window.resetsAt.map { "Resets \(DurationText.reset($0, now: now))" } : nil
            if usagePage == nil {
                if let reset { Text(reset).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
            } else {
                // The link shares the reset line when both fit, and otherwise takes the line below.
                ViewThatFits(in: .horizontal) {
                    Text(reset ?? " ").fixedSize().padding(.trailing, linkWidth).frame(minHeight: 20)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(reset ?? " ")
                        Text(" ").frame(minHeight: 20)
                    }
                }
                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        // Outside the combined element, so VoiceOver can reach the link on its own.
        .overlay(alignment: .bottomTrailing) {
            if let usagePage {
                UsagePageLink(page: usagePage)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { linkWidth = $0 + 6 }
            }
        }
    }

    var percentText: String {
        window.limitReached ? "Limit reached" : window.remaining.map { "\(UsedText.percent($0)) used" } ?? ""
    }

    var barColor: Color {
        switch status {
        case .stale, .noData: .gray
        default: StatusPalette.bar(status).map { Color(nsColor: $0) } ?? colors.bar
        }
    }
}

/// Each vendor's own bar colours, sampled from its usage page: the card's first bar takes the
/// main colour and any later bar the second one. Warning states use `StatusPalette` instead.
struct VendorColors {
    let provider: ProviderID
    /// A bar after the card's first.
    let second: Bool

    var bar: Color { second ? light : main }

    var main: Color {
        switch provider {
        case .claude: .vendor(0x2C92E6, contrastLight: 0x1F7BD0, contrastDark: 0x5BB0F5)
        case .cursor: .vendor(0x93B1CC, contrastLight: 0x6A8CAE, contrastDark: 0xB3CBE0)
        case .antigravity: .vendor(0x75A661, contrastLight: 0x5E9149, contrastDark: 0x8CC277)
        // ChatGPT's near-black bar; near-white on a dark background, where black would vanish.
        case .codex: .vendor(0x222529, dark: 0xECECEC, contrastLight: 0x222529, contrastDark: 0xECECEC)
        // OpenCode's console usage bars are blue, not the greys of its logo.
        case .openCode: .vendor(0x3B5CF6, dark: 0x4F8BFF, contrastLight: 0x2C48D8, contrastDark: 0x7BA2FF)
        }
    }

    /// Claude's Fable blue, Cursor's Other Models grey, a lighter Antigravity green.
    var light: Color {
        switch provider {
        case .claude: .vendor(0x7BBBF4, contrastLight: 0x4C9BE8, contrastDark: 0xA6D2FA)
        case .cursor: .vendor(0x7E7E7E, contrastLight: 0x6E6E6E, contrastDark: 0x9A9A9A)
        case .antigravity: .vendor(0xA8CC99, contrastLight: 0x76A85F, contrastDark: 0xC4E0B8)
        case .codex: main.opacity(0.45)
        case .openCode: .vendor(0x8FA8FF, dark: 0x7BA2FF, contrastLight: 0x5F7DEB, contrastDark: 0xA8BCFF)
        }
    }
}

extension Color {
    /// A vendor colour with the deeper (light mode) and brighter (dark mode) shades used when
    /// Increase Contrast is on.
    static func vendor(_ light: UInt32, dark: UInt32? = nil, contrastLight: UInt32, contrastDark: UInt32) -> Color {
        Color(nsColor: .adaptive(light, dark: dark ?? light, contrastLight: contrastLight, contrastDark: contrastDark))
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// The empty part of a bar: near-white in light mode, so pale bars such as Fable's and
    /// Cursor's stand out from it; a faint white in dark mode, stronger with Increase Contrast.
    static let tokenglassTrack = NSColor(name: nil) { appearance in
        switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
        case .darkAqua: NSColor(white: 1, alpha: 0.10)
        case .accessibilityHighContrastDarkAqua: NSColor(white: 1, alpha: 0.22)
        case .accessibilityHighContrastAqua: NSColor(white: 1, alpha: 1)
        default: NSColor(white: 1, alpha: 0.9)
        }
    }
}

struct UsagePage: Equatable {
    let provider: ProviderID
    let url: URL
    let note: String?
}

/// Opens the vendor's usage page in the browser. Resetting, buying credits and turning on extra
/// usage stay on that page; Tokenglass never does them.
private struct UsagePageLink: View {
    static let estimatedWidth: CGFloat = 112
    let page: UsagePage

    var body: some View {
        Link(destination: page.url) {
            HStack(spacing: 3) {
                Text("Open usage page")
                Image(systemName: "arrow.up.right").imageScale(.small)
            }
            .font(.subheadline.weight(.medium))
            .frame(minHeight: 20).contentShape(.rect)
        }
        .help([page.url.host().map { $0 + page.url.path() }, page.note].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityLabel("Open \(page.provider.displayName) usage page in browser")
        .accessibilityHint(page.note ?? "")
    }
}

/// Tokenglass never signs in for the user; it shows the command and lets them copy it.
private struct SignInNotice: View {
    let command: String
    let expired: Bool
    /// Replaces the command where the tool renews its own sign-in.
    var renewal: String?
    /// How old the numbers on the card are; nil when it has none.
    var lastRead: String?

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            VStack(alignment: .leading, spacing: 2) {
                if let renewal {
                    Text(renewal).font(.subheadline)
                } else {
                    Text(expired ? "Session expired" : "Not signed in").font(.subheadline.weight(.medium))
                    Text("Run `\(command)` in Terminal").font(.subheadline)
                }
                if let lastRead { Text(lastRead).font(.subheadline).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if renewal == nil {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                }
                .controlSize(.small)
            }
        }
    }
}

/// "62%" for a window with 38% left.
enum UsedText {
    static func percent(_ remaining: Double) -> String { "\(Int(((1 - remaining) * 100).rounded()))%" }

    /// "5h limit reached"; "Fable limit reached" for a label that does not name a limit.
    static func reached(_ label: String) -> String {
        label.lowercased().hasSuffix("limit") ? "\(label) reached" : "\(label) limit reached"
    }
}

/// A warning triangle, amber when running low and red when nearly out, and a red cross when
/// out: the warning never rests on colour alone.
private struct StatusSymbol: View {
    let status: ProviderStatus

    var body: some View {
        let color = StatusPalette.text(status).map { Color(nsColor: $0) } ?? .primary
        switch status {
        case .low: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(color)
            .accessibilityLabel("Running low")
        case .critical: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(color)
            .accessibilityLabel("Nearly out")
        case .out: Image(systemName: "xmark.octagon.fill").foregroundStyle(color)
            .accessibilityLabel("Limit reached")
        default: EmptyView()
        }
    }
}

/// A second limit under a bar, as one line: "5h limit 13% used · resets in 11m (2:15 PM PST)".
private struct CompanionLine: View {
    let window: UsageWindow
    let status: ProviderStatus
    /// The bar's own reset; the line repeats its reset only when it differs.
    var parentReset: Date?
    let now: Date

    var body: some View {
        let sameReset = window.resetsAt.flatMap { own in parentReset.map { abs(own.timeIntervalSince($0)) < 60 } } ?? false
        let head = window.limitReached ? UsedText.reached(window.label)
            : [window.label, window.remaining.map { "\(UsedText.percent($0)) used" }].compactMap { $0 }.joined(separator: " ")
        let reset = sameReset ? nil : window.resetsAt.map { "resets \(DurationText.lineReset($0, now: now))" }
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            StatusSymbol(status: status)
            Text(([head] + [reset].compactMap { $0 }).joined(separator: " · "))
                .foregroundStyle(status == .ok ? Color.secondary : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline.monospacedDigit())
        .accessibilityElement(children: .combine)
    }
}

extension DurationText {
    static func ago(_ date: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        if seconds < 3_600 { return "\(seconds / 60)m ago" }
        if seconds < 86_400 { return "\(seconds / 3_600)h ago" }
        return "\(seconds / 86_400)d ago"
    }
}
