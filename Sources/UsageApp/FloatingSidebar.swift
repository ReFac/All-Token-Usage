import AppKit
import SwiftUI
import UsageCore

@MainActor
final class SidebarWindowController {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private var panel: NSPanel?

    func update(model: UsageAppModel) {
        let settings = model.settings.sidebar
        guard settings.isVisible, let screen = panel?.screen ?? NSScreen.main else {
            panel?.orderOut(nil)
            panel = nil
            return
        }

        let frame = screen.visibleFrame
        let metrics = [settings.showsTokens, settings.showsCost, settings.showsConversations, settings.showsSpeed].filter { $0 }.count
        let height = min(frame.height - 24, CGFloat(56 + metrics * 51 + settings.quotaProviders.count * 57))
        let width: CGFloat = 114
        let location = NSRect(x: frame.maxX - width - 9, y: frame.midY - height / 2, width: width, height: height)
        if let panel {
            panel.setFrame(location, display: true)
        } else {
            let window = Panel(contentRect: location, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
            window.title = model.language.text("All Token Usage Sidebar", "All Token Usage 侧栏")
            window.level = .floating
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = true
            window.hidesOnDeactivate = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            window.contentView = NSHostingView(rootView: FloatingSidebar(model: model))
            panel = window
            window.orderFrontRegardless()
        }
    }
}

struct SidebarSettingsView: View {
    let model: UsageAppModel
    private var l: AppLanguage { model.language }
    private var prefs: SidebarPreferences { model.settings.sidebar }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Toggle(l.text("Show floating sidebar", "显示悬浮侧栏"), isOn: preference(\.isVisible))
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
    }

    private func preference<Value>(_ key: WritableKeyPath<SidebarPreferences, Value>) -> Binding<Value> {
        Binding(get: { prefs[keyPath: key] }, set: { value in model.modifySettings { $0.sidebar[keyPath: key] = value } })
    }
}

private struct FloatingSidebar: View {
    let model: UsageAppModel
    @Environment(\.appPalette) private var palette
    @State private var spend: CostSummary?
    private var l: AppLanguage { model.language }
    private var prefs: SidebarPreferences { model.settings.sidebar }

    private struct CostKey: Equatable {
        let origin: UsageOrigin
        let revision: Int
        let interval: DateInterval?
        let exclusions: UsageSourceExclusions
    }

    var body: some View {
        let scope = prefs.origin
        let quotas = QuotaMenuData.trackedGroups(snapshot: model.snapshot, settings: model.settings, origin: scope)
        let settings = model.settings
        let costKey = prefs.showsCost ? CostKey(origin: scope, revision: model.tokenMenuRevision,
                                                interval: Calendar.current.dateInterval(of: .day, for: .now),
                                                exclusions: UsageSourceExclusions(snapshot: model.snapshot, settings: settings)) : nil
        return VStack(spacing: 6) {
            HStack {
                Button(l.text("Refresh", "刷新"), systemImage: "arrow.clockwise") { model.refresh(nil, origin: scope) }
                Spacer()
                Button(l.text("Sidebar settings", "侧栏设置"), systemImage: "gearshape") {
                    model.settingsPage = .sidebar
                    model.page = .settings
                    model.showDashboardFromSidebar?()
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .padding(.horizontal, 5)
            ScrollView {
                VStack(spacing: 5) {
                    if prefs.showsTokens {
                        metric(l.text("Today", "今日 Token"), value: MenuBarStatusLabel.todayTokens(model, compact: true, origin: scope),
                               symbol: "number") { open(.overview) }
                    }
                    if prefs.showsCost {
                        let value = spend.flatMap { value in
                            value.pricedEvents > 0 ? value.estimatedUSD.formatted(.currency(code: "USD").locale(l.locale)) : nil
                        } ?? "—"
                        metric(l.text("Est. cost", "估算成本"), value: value, symbol: "dollarsign") { open(.overview) }
                    }
                    ForEach(quotas.filter { prefs.quotaProviders.contains($0.provider) }) { group in
                        if let account = group.preferred,
                           let window = QuotaMenuData.primaryWindow(account.status, now: .now,
                                                                  preference: settings.menuBar.quotaWindowPreference) {
                            quota(group.provider, window: window)
                        }
                    }
                    if prefs.showsConversations {
                        let sessions = Set(model.activeSessions.filter { scope.includes($0.origin) }.map(\.rootKey))
                        metric(l.text("Running", "运行中"), value: String(sessions.count), symbol: "bubble.left.and.bubble.right") {
                            model.showRunningConversationsOnly = true
                            model.interface.historyProject = nil
                            model.interface.conversation = nil
                            open(.conversations)
                        }
                    }
                    if prefs.showsSpeed {
                        let value = model.sidebarOutputSpeed.flatMap { reading in
                            reading.sessions.isEmpty ? nil : reading.tokensPerSecond.formatted(.number.precision(.fractionLength(1)).locale(l.locale)) + "/s"
                        } ?? "—"
                        metric(l.text("Output", "输出速度"), value: value, symbol: "speedometer") { open(.outputSpeed) }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
        }
        .padding(8)
        .usageSurface(palette.panel, radius: 18)
        .environment(\.usageSurfaceStyle, settings.appearance(for: .sidebar))
        .environment(\.providerLogoStyle, settings.providerLogoStyle)
        .surfaceColorScheme(settings.theme(for: .sidebar))
        .task(id: costKey) {
            spend = nil
            guard let costKey, let interval = costKey.interval else { return }
            let snapshot = model.snapshot
            let work = Task.detached(priority: .utility) {
                snapshot.estimatedSpend(origin: costKey.origin, exclusions: costKey.exclusions, interval: interval)
            }
            let value = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { spend = value }
        }
    }

    private func metric(_ label: String, value: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Label(label, systemImage: symbol).font(.caption2).foregroundStyle(.secondary)
                Text(value).font(.system(.callout, design: .rounded, weight: .semibold)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.63)
            }
            .frame(maxWidth: .infinity, minHeight: 43)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    private func quota(_ provider: Provider, window: QuotaWindow) -> some View {
        let ratio = MenuBarMeasure.used.fraction(for: window)
        let text = QuotaPresentation(language: l).percentage(window, measure: .used)
        return Button { open(.overview, provider: provider, quota: true) } label: {
            HStack(spacing: 7) {
                ZStack {
                    Circle().strokeBorder(.quaternary, lineWidth: 2)
                    Circle().trim(from: 0, to: ratio).stroke(palette.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    ProviderMark(provider: provider, size: 23)
                }
                .frame(width: 33, height: 33)
                Text(text).font(.caption.weight(.semibold)).monospacedDigit().lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 46)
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
