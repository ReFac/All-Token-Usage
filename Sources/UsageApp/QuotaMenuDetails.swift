import AppKit
import SwiftUI
import UsageCore
import WidgetData

struct QuotaPresentation {
    let language: AppLanguage

    func percentage(_ window: QuotaWindow, measure: MenuBarMeasure) -> String {
        measure.fraction(for: window).formatted(.percent.precision(.fractionLength(0...1)).locale(language.locale))
    }

    func statusLabel(_ provider: Provider, window: QuotaWindow) -> String {
        SourceCatalog.statusQuotaName(for: provider) + " " + percentage(window, measure: .used)
    }

    func remaining(_ window: QuotaWindow, includeLimit: Bool = false) -> String {
        if let value = window.remainingAmount {
            let amount = formatAmount(value, unit: window.unit)
            let description: String
            if includeLimit, let limit = window.limitAmount {
                description = amount + " / " + formatAmount(limit, unit: window.unit)
            } else {
                description = amount
            }
            return language.text("\(description) left", "剩余 \(description)")
        }
        let value = percentage(window, measure: .remaining)
        return language.text("\(value) left", "剩余 \(value)")
    }

    func resetTime(_ date: Date, now: Date) -> String {
        guard date > now else { return language.text("Reset due", "等待重置") }
        let interval = duration(date.timeIntervalSince(now))
        return language.text("Resets in \(interval)", "\(interval)后重置")
    }

    func updated(_ date: Date, now: Date) -> String {
        let age = now.timeIntervalSince(date)
        if age < 60 { return language.text("Updated just now", "刚刚更新") }
        let interval = duration(age)
        return language.text("Updated \(interval) ago", "\(interval)前更新")
    }

    private func formatAmount(_ value: Double, unit: String?) -> String {
        let unit = unit?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if unit.lowercased() == "usd" {
            return USDDisplay.format(value, locale: language.locale)
        }
        let amount = value.formatted(.number.precision(.fractionLength(0...2)).locale(language.locale))
        let label: String = switch unit.lowercased() {
        case "credit", "credits": language.text(value == 1 ? "credit" : "credits", "积分")
        case "request", "requests": language.text(value == 1 ? "request" : "requests", "次请求")
        case "token", "tokens": language.text(value == 1 ? "token" : "tokens", "Token")
        default: unit
        }
        return label.isEmpty ? amount : amount + " " + label
    }

    private func duration(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(1, Int(ceil(seconds / 60)))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        let days = hours / 24
        if days > 0 {
            let remainder = hours % 24
            return remainder == 0 ? language.text("\(days)d", "\(days)天")
                : language.text("\(days)d \(remainder)h", "\(days)天 \(remainder)小时")
        }
        if hours > 0 {
            return minutes == 0 ? language.text("\(hours)h", "\(hours)小时")
                : language.text("\(hours)h \(minutes)m", "\(hours)小时 \(minutes)分")
        }
        return language.text("\(minutes)m", "\(minutes)分钟")
    }
}

struct QuotaPeriodRow: View {
    let quota: QuotaWindow
    let provider: Provider
    let language: AppLanguage
    let measure: MenuBarMeasure
    let now: Date
    var showsReset = true
    var showsLimit = false

    var body: some View {
        let text = QuotaPresentation(language: language)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Text(language.quotaTitle(quota.name)).fontWeight(.medium).lineLimit(1)
                    .help(language.quotaTitle(quota.name))
                Spacer(minLength: 3)
                Text(text.percentage(quota, measure: measure)).fontWeight(.semibold).monospacedDigit().fixedSize()
                    .accessibilityLabel(measure.title(language) + " " + text.percentage(quota, measure: measure))
            }
            ProgressView(value: measure.fraction(for: quota))
                .progressViewStyle(.linear)
                .tint(quotaColor(quota, provider: provider))
                .accessibilityHidden(true)
            let showsRemaining = measure == .used || quota.remainingAmount != nil
            if showsRemaining || (showsReset && quota.resetsAt != nil) {
                HStack(spacing: 6) {
                    if showsRemaining {
                        Text(text.remaining(quota, includeLimit: showsLimit))
                            .layoutPriority(1)
                    }
                    Spacer(minLength: 2)
                    if showsReset, let reset = quota.resetsAt {
                        Text(text.resetTime(reset, now: now))
                            .lineLimit(1)
                            .help(reset.formatted(.dateTime.year().month().day().hour().minute().locale(language.locale)))
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
}

private struct QuotaFlyoutContent: View {
    let row: QuotaMenuAccount
    let language: AppLanguage
    let measure: MenuBarMeasure
    let preference: QuotaWindowPreference
    let now: Date
    let size: NSSize
    let close: () -> Void
    let reset: (() -> Void)?
    let activate: (() -> Void)?
    let rename: (() -> Void)?
    let chooseHost: ((UsageOrigin) -> Void)?
    @Environment(\.appPalette) private var palette

    var body: some View {
        let account = row.status
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                ProviderMark(provider: account.provider, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    let title = row.label ?? account.provider.name
                    if let rename {
                        Button(action: rename) {
                            Label(title, systemImage: "pencil").font(.headline).lineLimit(1)
                        }
                        .buttonStyle(.borderless)
                        .help(language.text("Rename account…", "重命名账户…"))
                    } else {
                        Text(title).font(.headline).lineLimit(1)
                    }
                    let detail = [row.label == nil ? nil : account.provider.name, account.planName,
                                  chooseHost == nil && row.host != .local ? row.host.title(language) : nil]
                        .compactMap { $0 }.filter { !$0.isEmpty }
                    if !detail.isEmpty {
                        Text(detail.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 3)
                Button(language.text("Close quota details", "关闭配额详情"), systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help(language.text("Close quota details", "关闭配额详情"))
            }
            .padding(11)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let chooseHost {
                        QuotaAccountHostPicker(row: row, language: language, select: chooseHost)
                    }
                    let windows = QuotaMenuData.orderedWindows(account, now: now, preference: preference)
                    ForEach(Array(windows.enumerated()), id: \.offset) { _, window in
                        QuotaPeriodRow(quota: window, provider: account.provider, language: language,
                                       measure: measure, now: now, showsLimit: true)
                    }
                    if let codex = row.codex, let credits = codex.availableCredits {
                        Divider()
                        HStack(spacing: 7) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(CodexResetPresentation.credits(credits, language: language)).font(.caption.weight(.semibold))
                                Text(CodexResetPresentation.expiry(codex, language: language)).font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 2)
                            if codex.canRedeem, let reset {
                                Button(language.text("Review reset", "查看重置"), action: reset).controlSize(.small)
                            }
                        }
                    }
                    if let activate {
                        if row.codex?.availableCredits == nil { Divider() }
                        Button(language.text("Use this Codex account", "使用此 Codex 账户"), action: activate)
                            .controlSize(.small)
                    }
                }
                .padding(11)
            }
            if let checked = account.checkedAt {
                Divider()
                Text(QuotaPresentation(language: language).updated(checked, now: now))
                    .font(.caption2).foregroundStyle(.secondary)
                    .padding(.horizontal, 11).padding(.vertical, 7)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .usageSurface(palette.canvas, radius: 15)
        .clipShape(.rect(cornerRadius: 13))
        .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(palette.border, lineWidth: 1) }
    }
}

@MainActor
final class QuotaFlyout {
    private final class Panel: NSPanel {
        override var canBecomeMain: Bool { false }
        override var canBecomeKey: Bool { false }
    }

    private final class HostingView: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private weak var anchor: NSView?
    private var pane: NSPanel?
    private var observers: [NSObjectProtocol] = []

    func show(
        at view: NSView, account: QuotaMenuAccount, language: AppLanguage, measure: MenuBarMeasure, preference: QuotaWindowPreference, now: Date,
        colorScheme: ColorScheme, logoStyle: ProviderLogoStyle, surface: SurfaceAppearance = .standard, close: @escaping () -> Void,
        reset: (() -> Void)?, activate: (() -> Void)?, rename: (() -> Void)?,
        chooseHost: ((UsageOrigin) -> Void)?
    ) {
        guard let parent = view.window, let screen = parent.screen ?? NSScreen.main else { return }
        if anchor !== view {
            dismiss()
            anchor = view
            observe(parent, view: view)
        }
        let visible = screen.visibleFrame
        let extra = (account.codex?.availableCredits == nil ? 0 : 55) + (activate == nil ? 0 : 38)
            + (chooseHost == nil ? 0 : 34)
        let height = min(420, visible.height, CGFloat(82 + 72 * account.status.windows.count + extra))
        let size = NSSize(width: min(286, visible.width), height: height)
        let body = QuotaFlyoutContent(row: account, language: language, measure: measure, preference: preference, now: now, size: size,
                                      close: close, reset: reset, activate: activate, rename: rename, chooseHost: chooseHost)
            .environment(\.providerLogoStyle, logoStyle)
            .environment(\.usageSurfaceStyle, surface)
            .environment(\.colorScheme, colorScheme)
            .environment(\.locale, language.locale)

        if let pane, let hosting = pane.contentView as? HostingView {
            hosting.rootView = AnyView(body)
            pane.setContentSize(size)
        } else {
            let pane = Panel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
            pane.isOpaque = false
            pane.backgroundColor = .clear
            pane.hasShadow = true
            pane.hidesOnDeactivate = false
            pane.animationBehavior = .none
            pane.isReleasedWhenClosed = false
            pane.level = parent.level
            pane.title = language.text("\(account.status.provider.name) quota details", "\(account.status.provider.name) 配额详情")
            let hosting = HostingView(rootView: AnyView(body))
            hosting.sizingOptions = []
            pane.contentView = hosting
            self.pane = pane
        }
        let appearance = colorScheme == .dark ? NSAppearance.Name.darkAqua : .aqua
        if pane?.appearance?.name != appearance {
            pane?.appearance = NSAppearance(named: appearance)
        }
        position()
    }

    func dismiss(at view: NSView? = nil) {
        if let view, anchor !== view { return }
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
        if let pane {
            pane.parent?.removeChildWindow(pane)
            pane.orderOut(nil)
        }
        pane = nil
        anchor = nil
    }

    func position() {
        guard let pane else { return }
        guard let anchor, let parent = anchor.window, parent.isVisible,
              let screen = parent.screen ?? NSScreen.main else {
            dismiss()
            return
        }
        let row = anchor.bounds.intersection(anchor.visibleRect)
        guard !row.isEmpty else {
            pane.orderOut(nil)
            return
        }
        let target = parent.convertToScreen(anchor.convert(row, to: nil))
        let safe = screen.visibleFrame
        let width = pane.frame.width
        let height = pane.frame.height
        let gap = 6.0
        let left = parent.frame.minX - width - gap
        let right = parent.frame.maxX + gap
        let desiredX = left >= safe.minX || right + width > safe.maxX ? left : right
        let x = min(max(desiredX, safe.minX), safe.maxX - width)
        let y = min(max(target.maxY - height, safe.minY), safe.maxY - height)
        pane.setFrameOrigin(NSPoint(x: x, y: y))
        if pane.parent !== parent { parent.addChildWindow(pane, ordered: .above) }
        if !pane.isVisible { pane.orderFront(nil) }
    }

    private func observe(_ window: NSWindow, view: NSView) {
        func watch(_ name: Notification.Name, _ object: AnyObject, close: Bool = false) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if close { self?.dismiss() }
                    else { self?.position() }
                }
            })
        }
        watch(NSWindow.didMoveNotification, window)
        watch(NSWindow.didResizeNotification, window)
        watch(NSWindow.didChangeScreenNotification, window)
        watch(NSWindow.didChangeOcclusionStateNotification, window)
        watch(NSWindow.willCloseNotification, window, close: true)
        var ancestor = view.superview
        while let current = ancestor {
            if let clip = current as? NSClipView {
                clip.postsBoundsChangedNotifications = true
                watch(NSView.boundsDidChangeNotification, clip)
            }
            ancestor = current.superview
        }
    }
}

struct QuotaAccountHostPicker: View {
    let row: QuotaMenuAccount
    let language: AppLanguage
    let select: (UsageOrigin) -> Void

    var body: some View {
        Picker(language.text("Quota host", "配额主机"), selection: Binding(get: { row.host }, set: { select($0) })) {
            ForEach(row.availableHosts, id: \.self) { origin in
                Text(origin.title(language)).tag(origin)
            }
        }
        .font(.caption)
        .controlSize(.small)
    }
}

struct QuotaFlyoutAnchor: NSViewRepresentable {
    let flyout: QuotaFlyout
    let present: (NSView) -> Void
    let selected: Bool

    final class Anchor: NSView {
        var updatePresentation: ((NSView) -> Void)?
        var removePresentation: ((NSView) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            refresh()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            refresh()
        }
        func refresh() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.updatePresentation?(self)
            }
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        view.updatePresentation = { view in
            if selected, view.window != nil { present(view) }
            else { flyout.dismiss(at: view) }
        }
        view.removePresentation = { flyout.dismiss(at: $0) }
        view.refresh()
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        view.removePresentation?(view)
        view.updatePresentation = nil
        view.removePresentation = nil
    }
}
