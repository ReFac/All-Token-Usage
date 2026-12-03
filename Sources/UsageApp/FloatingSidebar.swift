import AppKit
import CoreGraphics
import Observation
import SwiftUI
import UsageCore

@MainActor @Observable
private final class SidebarPresentation {
    var expanded = true
}

enum SidebarLayout {
    static let width: CGFloat = 68
    static let spacing: CGFloat = 10
    static let padding: CGFloat = 7
    static let quotaHeight: CGFloat = 62
    static let metricHeight: CGFloat = 37
    static let controlsHeight: CGFloat = 21

    static func handle(_ size: SidebarHandleSize?) -> (width: CGFloat, height: CGFloat, line: CGFloat) {
        switch size ?? .small {
        case .small: (7, 82, 3)
        case .medium: (10, 118, 4)
        case .large: (14, 154, 6)
        }
    }

    static func todayHeight(_ preferences: SidebarPreferences) -> CGFloat {
        preferences.showsTokens && preferences.showsCost ? 54 : 39
    }

    static func height(_ preferences: SidebarPreferences, quotaCount: Int) -> CGFloat {
        let showsToday = preferences.showsTokens || preferences.showsCost
        let bottomMetrics = [preferences.showsConversations, preferences.showsSpeed].filter { $0 }.count
        let rows = quotaCount + bottomMetrics + (showsToday ? 1 : 0)
        return (showsToday ? todayHeight(preferences) : 0)
            + CGFloat(quotaCount) * quotaHeight
            + CGFloat(bottomMetrics) * metricHeight
            + CGFloat(max(0, rows - 1)) * spacing
            + controlsHeight + padding * 2 + (rows > 0 ? spacing : 0)
    }

    static func frame(in visible: NSRect, settings: SidebarPreferences, expanded: Bool, quotaCount: Int) -> NSRect {
        let grip = handle(settings.handleSize)
        let panelWidth = expanded ? width : grip.width
        let panelHeight = min(expanded ? height(settings, quotaCount: quotaCount) : grip.height, visible.height)
        let inset: CGFloat = settings.autoHides ? 0 : 7
        let x = settings.edge == .left ? visible.minX + inset : visible.maxX - panelWidth - inset
        return NSRect(x: x, y: floor(visible.midY - panelHeight / 2), width: panelWidth, height: panelHeight)
    }
}

@MainActor
private struct SidebarDisplay: Identifiable {
    static let main = "main"
    static let all = "all"

    let id: String
    let screen: NSScreen

    static var available: [Self] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let display = number.uint32Value
            let id = CGDisplayCreateUUIDFromDisplayID(display).map {
                CFUUIDCreateString(nil, $0.takeRetainedValue()) as String
            } ?? String(display)
            return Self(id: id, screen: screen)
        }
    }
}

@MainActor
final class SidebarWindowController: NSObject {
    private var windows: [String: SidebarWindow] = [:]
    private weak var model: UsageAppModel?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    @objc private func displaysChanged() {
        if let model { update(model: model) }
    }

    static func selectedDisplayIDs(_ available: [String], selection: String?) -> Set<String> {
        if selection == SidebarDisplay.all { return Set(available) }
        if let selection, available.contains(selection) { return [selection] }
        return Set(available.prefix(1))
    }

    func update(model: UsageAppModel) {
        self.model = model
        let settings = model.settings.sidebar
        let displays = settings.isVisible ? SidebarDisplay.available : []
        let active = Self.selectedDisplayIDs(displays.map(\.id), selection: settings.display)
        for id in Array(windows.keys) where !active.contains(id) {
            windows.removeValue(forKey: id)?.close()
        }
        for display in displays where active.contains(display.id) {
            let window = windows[display.id] ?? SidebarWindow()
            windows[display.id] = window
            window.update(model: model, screen: display.screen)
        }
    }
}

@MainActor
private final class SidebarWindow {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private final class ContentView: NSHostingView<SidebarContent> {
        var pointerChanged: ((Bool) -> Void)?
        private var area: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways],
                                          owner: self)
            addTrackingArea(tracking)
            area = tracking
        }

        override func mouseEntered(with event: NSEvent) {
            pointerChanged?(true)
        }

        override func mouseExited(with event: NSEvent) {
            pointerChanged?(false)
        }
    }

    private var panel: Panel?
    private var screen: NSScreen?
    private let presentation = SidebarPresentation()
    private var autoHides = false
    private var quotaCount = 0
    private var hideTask: Task<Void, Never>?

    func close() {
        hideTask?.cancel()
        panel?.orderOut(nil)
        panel = nil
    }

    func update(model: UsageAppModel, screen: NSScreen) {
        self.screen = screen
        let settings = model.settings.sidebar

        if panel == nil || autoHides != settings.autoHides {
            hideTask?.cancel()
            autoHides = settings.autoHides
            presentation.expanded = !autoHides
        }
        quotaCount = SidebarQuota.entries(model: model).count
        let location = SidebarLayout.frame(in: screen.visibleFrame, settings: settings,
                                           expanded: presentation.expanded, quotaCount: quotaCount)
        if let panel {
            panel.hasShadow = presentation.expanded
            if panel.frame != location { panel.setFrame(location, display: true) }
        } else {
            let window = Panel(contentRect: location, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
            window.title = model.language.text("All Token Usage Sidebar", "All Token Usage 侧栏")
            window.level = .floating
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = presentation.expanded
            window.hidesOnDeactivate = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            let content = SidebarContent(model: model, presentation: presentation) { [weak self, weak model] count in
                guard let self, let model, self.quotaCount != count else { return }
                self.resize(model: model, quotaCount: count)
            }
            let hosting = ContentView(rootView: content)
            hosting.sizingOptions = []
            hosting.pointerChanged = { [weak self, weak model] inside in
                guard let model else { return }
                self?.pointerChanged(inside, model: model)
            }
            window.contentView = hosting
            panel = window
            window.orderFrontRegardless()
        }
    }

    private func resize(model: UsageAppModel, quotaCount: Int) {
        self.quotaCount = quotaCount
        guard let panel, let screen else { return }
        panel.hasShadow = presentation.expanded
        let location = SidebarLayout.frame(in: screen.visibleFrame, settings: model.settings.sidebar,
                                           expanded: presentation.expanded, quotaCount: quotaCount)
        if panel.frame != location { panel.setFrame(location, display: true) }
    }

    private func pointerChanged(_ inside: Bool, model: UsageAppModel) {
        guard autoHides else { return }
        hideTask?.cancel()
        if inside {
            guard !presentation.expanded else { return }
            presentation.expanded = true
            resize(model: model, quotaCount: SidebarQuota.entries(model: model).count)
        } else if presentation.expanded {
            hideTask = Task { [weak self, weak model] in
                do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
                guard let self, let model, let panel = self.panel, !panel.frame.contains(NSEvent.mouseLocation) else { return }
                self.presentation.expanded = false
                self.resize(model: model, quotaCount: self.quotaCount)
            }
        }
    }
}

private struct SidebarContent: View {
    let model: UsageAppModel
    let presentation: SidebarPresentation
    let resize: (Int) -> Void
    @State private var spend: CostSummary?
    @State private var spentForKey: CostKey?

    private struct CostKey: Equatable {
        let origin: UsageOrigin
        let revision: Int
        let interval: DateInterval
        let exclusions: UsageSourceExclusions
    }

    private var costKey: CostKey? {
        guard presentation.expanded, model.settings.sidebar.showsCost,
              let interval = Calendar.current.dateInterval(of: .day, for: .now) else { return nil }
        return CostKey(origin: model.settings.sidebar.origin, revision: model.tokenMenuRevision, interval: interval,
                       exclusions: UsageSourceExclusions(snapshot: model.snapshot, settings: model.settings))
    }

    var body: some View {
        let key = costKey
        let prefs = model.settings.sidebar
        return Group {
            if presentation.expanded {
                FloatingSidebar(model: model, spend: key == spentForKey ? spend : nil, resize: resize)
            } else {
                Capsule()
                    .fill(.secondary.opacity(0.5))
                    .frame(width: SidebarLayout.handle(prefs.handleSize).line)
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: prefs.edge == .left ? .leading : .trailing)
                    .background(.black.opacity(0.04))
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.usageSurfaceStyle, model.settings.appearance(for: .sidebar))
        .environment(\.providerLogoStyle, model.settings.providerLogoStyle)
        .surfaceColorScheme(model.settings.theme(for: .sidebar))
        .task(id: key) {
            guard let key, key != spentForKey else { return }
            let snapshot = model.snapshot
            let work = Task.detached(priority: .utility) {
                snapshot.estimatedSpend(origin: key.origin, exclusions: key.exclusions, interval: key.interval)
            }
            let value = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled {
                spend = value
                spentForKey = key
            }
        }
    }
}

struct SidebarSettingsView: View {
    let model: UsageAppModel
    @State private var displays = SidebarDisplay.available
    private var l: AppLanguage { model.language }
    private var prefs: SidebarPreferences { model.settings.sidebar }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Toggle(l.text("Show floating sidebar", "显示悬浮侧栏"), isOn: preference(\.isVisible))

            Divider()
            Text(l.text("Placement", "侧栏位置")).font(.headline)
            Picker(l.text("Display", "显示器"), selection: preference(\.display, default: SidebarDisplay.main)) {
                Text(l.text("Main display", "主显示器")).tag(SidebarDisplay.main)
                Text(l.text("All displays", "全部显示器")).tag(SidebarDisplay.all)
                ForEach(Array(displays.enumerated()), id: \.element.id) { index, display in
                    let name = display.screen.localizedName
                    let duplicate = displays.filter { $0.screen.localizedName == name }.count > 1
                    Text(duplicate ? "\(name) (\(index + 1))" : name).tag(display.id)
                }
                if let id = prefs.display, id != SidebarDisplay.main, id != SidebarDisplay.all,
                   !displays.contains(where: { $0.id == id }) {
                    Text(l.text("Disconnected display", "已断开的显示器")).tag(id)
                }
            }
            Picker(l.text("Screen edge", "屏幕边缘"), selection: preference(\.edge, default: .right)) {
                Text(l.text("Left", "左侧")).tag(SidebarEdge.left)
                Text(l.text("Right", "右侧")).tag(SidebarEdge.right)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 340)
            Toggle(l.text("Auto-hide at screen edge", "在屏幕边缘自动隐藏"), isOn: preference(\.autoHides))
                .help(l.text("Hover over the edge handle to reveal the sidebar.", "把指针移到屏幕边缘的隐藏条即可展开侧栏。"))
            Picker(l.text("Hidden handle size", "隐藏条大小"), selection: preference(\.handleSize, default: .small)) {
                Text(l.text("Small", "小")).tag(SidebarHandleSize.small)
                Text(l.text("Medium", "中")).tag(SidebarHandleSize.medium)
                Text(l.text("Large", "大")).tag(SidebarHandleSize.large)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 340)
            .help(l.text("Changes the width and height of the handle when the sidebar is hidden.",
                         "调整侧栏隐藏时，边缘隐藏条的宽度和高度。"))

            Divider()
            Picker(l.text("Host", "主机"), selection: preference(\.origin)) {
                ForEach(model.menuPlanHosts, id: \.self) { origin in Text(origin.title(l)).tag(origin) }
            }

            Divider()
            Toggle(l.text("Today's tokens", "今日 Token"), isOn: preference(\.showsTokens))
            Toggle(l.text("Today's estimated cost", "今日估算成本"), isOn: preference(\.showsCost))
            Toggle(l.text("Running conversations", "正在运行的对话"), isOn: preference(\.showsConversations))
            Toggle(l.text("Output token speed", "输出 Token 速度"), isOn: preference(\.showsSpeed))

            Divider()
            Text(l.text("Quota indicators", "配额指示器")).font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 12, alignment: .leading)], spacing: 6) {
                ForEach(model.settings.orderedMenuBarProviders.filter(SourceCatalog.quotaProviders.contains)) { provider in
                    Toggle(SourceCatalog.statusQuotaName(for: provider), isOn: Binding(
                        get: { prefs.quotaProviders.contains(provider) },
                        set: { enabled in
                            model.modifySettings {
                                var providers = Set($0.sidebar.quotaProviders)
                                if enabled { providers.insert(provider) } else { providers.remove(provider) }
                                $0.sidebar.quotaProviders = $0.orderedMenuBarProviders.filter(providers.contains)
                            }
                        }
                    )).toggleStyle(.checkbox).help(provider.name)
                }
            }
        }
        .dashboardPanel()
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            displays = SidebarDisplay.available
        }
    }

    private func preference<Value>(_ key: WritableKeyPath<SidebarPreferences, Value>) -> Binding<Value> {
        Binding(get: { prefs[keyPath: key] }, set: { value in model.modifySettings { $0.sidebar[keyPath: key] = value } })
    }

    private func preference<Value>(_ key: WritableKeyPath<SidebarPreferences, Value?>, default fallback: Value) -> Binding<Value> {
        Binding(get: { prefs[keyPath: key] ?? fallback }, set: { value in model.modifySettings { $0.sidebar[keyPath: key] = value } })
    }
}

private struct SidebarQuota: Identifiable {
    let provider: Provider
    let window: QuotaWindow
    var id: Provider { provider }

    @MainActor static func entries(model: UsageAppModel) -> [Self] {
        let settings = model.settings
        let selected = Set(settings.sidebar.quotaProviders)
        let now = Date.now
        return QuotaMenuData.trackedGroups(snapshot: model.snapshot, settings: settings, origin: settings.sidebar.origin)
            .compactMap { group in
                guard selected.contains(group.provider), let account = group.preferred,
                      let window = QuotaMenuData.primaryWindow(account.status, now: now,
                                                              preference: settings.menuBar.quotaWindowPreference) else { return nil }
                return Self(provider: group.provider, window: window)
            }
    }
}

private struct FloatingSidebar: View {
    let model: UsageAppModel
    let spend: CostSummary?
    let resize: (Int) -> Void
    @Environment(\.appPalette) private var palette
    private var l: AppLanguage { model.language }
    private var prefs: SidebarPreferences { model.settings.sidebar }

    var body: some View {
        let scope = prefs.origin
        let quotas = SidebarQuota.entries(model: model)
        let showsMetrics = prefs.showsTokens || prefs.showsCost || prefs.showsSpeed || prefs.showsConversations || !quotas.isEmpty
        return VStack(spacing: SidebarLayout.spacing) {
            if showsMetrics {
                ScrollView {
                    VStack(spacing: SidebarLayout.spacing) {
                        if prefs.showsTokens || prefs.showsCost {
                            today(scope)
                        }
                        ForEach(quotas) { entry in
                            quota(entry.provider, window: entry.window)
                        }
                        if prefs.showsConversations {
                            let sessions = Set(model.activeSessions.filter { scope.includes($0.origin) }.map(\.rootKey))
                            metric(l.text("Running", "运行中"), value: String(sessions.count)) {
                                model.showRunningConversationsOnly = true
                                model.interface.historyProject = nil
                                model.interface.conversation = nil
                                open(.conversations)
                            }
                        }
                        if prefs.showsSpeed {
                            let value = model.sidebarOutputSpeed.flatMap { reading in
                                reading.sessions.isEmpty ? nil : reading.tokensPerSecond.formatted(.number.precision(.fractionLength(1)).locale(l.locale))
                            } ?? "—"
                            metric(l.text("tok/s", "Token/秒"), value: value) { open(.outputSpeed) }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .scrollIndicators(.hidden)
                .focusEffectDisabled()
            }
            HStack(spacing: 5) {
                Button(l.text("Refresh", "刷新"), systemImage: "arrow.clockwise") { model.refresh(nil, origin: scope) }
                    .help(l.text("Refresh", "刷新"))
                Button(l.text("Sidebar settings", "侧栏设置"), systemImage: "gearshape") {
                    model.settingsPage = .sidebar
                    model.page = .settings
                    model.showDashboardFromSidebar?()
                }
                .help(l.text("Sidebar settings", "侧栏设置"))
            }
            .font(.system(size: 11, weight: .medium))
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .frame(height: SidebarLayout.controlsHeight)
        }
        .padding(SidebarLayout.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .usageSurface(palette.panel, radius: 20)
        .onChange(of: quotas.count, initial: true) { _, count in resize(count) }
    }

    private func today(_ origin: UsageOrigin) -> some View {
        let cost = spend?.formatted(locale: l.locale) ?? "—"
        let tokens = MenuBarStatusLabel.todayTokens(model, compact: true, origin: origin)
        return Button { open(.overview) } label: {
            VStack(spacing: 2) {
                caption(prefs.showsTokens ? l.text("Today", "今日") : l.text("Est. cost", "估算成本"))
                value(prefs.showsTokens ? tokens : cost, size: 16)
                if prefs.showsTokens && prefs.showsCost {
                    value(cost, size: 11, weight: .medium).foregroundStyle(.secondary)
                        .accessibilityLabel(l.text("Estimated cost", "估算成本") + " " + cost)
                }
            }
            .frame(maxWidth: .infinity, minHeight: SidebarLayout.todayHeight(prefs))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    private func metric(_ label: String, value text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                caption(label)
                value(text, size: 15)
            }
            .frame(maxWidth: .infinity, minHeight: SidebarLayout.metricHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    private func caption(_ label: String) -> some View {
        Text(label).font(.system(size: 9, weight: .semibold)).tracking(0.45)
            .foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
    }

    private func value(_ label: String, size: CGFloat, weight: Font.Weight = .semibold) -> some View {
        Text(label).font(.system(size: size, weight: weight, design: .rounded))
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
    }

    private func quota(_ provider: Provider, window: QuotaWindow) -> some View {
        let ratio = MenuBarMeasure.used.fraction(for: window)
        let text = QuotaPresentation(language: l).percentage(window, measure: .used)
        return Button { open(.overview, provider: provider, quota: true) } label: {
            VStack(spacing: 5) {
                ZStack {
                    Circle().strokeBorder(.primary.opacity(0.12), lineWidth: 3)
                    Circle().inset(by: 1.5).trim(from: 0, to: ratio)
                        .stroke(quotaColor(window, provider: provider), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    ProviderMark(provider: provider, size: 29).clipShape(.circle)
                }
                .frame(width: 39, height: 39)
                value(text, size: 14)
            }
            .frame(maxWidth: .infinity, minHeight: SidebarLayout.quotaHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(provider.name + " " + text)
        .help(provider.name + " · " + l.quotaTitle(window.name))
    }

    private func open(_ page: DashboardPage, provider: Provider? = nil, quota: Bool = false) {
        model.widgetDestination = WidgetNavigation(provider: provider, quota: quota, origin: prefs.origin, page: page)
        model.page = page
        model.showDashboardFromSidebar?()
    }
}
