import Charts
import SwiftUI
import UsageCore
import WidgetData

enum DashboardPage: String, CaseIterable, Codable, Hashable {
    case overview, conversations, models, outputSpeed, sources, settings

    static let usagePages: [Self] = [.overview, .conversations, .models, .outputSpeed]

    var icon: String {
        switch self {
        case .overview: "chart.xyaxis.line"
        case .conversations: "bubble.left.and.bubble.right"
        case .models: "cpu"
        case .outputSpeed: "speedometer"
        case .sources: "externaldrive.connected.to.line.below"
        case .settings: "gearshape"
        }
    }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .overview: language.text("Overview", "概览")
        case .conversations: language.text("Conversations", "对话")
        case .models: language.text("Models", "模型")
        case .outputSpeed: language.text("Output token speed", "输出 Token 速度")
        case .sources: language.text("Sources", "数据源")
        case .settings: language.text("Settings", "设置")
        }
    }
}

struct DashboardView: View {
    @Bindable var model: UsageAppModel
    @Environment(\.appPalette) private var palette
    @State private var editingRange = false
    @State private var widgetQuotaOpen: UUID?
    @State private var widgetPeriodOverride = false
    @State private var widgetHostOverride: UsageOrigin?
    @State private var widgetProviderOverride: WidgetNavigation?
    @State private var search = ""

    private var provider: Provider? {
        get {
            let selected = if let destination = widgetProviderOverride { destination.provider } else { model.interface.dashboardProvider }
            return selected.flatMap { model.settings.sourcePreference(for: $0).mode == .removed ? nil : $0 }
        }
        nonmutating set {
            widgetProviderOverride = nil
            model.interface.dashboardProvider = newValue
        }
    }
    private var providerSelection: Binding<Provider?> {
        Binding(get: { provider }, set: { provider = $0 })
    }
    private var selectedConversation: ConversationKey? {
        get { model.interface.conversation }
        nonmutating set { model.interface.conversation = newValue }
    }
    private var historyProject: HistoryProjectKey? {
        get { model.interface.historyProject }
        nonmutating set { model.interface.historyProject = newValue }
    }
    private var collapsedProjects: Set<HistoryProjectKey> {
        get { model.interface.collapsedProjects ?? [] }
        nonmutating set { model.interface.collapsedProjects = newValue.isEmpty ? nil : newValue }
    }

    private var l: AppLanguage { model.language }
    private var filters: DashboardFilters { model.settings.dashboardFilters ?? DashboardFilters() }
    private var customRange: DateInterval? { filters.customRange }
    private var window: UsageWindow {
        if widgetPeriodOverride || (filters.window == .custom && customRange == nil) { return .all }
        return filters.window
    }
    private var origin: UsageOrigin { widgetHostOverride ?? filters.origin }
    private var from: Date? { window == .custom ? customRange?.start : window.since }
    private var until: Date? { window == .custom ? customRange?.end : nil }
    private var chartEnd: Date { until.map { $0.addingTimeInterval(-0.001) } ?? Date() }
    private var customSingleDay: Bool {
        guard window == .custom, let customRange else { return false }
        return Calendar.current.isDate(customRange.start, inSameDayAs: chartEnd)
    }

    private var reportScope: DashboardScope {
        let excluded = UsageSourceExclusions(snapshot: model.snapshot, settings: model.settings)
        let calendar = Calendar.current
        return DashboardScope(provider: provider, origin: origin, window: window, from: from, until: until,
                              day: calendar.startOfDay(for: chartEnd), calendar: calendar, excluded: excluded,
                              project: widgetProviderOverride == nil ? model.interface.workspaceProject : nil)
    }

    private var remoteOrigins: [String] {
        var hosts = Set(model.snapshot.remoteOrigins)
        hosts.formUnion(model.settings.remoteHosts.map(\.destination))
        if case .remote(let host) = filters.origin { hosts.insert(host) }
        return hosts.sorted()
    }

    private func saveFilters(_ update: (inout DashboardFilters) -> Void) {
        var selection = filters
        update(&selection)
        model.modifySettings { $0.dashboardFilters = selection }
    }

    private func applyWorkspace(_ workspace: DashboardWorkspace, save: Bool) {
        var selection = model.interface
        if save {
            var workspaces = selection.workspaces ?? []
            if let index = workspaces.firstIndex(where: { $0.id == workspace.id }) { workspaces[index] = workspace }
            else { workspaces.append(workspace) }
            selection.workspaces = workspaces
        }
        selection.activeWorkspaceID = workspace.id
        selection.workspaceProject = workspace.project
        selection.dashboardProvider = workspace.provider
        selection.conversation = nil
        selection.historyProject = nil
        if selection.page == .sources || selection.page == .settings { selection.page = .overview }
        model.interface = selection
        widgetHostOverride = nil
        widgetProviderOverride = nil
        widgetPeriodOverride = false
        search = ""
        saveFilters { $0 = workspace.filters }
    }

    private func clearWorkspaceProject() {
        var selection = model.interface
        selection.workspaceProject = nil
        selection.historyProject = nil
        selection.conversation = nil
        model.interface = selection
    }

    private var usageProviders: [Provider] {
        let active = model.settings.activeSources(in: model.snapshot, matchingOrigin: origin.includes)
        let measured = model.snapshot.measuredProviders
        return active.filter {
            Provider.usageProviders.contains($0) || !SourceCatalog.quotaProviders.contains($0) || measured.contains($0)
        }
    }

    private var providerChoices: [Provider] {
        var choices = if model.page == .overview {
            model.settings.activeSources(in: model.snapshot, matchingOrigin: origin.includes)
        } else {
            usageProviders
        }
        if let provider, !choices.contains(provider) { choices.append(provider) }
        return choices
    }

    private var layoutScope: DashboardLayoutScope { provider == nil ? .overall : .provider }

    private var effectiveLayout: DashboardLayoutPreferences {
        let display = model.settings.dashboardDisplay
        let stored = display.layout(for: layoutScope)
        if display.enabled { return stored }
        var layout = DashboardLayoutPreferences()
        layout.sectionOrder = stored.sectionOrder
        return layout
    }

    private var showsCursorAccount: Bool { provider == .cursor && origin.includes(nil) && reportScope.project == nil }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 172, ideal: 208, max: 260)
        } detail: {
            Group {
                switch model.page {
                case .overview:
                    overviewReport
                case .conversations:
                    conversationReport
                case .models:
                    modelPage
                case .outputSpeed:
                    outputSpeedPage
                case .sources:
                    SourcesView(model: model)
                case .settings:
                    PreferencesView(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { DashboardBackdrop() }
            .navigationTitle(model.page.title(l))
            .toolbar {
                ToolbarItemGroup(placement: .automatic) {
                    if DashboardPage.usagePages.contains(model.page) {
                        Picker(l.text("Period", "时段"), selection: Binding(get: { window }, set: { item in
                            if item == .custom { editingRange = true }
                            else {
                                widgetPeriodOverride = false
                                saveFilters { $0.window = item }
                            }
                        })) {
                            ForEach(UsageWindow.allCases.filter { $0 != .custom || window == .custom }) { item in
                                Text(item.title(l)).tag(item)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        Button(l.text("Custom date range", "自定义日期范围"), systemImage: "calendar") { editingRange = true }
                            .labelStyle(.iconOnly)
                            .help(l.text("Choose a custom start and end time", "选择自定义起止时间"))
                        Picker(l.text("Host", "主机"), selection: Binding(get: { origin }, set: { host in
                            widgetHostOverride = nil
                            saveFilters { $0.origin = host }
                        })) {
                            Text(UsageOrigin.all.title(l)).tag(UsageOrigin.all)
                            Text(UsageOrigin.local.title(l)).tag(UsageOrigin.local)
                            ForEach(remoteOrigins, id: \.self) { host in Text(host).tag(UsageOrigin.remote(host)) }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        if model.page == .overview {
                            ProviderOrderPicker(model: model, providers: providerChoices, selection: providerSelection)
                        } else {
                            Picker(l.text("CLI", "CLI"), selection: providerSelection) {
                                Text(l.text("All CLIs", "所有 CLI")).tag(Provider?.none)
                                ForEach(providerChoices) { item in Text(item.name).tag(Optional(item)) }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }
                    }
                    if model.page == .overview {
                        Button(action: openLayoutSettings) {
                            Label(l.text("Customize layout", "自定义布局"), systemImage: "rectangle.3.group")
                        }
                        .help(l.text("Customize layout", "自定义布局"))
                    }
                    Button {
                        model.refresh()
                    } label: {
                        Label(l.text("Refresh usage", "刷新用量"), systemImage: "arrow.clockwise")
                    }
                    .keyboardShortcut("r")
                    .disabled(model.isRefreshing)
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .environment(\.locale, l.locale)
        .environment(\.providerLogoStyle, model.settings.providerLogoStyle)
        .tint(palette.accent)
        .frame(minWidth: 850, minHeight: 600)
        .sheet(isPresented: $editingRange) {
            DashboardDateRangeSheet(range: customRange, language: l) { selected in
                widgetPeriodOverride = false
                saveFilters {
                    $0.customRange = selected
                    $0.window = .custom
                }
            }
        }
        .onChange(of: model.page) { _, page in
            if page != .overview {
                widgetPeriodOverride = false
                widgetHostOverride = nil
                widgetProviderOverride = nil
            }
        }
        .onChange(of: model.widgetDestination?.id, initial: true) { _, _ in
            guard let destination = model.widgetDestination else { return }
            widgetProviderOverride = destination
            widgetHostOverride = destination.origin
            widgetPeriodOverride = true
            widgetQuotaOpen = destination.quota ? destination.id : nil
            model.widgetDestination = nil
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Group {
                    if let icon = AppIconAsset.image(for: model.settings.appIconStyle) {
                        Image(nsImage: icon)
                            .resizable()
                            .scaledToFit()
                            .scaleEffect(1 / AppIconArtwork.visibleFraction)
                            .saturation(0)
                    } else {
                        Image(systemName: "chart.bar.xaxis")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
                    }
                }
                .frame(width: 34, height: 34)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("All Token Usage").font(.headline)
                    Text(l.text("CLI activity", "CLI 活动")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 20)

            DashboardWorkspaceMenu(model: model,
                                   current: DashboardWorkspace(name: "", filters: filters, provider: provider,
                                                               project: model.interface.workspaceProject ?? historyProject),
                                   apply: applyWorkspace, clearProject: clearWorkspaceProject)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

            List(selection: $model.page) {
                Section(l.text("Usage", "用量")) {
                    ForEach(DashboardPage.usagePages) { page in
                        Label(page.title(l), systemImage: page.icon).tag(page)
                    }
                }
                Section(l.text("Manage", "管理")) {
                    ForEach([DashboardPage.sources, .settings]) { page in
                        Label(page.title(l), systemImage: page.icon).tag(page)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(palette.isDark ? .hidden : .automatic)

            Divider().padding(.horizontal, 12)
            HStack(spacing: 7) {
                Circle().fill(model.snapshot.scannedAt == nil ? Color.secondary : Color.green)
                    .frame(width: 6, height: 6)
                if let date = model.snapshot.scannedAt {
                    Text(l.text("Last scan", "上次扫描"))
                    Text(date, format: .dateTime.hour().minute()).monospacedDigit()
                } else {
                    Text(l.text("Waiting for first scan", "等待首次扫描"))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(13)
        }
        .background(palette.sidebar)
    }

    private var overviewReport: some View {
        let layout = effectiveLayout
        let scope = DashboardOverviewScope(selection: reportScope, sections: Set(layout.visibleSections(in: layoutScope)),
                                           months: calendarMonths, language: l)
        let snapshot = model.snapshot
        return PreparedUsageView(scope: scope, revision: snapshot.usageRevision, prepare: {
            try DashboardOverviewReport(scope: scope, snapshot: snapshot)
        }) { report in dashboard(report) }
    }

    private func dashboard(_ report: DashboardOverviewReport) -> some View {
        let layout = effectiveLayout
        let compact = layout.density == .compact
        let heading = provider.map { l.text("\($0.name) overview", "\($0.name) 概览") }
            ?? l.text("Usage overview", "用量概览")
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: compact ? 10 : 18) {
                    Text(heading).font(.system(size: 29, weight: .semibold))
                    if let provider, origin.includes(nil) {
                        AccountNamesView(model: model, provider: provider)
                    }
                    if window == .custom, let customRange { dateRangeSummary(customRange) }
                    if widgetQuotaOpen != nil, !layout.visibleSections(in: layoutScope).contains(.subscriptionQuota) {
                        subscriptionQuota
                    }
                    customDashboard(layout, report: report, compact: compact)
                }
                .padding(compact ? 18 : 28)
                .frame(maxWidth: 1280)
                .frame(maxWidth: .infinity)
            }
            .task(id: widgetQuotaOpen) {
                guard widgetQuotaOpen != nil else { return }
                await Task.yield()
                proxy.scrollTo(DashboardSectionID.subscriptionQuota, anchor: .top)
            }
        }
        .id(provider)
    }

    private func dateRangeSummary(_ range: DateInterval) -> some View {
        let format = Date.FormatStyle.dateTime.year().month(.abbreviated).day().hour().minute().locale(l.locale)
        return Text(range.start.formatted(format) + " – " + range.end.formatted(format))
            .font(.subheadline).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func dailyUsage(_ report: DashboardOverviewReport) -> some View {
        if let chart = report.chart {
            ProviderDailyChart(buckets: chart, language: l, hourly: customSingleDay,
                               preferences: $model.interface.dailyUsage, showsLastThirtyDays: window == .all)
                .id(window == .custom ? customRange : nil)
        }
    }

    private func openLayoutSettings() {
        model.dashboardLayoutScope = layoutScope
        model.settingsPage = .layout
        model.page = .settings
    }

    @ViewBuilder
    private func customDashboard(
        _ layout: DashboardLayoutPreferences, report: DashboardOverviewReport, compact: Bool
    ) -> some View {
        let sections = layout.visibleSections(in: layoutScope).filter { section in
            section != .cursorAccount || showsCursorAccount
        }
        if sections.isEmpty {
            ContentUnavailableView {
                Label(l.text("No dashboard sections are visible", "暂无可见的仪表盘模块"), systemImage: "rectangle.3.group")
            } actions: {
                Button(l.text("Customize layout", "自定义布局"), action: openLayoutSettings)
            }
        } else {
            let minimumWidth: CGFloat? = switch layout.columns {
            case .automatic: 760
            case .single: nil
            case .double: 570
            }
            ReorderableCardGrid(items: sections,
                                layout: DashboardSectionLayout(twoColumnMinimumWidth: minimumWidth, spacing: compact ? 10 : 16),
                                language: l, save: reorderDashboardSections) { section, handle in
                VStack(spacing: 0) {
                    if sections.count > 1 {
                        HStack {
                            Spacer()
                            handle
                        }
                        .frame(height: 18)
                        .padding(.trailing, 6)
                    }
                    dashboardSection(section, report: report)
                }
                .layoutValue(key: DashboardFullWidthSection.self, value: section.requiresDashboardWidth)
            }
            .environment(\.compactDashboardSections, compact)
        }
    }

    private func reorderDashboardSections(_ order: [DashboardSectionID]) {
        let scope = layoutScope
        let visible = Set(order)
        model.modifySettings {
            var display = $0.dashboardDisplay
            var layout = display.layout(for: scope)
            var next = order.makeIterator()
            layout.sectionOrder = layout.orderedSections(in: scope).map { section in
                visible.contains(section) ? next.next() ?? section : section
            }
            display.setLayout(layout, for: scope)
            $0.dashboardDisplay = display
        }
    }

    @ViewBuilder
    private func dashboardSection(_ section: DashboardSectionID, report: DashboardOverviewReport) -> some View {
        switch section {
        case .activitySummary:
            activitySummary(report)
        case .usageSummary:
            VStack(alignment: .leading, spacing: 14) {
                analyticsHeader(l.text("Usage summary", "用量概要"), provider: provider)
                if provider != nil {
                    providerMetrics(report)
                } else {
                    overallMetrics(report)
                }
            }
            .dashboardPanel()
        case .dailyActivity:
            activityHeatmap(report)
        case .tokenDistribution:
            TokenDistribution(totals: report.distribution, language: l)
        case .providers:
            providerCards(report.providers)
        case .dailyUsage:
            dailyUsage(report)
        case .byModel:
            UsageBreakdownPanel(title: l.text("By model", "按模型"), rows: report.models, language: l)
        case .byProject:
            UsageBreakdownPanel(title: l.text("By project", "按项目"), rows: report.projects, language: l, openProject: openProject)
        case .cursorAccount:
            cursorAccountUsage
        case .modelCosts:
            ModelCostPanel(model: model, spending: report.costs, expanded: modelCostExpansion)
        case .recentConversations:
            recentPanel(report.recent)
        case .subscriptionQuota:
            subscriptionQuota
        }
    }

    private var modelCostExpansion: Binding<Bool> {
        guard let provider else {
            return Binding(
                get: { model.interface.expandedAllModelCosts == true },
                set: { model.interface.expandedAllModelCosts = $0 }
            )
        }
        return Binding(get: { model.interface.expandedProviderModelCosts?.contains(provider) == true }, set: { expanded in
            var providers = model.interface.expandedProviderModelCosts ?? []
            if expanded { providers.insert(provider) }
            else { providers.remove(provider) }
            model.interface.expandedProviderModelCosts = providers.isEmpty ? nil : providers
        })
    }

    private var calendarMonths: Int { window == .custom ? AppSettings.activityCalendarMonthRange.upperBound : model.settings.activityCalendarMonths }

    private func activityHeatmap(_ report: DashboardOverviewReport) -> some View {
        let layout: DailyHeatmap.Layout = switch window {
        case .today: .hours
        case .week: .week
        case .month: .month
        case .custom where customSingleDay: .hours
        case .all, .custom: .calendar
        }
        return DailyHeatmap(records: report.activityRecords, activity: report.activity, language: l, since: from,
                            through: chartEnd, layout: layout, months: calendarMonths, revision: report.revision)
    }

    private func activitySummary(_ report: DashboardOverviewReport) -> some View {
        return LazyVGrid(columns: metricColumns(3), spacing: 10) {
            metric(l.text("Conversations", "对话"), number(report.conversationCount), "bubble.left.and.bubble.right", .indigo)
            metric(l.text("Models", "模型"), number(report.modelCount), "cpu", .purple)
            metric(l.text("Usage events", "用量事件"), number(report.eventCount), "waveform.path", .teal)
        }
    }

    private func overallMetrics(_ report: DashboardOverviewReport) -> some View {
        let summary = report.summary
        return LazyVGrid(columns: metricColumns(2), spacing: 10) {
            metric(l.text("Total tokens", "Token 总量"), summary.total.displayText(l.locale), "number", .indigo)
            metric(l.text("Est. API cost", "预估 API 成本"), model.costText(summary.cost), "dollarsign", .teal)
            metric(l.text("Active days", "活跃天数"), number(report.activeDays), "calendar", .blue)
            metric(l.text("Cache hit rate", "缓存命中率"), cacheRate(summary), "archivebox", .purple).help(cacheRateHelp)
        }
    }

    private var subscriptionQuota: some View {
        let groups = QuotaMenuData.trackedGroups(snapshot: model.snapshot, settings: model.settings, origin: origin)
        return DashboardQuotaPanel(
            model: model, origin: origin,
            accounts: groups.filter { provider == nil || $0.provider == provider }.flatMap(\.rows),
            measure: Binding(get: { model.settings.menuBar.measure }, set: { value in
                model.modifySettings { $0.menuBar.measure = value }
            })
        )
        .id(DashboardSectionID.subscriptionQuota)
    }

    private var cursorAccountUsage: some View {
        CursorAccountUsageView(model: model, since: window == .custom ? from : window.sinceUTC, until: until)
    }

    private func providerMetrics(_ report: DashboardOverviewReport) -> some View {
        let summary = report.summary
        return LazyVGrid(columns: metricColumns(3), spacing: 10) {
            metric(l.text("Input tokens", "输入 Token"), summary.input.displayText(l.locale), "arrow.down.left", .blue)
            metric(l.text("Output tokens", "输出 Token"), summary.output.displayText(l.locale), "arrow.up.right", .teal)
            metric(l.text("Cache tokens", "缓存 Token"), summary.cacheTokens.displayText(l.locale), "archivebox", .orange)
            metric(l.text("Cache hit rate", "缓存命中率"), cacheRate(summary), "scope", .green).help(cacheRateHelp)
            metric(l.text("Reasoning tokens", "推理 Token"), summary.reasoning.displayText(l.locale), "sparkle", .purple)
            metric(l.text("Conversations / events", "对话 / 事件"), number(report.conversationCount) + " / " + number(report.eventCount), "bubble.left.and.bubble.right", .indigo)
            metric(l.text("Est. API cost", "预估 API 成本"), model.costText(summary.cost), "dollarsign", .teal)
        }
    }

    private func analyticsHeader(_ title: String, provider cli: Provider? = nil) -> some View {
        HStack(spacing: 9) {
            if let cli { ProviderMark(provider: cli) }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                if let date = model.snapshot.scannedAt {
                    HStack(spacing: 4) {
                        Text(l.text("Updated", "更新于"))
                        Text(date, format: .dateTime.month(.abbreviated).day().hour().minute())
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button {
                model.refresh(cli)
            } label: {
                Label(l.text("Refresh usage", "刷新用量"), systemImage: "arrow.clockwise").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .disabled(model.isRefreshing)
        }
    }

    private func providerCards(_ grouped: [Provider: ProviderCardData]) -> some View {
        let sources = usageProviders.map { provider in
            grouped[provider] ?? ProviderCardData(provider: provider, records: [], pricing: PricingCatalog())
        }
        let maximum = sources.map(\.summary.total.sum).max() ?? 0
        let byProvider = Dictionary(uniqueKeysWithValues: sources.map { ($0.provider, $0) })
        let peers = sources.map(\.provider)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(l.text("CLI providers", "CLI 提供方")).font(.headline)
                Spacer()
                let available = sources.filter(\.hasData).count
                Text(l.text("\(number(available)) with data", "\(number(available)) 个有数据"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ReorderableProviderCards(model: model, providers: peers, minimumCardWidth: 282) { provider, handle in
                if let source = byProvider[provider] {
                    VStack(alignment: .leading, spacing: 9) {
                        Button {
                            self.provider = source.provider
                        } label: {
                            providerCard(source, maximum: maximum, reservesHandle: peers.count > 1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(l.text("Opens the CLI overview", "打开该 CLI 的概览"))
                        .contextMenu { ProviderMoveActions(provider: source.provider, peers: peers, model: model, preserveHidden: true) }
                        if origin.includes(nil) {
                            AccountNamesView(model: model, provider: source.provider)
                        }
                    }
                    .dashboardPanel(inset: 12)
                    .overlay(alignment: .topTrailing) {
                        if peers.count > 1 { handle.padding(.top, 12).padding(.trailing, 26) }
                    }
                }
            }
        }
    }

    private func providerCard(_ source: ProviderCardData, maximum: Int64, reservesHandle: Bool) -> some View {
        let cli = source.provider
        let tint = providerColor(cli)
        let hasData = source.hasData
        let isPolling = model.settings.polling(for: cli).usageSeconds != nil
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProviderMark(provider: cli)
                Text(cli.name).font(.headline)
                Spacer(minLength: 4)
                if reservesHandle { Color.clear.frame(width: 28, height: 26).accessibilityHidden(true) }
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            HStack(spacing: 7) {
                Circle().fill(hasData ? tint : Color.secondary.opacity(0.45)).frame(width: 6, height: 6)
                Text(hasData ? l.text("Data available", "有用量数据") : l.text("No usage data", "暂无用量"))
                Text("·").accessibilityHidden(true)
                Text(isPolling ? l.text("Polling on", "已启用检测") : l.text("Polling off", "已关闭检测"))
            }
            .font(.caption).foregroundStyle(.secondary)

            LabeledContent(l.text("Tokens", "Token 数"), value: source.summary.total.displayText(l.locale))
            LabeledContent(l.text("Est. API cost", "预估 API 成本"), value: model.costText(source.summary.cost))
            Capsule().fill(.quaternary)
                .overlay(alignment: .leading) {
                    GeometryReader { geometry in
                        let share = maximum > 0 ? Double(source.summary.total.sum) / Double(maximum) : 0
                        Capsule().fill(tint).frame(width: geometry.size.width * share)
                    }
                }
                .frame(height: 4)
                .accessibilityHidden(true)
        }
        .font(.caption.monospacedDigit())
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }

    private func cacheRate(_ summary: UsageSummary) -> String {
        summary.cacheHitRate?.formatted(.percent.precision(.fractionLength(0...1)).locale(l.locale)) ?? "—"
    }

    private var cacheRateHelp: String {
        l.text("Cached input divided by input for requests that report both counts.",
               "仅对同时报告输入与缓存命中的请求计算命中率。")
    }

    private func number(_ value: Int) -> String { value.formatted(.number.locale(l.locale)) }

    private func metricColumns(_ count: Int) -> [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: count)
    }

    private func recentPanel(_ items: [RecentConversationRow]) -> some View {
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(l.text("Recent conversations", "最近对话")).font(.headline)
                Spacer(minLength: 4)
                Button(l.text("View all", "查看全部")) {
                    search = ""
                    selectProject(nil)
                    model.page = .conversations
                }
                    .buttonStyle(.link)
            }
            if items.isEmpty {
                Text(l.text("No recent conversations.", "暂无最近对话。")).foregroundStyle(.secondary)
            } else {
                RecentConversationRows(rows: items, language: l, openProject: openProject) { item in
                    openProject(item.project)
                    selectedConversation = item.id
                }
            }
        }
        .dashboardPanel()
    }

    private var conversationReport: some View {
        let scope = reportScope
        let snapshot = model.snapshot
        return PreparedUsageView(scope: scope, revision: snapshot.usageRevision, prepare: {
            HistoryReport(scope: scope, snapshot: snapshot)
        }) { report in conversations(report) }
    }

    private func conversations(_ report: HistoryReport) -> some View {
        let projects = report.projects
        let project = historyProject.flatMap { key in projects.first { $0.id == key } }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = project.map { [$0] } ?? projects
        let groups = query.isEmpty ? candidates : HistoryProjectGroup.group(candidates.flatMap { group in
            group.conversations.filter { $0.matchesHistory(query, language: l, modelNames: report.models[$0.id] ?? []) }
        })
        let selected = selectedConversation.flatMap { key in
            groups.lazy.flatMap(\.conversations).first { $0.id == key || $0.members.contains(key) }
        }
        return VStack(alignment: .leading, spacing: 14) {
            pageHeading(l.text("Conversations", "对话"),
                        subtitle: l.text("Browse by project and inspect usage for each conversation and its child threads.",
                                         "按项目浏览，查看对话及子会话的 Token 用量。"))
                .padding(.horizontal, 28)
                .padding(.top, 28)
            if window == .custom, let customRange { dateRangeSummary(customRange).padding(.horizontal, 28) }
            HStack(spacing: 0) {
                historyList(projects: projects, visible: groups, filter: project?.id, models: report.models)
                    .frame(minWidth: 240, idealWidth: 295, maxWidth: 320)
                Divider()
                if let selected {
                    conversationDetail(selected, report: report).id(selected.id)
                } else if let project {
                    projectDetail(project, report: report).id(project.id)
                } else {
                    ContentUnavailableView(l.text("Select a project or conversation", "选择项目或对话"), systemImage: "bubble.left")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .usageSurface(palette.panel)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border, lineWidth: 1) }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
        }
    }

    private func historyList(
        projects: [HistoryProjectGroup], visible: [HistoryProjectGroup], filter: HistoryProjectKey?, models: [ConversationKey: [String]]
    ) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(l.text("Search conversations", "搜索对话"), text: $search).textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button(l.text("Clear search", "清除搜索"), systemImage: "xmark.circle.fill") { search = "" }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                .padding(9)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))

                if projects.count > 1 || filter != nil {
                    Picker(l.text("Project", "项目"), selection: Binding(get: { filter }, set: { project in
                        selectProject(project)
                    })) {
                        Text(l.text("All projects", "所有项目")).tag(HistoryProjectKey?.none)
                        ForEach(projects) { entry in
                            Text(entry.id.filterTitle(l)).tag(Optional(entry.id))
                        }
                    }
                    .controlSize(.small)
                }
            }
            .padding(10)

            if visible.isEmpty {
                ContentUnavailableView(l.text("No conversations found", "未找到对话"), systemImage: "bubble.left.and.bubble.right")
                    .frame(maxHeight: .infinity)
            } else {
                List(selection: $model.interface.conversation) {
                    ForEach(visible) { project in
                        projectHeader(project)
                            .listRowSeparator(.hidden)
                            .listRowInsets(.trailing, 23)
                        if projectExpansion(project.id).wrappedValue {
                            ForEach(project.conversations) { item in
                                historyRow(item, names: models[item.id] ?? []).padding(.leading, 20)
                                    .listRowInsets(.trailing, 23)
                                    .tag(item.id)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(palette.isDark ? .hidden : .automatic)
            }
        }
    }

    private func projectHeader(_ project: HistoryProjectGroup) -> some View {
        let expansion = projectExpansion(project.id)
        let isSelected = historyProject == project.id
        let count = number(project.conversations.count)
        let conversationCount = l.text(project.conversations.count == 1 ? "1 conversation" : "\(count) conversations", "\(count) 个对话")
        let label = [project.id.title(l), project.id.origin, conversationCount].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 7) {
            Button {
                expansion.wrappedValue.toggle()
            } label: {
                Image(systemName: expansion.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 14, height: 22)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(expansion.wrappedValue ? l.text("Collapse project", "折叠项目") : l.text("Expand project", "展开项目"))
            Button {
                selectProject(isSelected ? nil : project.id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isSelected ? "folder.fill" : "folder")
                        .foregroundStyle(isSelected ? palette.accent : .secondary).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(project.id.title(l)).font(.caption.weight(.semibold)).lineLimit(1)
                        if let origin = project.id.origin {
                            Text(origin).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 3)
                    Text(count).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(project.id.filterTitle(l))
            .accessibilityLabel(label)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityHint(isSelected ? l.text("Clears the project selection", "取消选择此项目")
                : l.text("Shows the project's token usage and conversations", "查看此项目的 Token 用量及对话"))
        }
    }

    private func openProject(_ key: HistoryProjectKey) {
        search = ""
        selectedConversation = nil
        selectProject(key)
        collapsedProjects.remove(key)
        model.page = .conversations
    }

    private func selectProject(_ key: HistoryProjectKey?) {
        if historyProject != key {
            selectedConversation = nil
            historyProject = key
            if let key { collapsedProjects.remove(key) }
        }
    }

    private func projectExpansion(_ key: HistoryProjectKey) -> Binding<Bool> {
        return Binding(get: { !collapsedProjects.contains(key) }, set: { expanded in
            if expanded { collapsedProjects.remove(key) }
            else { collapsedProjects.insert(key) }
        })
    }

    private func projectDetail(_ project: HistoryProjectGroup, report: HistoryReport) -> some View {
        let pricing = report.pricing
        return PreparedUsageView(scope: reportScope, revision: report.revision, prepare: {
            UsageDetailReport(project.conversations.flatMap(\.records), pricing: pricing)
        }) { detail in projectDetailPage(project, detail: detail) }
    }

    private func projectDetailPage(_ project: HistoryProjectGroup, detail: UsageDetailReport) -> some View {
        let count = number(project.conversations.count)
        let countText = project.conversations.count == 1
            ? l.text("1 conversation", "1 个对话")
            : l.text("\(count) conversations", "\(count) 个对话")
        return ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                Text(project.id.title(l)).font(.title2.weight(.semibold)).textSelection(.enabled)
                Label(project.id.filterTitle(l), systemImage: "folder")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Label(countText, systemImage: "bubble.left.and.bubble.right")
                    .font(.caption).foregroundStyle(.secondary)
                Text(l.text("Project token usage", "项目 Token 用量")).font(.headline)
                countBreakdown(detail.summary)
                Text(l.text("Model breakdown", "按模型统计")).font(.headline)
                ModelUsageTable(model: model, entries: detail.models)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func historyRow(_ item: ConversationUsage, names: [String]) -> some View {
        Button { selectedConversation = item.id } label: {
            HStack(spacing: 7) {
                ProviderMark(provider: item.id.provider, size: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.displayTitle(l)).fontWeight(.medium).lineLimit(1)
                    Text([item.providerLabel, item.displayModel(l, names: names)].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        .help(names.joined(separator: ", "))
                }
                Spacer(minLength: 0)
                if let latest = item.latest {
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(latest, format: .dateTime.month(.abbreviated).day())
                        Text(latest, format: .dateTime.hour().minute())
                    }
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    .help(latest.formatted(.dateTime.year().month().day().hour().minute().locale(l.locale)))
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.displayTitle(l))
    }

    private func conversationSource(_ item: ConversationUsage) -> String {
        [item.providerLabel, item.id.origin].compactMap { $0 }.joined(separator: " · ")
    }

    private func conversationDetail(_ item: ConversationUsage, report: HistoryReport) -> some View {
        let pricing = report.pricing
        let hasChildren = item.members.contains { $0 != item.id }
        return PreparedUsageView(scope: reportScope, revision: report.revision, prepare: {
            UsageDetailReport(item.records, pricing: pricing, withMembers: hasChildren || item.isUnlinkedReviewGroup)
        }) { detail in conversationDetailPage(item, detail: detail, hasChildren: hasChildren, inventory: report.titles) }
    }

    private func conversationDetailPage(_ item: ConversationUsage, detail: UsageDetailReport, hasChildren: Bool,
                                        inventory: [ConversationKey: ConversationInventoryEntry]) -> some View {
        return ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                HStack {
                    ProviderMark(provider: item.id.provider)
                    Text(conversationSource(item))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let latest = item.latest {
                        Text(latest, format: .dateTime.year().month().day().hour().minute()).foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                Text(item.displayTitle(l)).font(.title2.weight(.semibold)).textSelection(.enabled)
                if let project = item.project {
                    Button { openProject(HistoryProjectKey(item)) } label: {
                        Label(project, systemImage: "folder").font(.caption)
                    }
                    .buttonStyle(.plain).foregroundStyle(palette.accent)
                    .accessibilityHint(l.text("Shows the project's token usage and conversations", "查看此项目的 Token 用量及对话"))
                }
                if !item.isUnlinkedReviewGroup {
                    Text(item.id.conversationID).font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                if item.records.isEmpty {
                    Label(l.text("Token counts unavailable", "暂无 Token 计数"), systemImage: "number")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                } else {
                    if hasChildren {
                        Text(l.text("Group token usage", "本组 Token 用量")).font(.headline)
                    }
                    countBreakdown(detail.summary)
                    Text(l.text("Model breakdown", "按模型统计")).font(.headline)
                    ModelUsageTable(model: model, entries: detail.models)
                }
                if hasChildren || item.isUnlinkedReviewGroup {
                    historyMembers(item, details: detail.members, metadata: inventory)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func historyMembers(_ item: ConversationUsage, details: [ConversationKey: UsageDetailReport],
                                metadata: [ConversationKey: ConversationInventoryEntry]) -> some View {
        return VStack(alignment: .leading, spacing: 9) {
            Text(item.isUnlinkedReviewGroup ? l.text("Review threads", "审核会话") : l.text("Parent and child threads", "主会话与子会话"))
                .font(.headline)
            ForEach(item.members, id: \.self) { key in
                let detail = details[key]
                let actualTitle = metadata[key]?.title ?? detail?.title
                let label = item.isUnlinkedReviewGroup ? l.text("Automatic review", "自动审核") : key == item.id
                    ? l.text("Parent conversation", "主会话") : l.text("Child conversation", "子会话")
                historyMember(key, title: actualTitle, label: label, detail: detail)
            }
        }
    }

    private func historyMember(_ key: ConversationKey, title: String?, label: String, detail: UsageDetailReport?) -> some View {
        DisclosureGroup {
            if detail == nil {
                Text(l.text("Token counts unavailable", "暂无 Token 计数"))
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 8)
            } else if let detail {
                VStack(alignment: .leading, spacing: 9) {
                    countBreakdown(detail.summary)
                    ModelUsageTable(model: model, entries: detail.models)
                }
                .padding(.top, 8)
            }
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title ?? label).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text(key.conversationID).font(.system(.caption2, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(key.conversationID)
                }
                Spacer(minLength: 3)
                if let summary = detail?.summary {
                    Text(summary.total.displayText(l.locale))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityLabel(l.text("Total tokens", "总 Token") + " " + summary.total.displayText(l.locale))
                }
            }
        }
        .dashboardPanel(inset: 10)
    }

    private var modelPage: some View {
        let scope = reportScope
        let snapshot = model.snapshot
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                pageHeading(l.text("Model usage", "模型用量"),
                            subtitle: l.text("Compare tokens, cache hit rate, and estimated API cost by model.", "按模型比较 Token 用量、缓存命中率和预估 API 成本。"))
                if window == .custom, let customRange { dateRangeSummary(customRange) }
                PreparedUsageView(scope: scope, revision: snapshot.usageRevision, prepare: {
                    ModelUsageRow.group(scope.records(in: snapshot), pricing: snapshot.pricing)
                }) { rows in ModelUsageTable(model: model, entries: rows) }
            }
            .padding(28)
            .frame(maxWidth: 1280)
            .frame(maxWidth: .infinity)
        }
    }

    private var outputSpeedPage: some View {
        let scope = reportScope
        let snapshot = model.snapshot
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                pageHeading(DashboardPage.outputSpeed.title(l),
                            subtitle: l.text("Recorded output tokens per minute, measured when usage is logged.",
                                             "按用量记录时间统计每分钟的输出 Token。"))
                LiveOutputSpeedPanel(model: model, provider: provider, origin: origin, project: scope.project)
                if window == .custom, let customRange { dateRangeSummary(customRange) }
                PreparedUsageView(scope: scope, revision: snapshot.usageRevision, prepare: {
                    OutputTokenSpeed(scope.records(in: snapshot))
                }) { speed in OutputTokenSpeedView(speed: speed, language: l) }
            }
            .padding(28)
            .frame(maxWidth: 1280)
            .frame(maxWidth: .infinity)
        }
    }

    private func countBreakdown(_ summary: UsageSummary) -> some View {
        ModelUsageMetrics(summary: summary, cost: model.costText(summary.cost), language: l)
    }

    private func metric(_ label: String, _ value: String, _ icon: String, _ tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint).frame(width: 31, height: 31)
                .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(value).font(.system(size: 18, weight: .semibold, design: .monospaced))
                    .lineLimit(1).minimumScaleFactor(0.62).textSelection(.enabled).help(value)
                Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.78)
            }
        }
        .dashboardPanel(inset: 11)
        .accessibilityElement(children: .combine)
    }
}

extension DashboardPage: Identifiable { var id: Self { self } }

extension UsageWindow {
    var since: Date? {
        since(in: .current)
    }

    var sinceUTC: Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return since(in: calendar)
    }

    private func since(in calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: Date())
        switch self {
        case .all, .custom: return nil
        case .today: return today
        case .week: return calendar.date(byAdding: .day, value: -6, to: today)
        case .month: return calendar.date(byAdding: .day, value: -29, to: today)
        }
    }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .all: language.text("All time", "全部时间")
        case .today: language.text("Today", "今天")
        case .week: language.text("Last 7 days", "最近 7 天")
        case .month: language.text("Last 30 days", "最近 30 天")
        case .custom: language.text("Custom date range…", "自定义日期范围…")
        }
    }
}

private struct ModelCostPanel: View {
    let model: UsageAppModel
    let spending: [ModelSpend]
    @Binding var expanded: Bool

    private let initialCount = 3
    private var l: AppLanguage { model.language }

    var body: some View {
        let all = spending
        let remaining = all.count - initialCount
        VStack(alignment: .leading, spacing: 12) {
            Text(l.text("Estimated cost by model", "各模型预估成本")).font(.headline)
            if all.isEmpty {
                Text(l.text("No model usage for this period.", "此时段暂无模型用量。"))
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Text(l.text("Model", "模型")).frame(maxWidth: .infinity, alignment: .leading)
                    Text(l.text("Last used", "最近使用")).frame(width: 128, alignment: .trailing)
                    Text(l.text("Est. API cost", "预估 API 成本")).frame(width: 120, alignment: .trailing)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

                ForEach(all.prefix(expanded ? all.count : initialCount)) { item in
                    Divider()
                    spendRow(item)
                }

                if remaining > 0 {
                    Button {
                        expanded.toggle()
                    } label: {
                        Label(expansionTitle(remaining), systemImage: expanded ? "chevron.up" : "chevron.down")
                    }
                    .buttonStyle(.link)
                }
            }
        }
        .dashboardPanel()
    }

    private func spendRow(_ item: ModelSpend) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.id.name ?? l.text("Unknown model", "未知模型")).fontWeight(.medium)
                Text([item.providers, item.id.vendor].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Group {
                if let lastUsed = item.latest {
                    Text(lastUsed, format: .dateTime.month(.abbreviated).day().hour().minute())
                } else {
                    Text("—")
                }
            }
            .foregroundStyle(.secondary)
            .frame(width: 128, alignment: .trailing)

            Text(model.costText(item.cost))
                .fontWeight(.medium).monospacedDigit()
                .frame(width: 120, alignment: .trailing)
                .textSelection(.enabled)
        }
    }

    private func expansionTitle(_ remaining: Int) -> String {
        if expanded { return l.text("Show fewer models", "收起模型") }
        if remaining == 1 { return l.text("Show 1 more model", "展开另 1 个模型") }
        let count = remaining.formatted(.number.locale(l.locale))
        return l.text("Show \(count) more models", "展开另 \(count) 个模型")
    }
}

enum TokenSeries: String, CaseIterable, Codable, Identifiable {
    case input, output, cache, reasoning

    var id: Self { self }

    var color: Color {
        switch self {
        case .input: .blue
        case .output: .teal
        case .cache: .orange
        case .reasoning: .purple
        }
    }

    func title(_ l: AppLanguage) -> String {
        switch self {
        case .input: l.text("Input", "输入")
        case .output: l.text("Output", "输出")
        case .cache: l.text("Cache", "缓存")
        case .reasoning: l.text("Reasoning", "推理")
        }
    }

    func explanation(_ l: AppLanguage) -> String {
        switch self {
        case .input: l.text("Input excluding reported cache tokens", "扣除已报告缓存量的输入 Token")
        case .output: l.text("Output excluding reported reasoning tokens", "扣除已报告推理量的输出 Token")
        case .cache: l.text("Reported cache reads and writes", "已报告的缓存读取与写入量")
        case .reasoning: l.text("Reported reasoning output", "已报告的推理输出量")
        }
    }

    func count(_ tokens: TokenCounts) -> Double? {
        let cache = tokens.cachedInput != nil || tokens.cacheWrite != nil
            ? Double(tokens.cachedInput ?? 0) + Double(tokens.cacheWrite ?? 0) : nil
        let reasoning = tokens.reasoning.map(Double.init)
        switch self {
        case .input: return tokens.input.map { max(0, Double($0) - (cache ?? 0)) }
        case .output: return tokens.output.map { max(0, Double($0) - (reasoning ?? 0)) }
        case .cache: return cache
        case .reasoning: return reasoning
        }
    }
}

private struct ProviderDailyChart: View {
    let buckets: UsageChartBuckets
    let language: AppLanguage
    let showsLastThirtyDays: Bool
    @State private var localPreferences = DailyUsagePreferences()
    private let preferences: Binding<DailyUsagePreferences>?
    private let initialHourly: Bool
    @Environment(\.compactDashboardSections) private var compact

    init(
        buckets: UsageChartBuckets, language: AppLanguage, hourly: Bool = false,
        preferences: Binding<DailyUsagePreferences>? = nil, showsLastThirtyDays: Bool = false
    ) {
        self.buckets = buckets
        self.language = language
        self.preferences = preferences
        self.showsLastThirtyDays = showsLastThirtyDays
        initialHourly = hourly
    }

    private var selection: Binding<DailyUsagePreferences> { preferences ?? $localPreferences }
    private var hourly: Bool { selection.wrappedValue.hourly ?? initialHourly }
    private var visible: Set<TokenSeries> { selection.wrappedValue.visible ?? Set(TokenSeries.allCases) }

    private struct Segment: Identifiable {
        let interval: DateInterval
        let series: TokenSeries
        let baseline: Double
        let tokens: Double
        var id: String { "\(interval.start.timeIntervalSinceReferenceDate):\(series.rawValue)" }
    }

    private func segments() -> [Segment] {
        let visible = visible
        let selectedSeries = TokenSeries.allCases.filter { visible.contains($0) }
        return (hourly ? buckets.hourly : buckets.daily).flatMap { interval, amounts in
            var baseline = 0.0
            return selectedSeries.compactMap { series -> Segment? in
                guard let amount = amounts[series] else { return nil }
                let segment = Segment(interval: interval, series: series, baseline: baseline, tokens: amount)
                baseline += amount
                return segment
            }
        }
    }

    var body: some View {
        let grouping = buckets.grouping
        let values = segments()
        let singleDay = grouping.domain.end == Calendar.current.dateInterval(of: .day, for: grouping.domain.start)?.end
        let hourTicks = hourly ? grouping.hoursOfSingleDay.enumerated().compactMap { index, interval in
            index.isMultiple(of: 4) ? interval.start : nil
        } : []
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(hourly ? language.text("Hourly token usage", "每小时 Token 用量") : language.text("Daily token usage", "每日 Token 用量")).font(.headline)
                if showsLastThirtyDays {
                    Text(language.text("Last 30 days", "最近 30 天"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker(language.text("Group by", "汇总粒度"), selection: Binding(
                    get: { hourly }, set: { selection.wrappedValue.hourly = $0 }
                )) {
                    Text(language.text("Day", "天")).tag(false)
                    Text(language.text("Hour", "小时")).tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if values.isEmpty {
                let label = visible.isEmpty ? language.text("Select a token series", "选择 Token 类别")
                    : language.text("No recorded token activity", "暂无 Token 用量记录")
                ContentUnavailableView(label, systemImage: "chart.bar.xaxis").frame(height: compact ? 155 : 185)
            } else {
                Chart(values) { segment in
                    RectangleMark(
                        xStart: .value(language.text("Interval start", "时段开始"), segment.interval.start),
                        xEnd: .value(language.text("Interval end", "时段结束"), segment.interval.end),
                        yStart: .value(language.text("Tokens", "Token 数"), segment.baseline),
                        yEnd: .value(language.text("Tokens", "Token 数"), segment.baseline + segment.tokens)
                    )
                        .foregroundStyle(by: .value(language.text("Token category", "Token 类别"), segment.series.rawValue))
                        .accessibilityLabel(segmentLabel(segment))
                        .accessibilityValue(segment.tokens.formatted(.number.locale(language.locale)) + " Token")
                }
                .chartForegroundStyleScale(domain: TokenSeries.allCases.map(\.rawValue), range: TokenSeries.allCases.map(\.color))
                .chartXScale(domain: grouping.domain.start...grouping.domain.end)
                .chartXAxis {
                    if !hourTicks.isEmpty {
                        AxisMarks(values: hourTicks) {
                            AxisGridLine()
                            AxisTick()
                            AxisValueLabel(format: .dateTime.hour().locale(language.locale))
                        }
                    } else if !hourly && singleDay {
                        AxisMarks(values: [grouping.domain.start]) {
                            AxisGridLine()
                            AxisTick()
                            AxisValueLabel(format: .dateTime.month(.abbreviated).day().locale(language.locale))
                        }
                    } else if !hourly {
                        AxisMarks(values: .automatic(desiredCount: 6)) {
                            AxisGridLine()
                            AxisTick()
                            AxisValueLabel(format: .dateTime.month(.abbreviated).day().locale(language.locale))
                        }
                    } else {
                        AxisMarks(values: .automatic(desiredCount: 6))
                    }
                }
                .chartLegend(.hidden)
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine()
                        AxisTick()
                        if let tokens = value.as(Double.self) {
                            AxisValueLabel { Text(TokenCountDisplay.compact(tokens)) }
                        }
                    }
                }
                .frame(height: compact ? 180 : 210)
            }
            HStack(spacing: 7) {
                ForEach(TokenSeries.allCases) { series in
                    seriesToggle(series)
                }
            }
        }
        .dashboardPanel()
    }

    private func segmentLabel(_ segment: Segment) -> String {
        let category = segment.series.title(language)
        let day = segment.interval.start.formatted(.dateTime.year().month().day().locale(language.locale))
        guard hourly else { return category + " · " + day }
        let time = Date.FormatStyle.dateTime.hour().minute().timeZone(.specificName(.short)).locale(language.locale)
        let interval = segment.interval.start.formatted(time) + "–" + segment.interval.end.formatted(time)
        return category + " · " + day + " · " + interval
    }

    private func seriesToggle(_ series: TokenSeries) -> some View {
        let selected = visible.contains(series)
        return Button {
            var enabled = visible
            if selected { enabled.remove(series) }
            else { enabled.insert(series) }
            selection.wrappedValue.visible = enabled
        } label: {
            HStack(spacing: 6) {
                Circle().fill(selected ? series.color : .clear)
                    .overlay { Circle().strokeBorder(series.color, lineWidth: 1.2) }
                    .frame(width: 7, height: 7)
                Text(series.title(language)).font(.caption.weight(.medium))
            }
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .padding(.vertical, 6).padding(.horizontal, 9)
            .background(series.color.opacity(selected ? 0.16 : 0.04), in: Capsule())
            .overlay { Capsule().strokeBorder(series.color.opacity(selected ? 0.25 : 0.12), lineWidth: 1) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(selected ? language.text("Visible", "显示") : language.text("Hidden", "隐藏"))
        .help(series.explanation(language))
    }
}

private struct DailyHeatmap: View {
    enum Layout: Equatable { case hours, week, month, calendar }

    let records: [UsageRecord]
    let activity: [Date: MeasuredCount]
    let language: AppLanguage
    let since: Date?
    let through: Date
    let layout: Layout
    let months: Int
    @State private var selected: ActivityPeriod?

    private struct ActivityPeriod: Identifiable {
        let interval: DateInterval
        var id: DateInterval { interval }
    }

    var body: some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: through)
        let calendarStart = UsageTimeGrouping.activityCalendarStart(months: months, through: through, calendar: calendar)
        let earliest = min(today, max(calendarStart, since.map { calendar.startOfDay(for: $0) } ?? calendarStart))
        let grouping = UsageTimeGrouping(timestamps: [], start: earliest, end: through, calendar: calendar)
        let maximum = activity.values.lazy.filter { !$0.overflowed }.map(\.sum).max() ?? 0
        let levels = activity.mapValues { tintLevel($0, maximum: maximum) }

        VStack(alignment: .leading, spacing: 8) {
            Text(layout == .hours ? language.text("Hourly activity", "每小时活动") : language.text("Daily activity", "每日活动"))
                .font(.headline)
            if layout == .calendar {
                calendarGrid(calendar, earliest: earliest, today: today, levels: levels, activity: activity)
            } else {
                let intervals = layout == .hours ? grouping.hoursOfSingleDay : days(in: grouping, calendar: calendar)
                periodGrid(intervals, levels: levels, activity: activity)
            }
            HStack(spacing: 3) {
                Spacer()
                Text(language.text("Less", "少"))
                ForEach(0..<5) { index in
                    RoundedRectangle(cornerRadius: 2).fill(ActivityCalendarGrid.color(level: index)).frame(width: 10, height: 10)
                }
                Text(language.text("More", "多"))
            }.font(.caption2).foregroundStyle(.secondary)
        }
        .dashboardPanel(inset: 12)
        .sheet(item: $selected) { period in
            let interval = period.interval
            PreparedUsageView(scope: interval, revision: revision, prepare: {
                try ActivityDetail(records: records, interval: interval)
            }) { detail in
                activityDetail(detail, interval: interval)
            }
            .frame(minWidth: 440, idealWidth: 550, minHeight: 150)
        }
    }

    let revision: Int?

    private struct ActivityDetail: Sendable {
        let buckets: UsageChartBuckets
        let counts: [Provider: MeasuredCount]
        let events: Int

        init(records: [UsageRecord], interval: DateInterval) throws {
            let rows = records.filter { row in row.timestamp.map { $0 >= interval.start && $0 < interval.end } == true }
            events = rows.count
            buckets = try UsageChartBuckets(records: rows, start: interval.start, end: interval.start)
            counts = Dictionary(grouping: rows, by: \.provider).mapValues { UsageSummary($0, pricing: PricingCatalog()).total }
        }
    }

    private func activityDetail(_ detail: ActivityDetail, interval: DateInterval) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(periodLabel(interval.start)).font(.title2.bold())
                Spacer()
                Button(language.text("Done", "完成")) { selected = nil }.keyboardShortcut(.cancelAction)
            }
            Text(language.text("Usage events", "用量事件") + " · " + detail.events.formatted(.number.locale(language.locale)))
            if detail.events == 0 {
                ContentUnavailableView(emptyPeriod, systemImage: "calendar")
            } else {
                ProviderDailyChart(buckets: detail.buckets, language: language, hourly: true)
                ForEach(Provider.allCases) { provider in
                    if let total = detail.counts[provider] {
                        LabeledContent(provider.name, value: total.displayText(language.locale) + " Token")
                    }
                }
            }
        }.padding(22)
    }

    private func calendarGrid(
        _ calendar: Calendar, earliest: Date, today: Date, levels: [Date: Int], activity: [Date: MeasuredCount]
    ) -> some View {
        let first = calendar.dateInterval(of: .weekOfYear, for: earliest)?.start ?? earliest
        return HStack(alignment: .bottom, spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(0..<7) { offset in
                    let date = calendar.date(byAdding: .day, value: offset, to: first) ?? first
                    Text(offset % 2 == 1 ? date.formatted(.dateTime.weekday(.narrow).locale(language.locale)) : " ")
                        .font(.system(size: 9)).foregroundStyle(.secondary).frame(height: 12)
                }
            }
            ActivityCalendarGrid(
                calendar: calendar, language: language, first: first, earliest: earliest, today: today,
                levels: levels, label: { tooltip($0, activity[$0]) },
                open: { date in
                    if let day = calendar.dateInterval(of: .day, for: date) {
                        selected = ActivityPeriod(interval: day)
                    }
                }
            )
            .id(first)
        }
    }

    private func days(in grouping: UsageTimeGrouping, calendar: Calendar) -> [DateInterval] {
        let domain = grouping.domain
        let count = calendar.dateComponents([.day], from: domain.start, to: domain.end).day ?? 0
        return (0..<count).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: domain.start)
                .flatMap { calendar.dateInterval(of: .day, for: $0) }
        }
    }

    private func periodGrid(_ intervals: [DateInterval], levels: [Date: Int], activity: [Date: MeasuredCount]) -> some View {
        // Most days have 24 hours. Use five columns on a 25-hour day to keep rows even.
        let columns = layout == .week ? 7 : layout == .hours && intervals.count == 25 ? 5 : 6
        let rows = Array(stride(from: 0, to: intervals.count, by: columns))
        return VStack(spacing: 5) {
            ForEach(rows, id: \.self) { start in
                HStack(spacing: 5) {
                    ForEach(intervals[start..<min(start + columns, intervals.count)], id: \.self) { interval in
                        let date = interval.start
                        let level = levels[date, default: 0]
                        let label = tooltip(date, activity[date])
                        Button {
                            selected = ActivityPeriod(interval: interval)
                        } label: {
                            Text(cellLabel(date))
                                .font(.caption2.weight(.medium).monospacedDigit())
                                .lineLimit(1).minimumScaleFactor(0.7)
                                .frame(maxWidth: .infinity, minHeight: layout == .week ? 72 : 24)
                                .contentShape(Rectangle())
                                .background(ActivityCalendarGrid.color(level: level), in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .help(label)
                        .accessibilityLabel(label)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(language.text("Activity calendar", "活动日历"))
    }

    private func cellLabel(_ date: Date) -> String {
        switch layout {
        case .hours:
            date.formatted(.verbatim("\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
                                     locale: language.locale, timeZone: Calendar.current.timeZone, calendar: .current))
        case .week: date.formatted(.dateTime.weekday(.abbreviated).locale(language.locale))
        case .month, .calendar: date.formatted(.dateTime.day().locale(language.locale))
        }
    }

    private var emptyPeriod: String { language.text("No recorded activity", "此时段没有记录") }

    private func periodLabel(_ date: Date) -> String {
        let style = Date.FormatStyle.dateTime.year().month().day().locale(language.locale)
        if layout == .hours {
            return date.formatted(style) + " · " + cellLabel(date) + " " + (TimeZone.current.abbreviation(for: date) ?? "")
        }
        return date.formatted(style)
    }

    private func tooltip(_ date: Date, _ usage: MeasuredCount?) -> String {
        let period = periodLabel(date)
        guard let usage else { return period + " · " + emptyPeriod }
        guard usage.knownEvents > 0, !usage.overflowed else {
            return period + " · " + language.text("Token total unavailable", "暂无 Token 总量")
        }
        return period + " · " + usage.displayText(language.locale) + " Token"
    }

    private func tintLevel(_ usage: MeasuredCount, maximum: Int64) -> Int {
        guard !usage.overflowed, usage.sum > 0, maximum > 0 else { return 0 }
        return min(4, Int(ceil(sqrt(Double(usage.sum) / Double(maximum)) * 4)))
    }
}

private struct ActivityCalendarGrid: View {
    let calendar: Calendar
    let language: AppLanguage
    let first: Date
    let earliest: Date
    let today: Date
    let levels: [Date: Int]
    let label: (Date) -> String
    let open: (Date) -> Void

    @State private var hovered: Date?
    @State private var focusedDay: Date?
    @FocusState private var focused: Bool

    private let rowHeight: CGFloat = 12
    private let spacing: CGFloat = 3
    private let headerHeight: CGFloat = 17
    private var height: CGFloat { headerHeight + 7 * rowHeight + 6 * spacing }

    var body: some View {
        let last = calendar.dateComponents([.day], from: first, to: today).day ?? 0
        let weeks = last / 7 + 1
        GeometryReader { proxy in
            let width = weeks < 8 ? min(proxy.size.width, CGFloat(weeks) * 32) : proxy.size.width
            let grid = ActivityCalendarGeometry(width: width, weeks: weeks, headerHeight: headerHeight,
                                                rowHeight: rowHeight, rowGap: spacing, maximumColumnGap: spacing)
            Tiles(calendar: calendar, language: language, first: first, earliest: earliest,
                  levels: levels, grid: grid, last: last)
                .equatable()
                .overlay {
                    if let highlight = hovered ?? (focused ? focusedDay ?? today : nil),
                       let index = calendar.dateComponents([.day], from: first, to: highlight).day, (0...last).contains(index) {
                        Path(roundedRect: grid.frame(at: index), cornerRadius: 2)
                            .stroke(Color.primary.opacity(0.55), lineWidth: 0.8)
                            .allowsHitTesting(false)
                    }
                }
            .frame(width: width)
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { value in
                if let date = day(at: value.location, in: grid) {
                    focusedDay = date
                    focused = true
                    open(date)
                }
            })
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let next = day(at: location, in: grid)
                    if hovered != next { hovered = next }
                case .ended: hovered = nil
                }
            }
            .help(hovered.map(label) ?? "")
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .return, .space]) { key in
                let date = focusedDay ?? today
                switch key.key {
                case .leftArrow: focus(date, offset: -7)
                case .rightArrow: focus(date, offset: 7)
                case .upArrow: focus(date, offset: -1)
                case .downArrow: focus(date, offset: 1)
                case .return, .space: open(date)
                default: return .ignored
                }
                return .handled
            }
            .accessibilityLabel(language.text("Activity dates", "活动日期"))
            .accessibilityChildren {
                ZStack(alignment: .topLeading) {
                    ForEach(0...last, id: \.self) { index in
                        if let date = date(at: index), date >= earliest {
                            let rect = grid.frame(at: index)
                            Button(label(date)) { open(date) }
                                .buttonStyle(.plain)
                                .frame(width: rect.width, height: rect.height)
                                .position(x: rect.midX, y: rect.midY)
                                .accessibilitySortPriority(Double(-index))
                        }
                    }
                }
                .frame(width: width, height: height)
            }
        }
        .frame(height: height)
        .accessibilityLabel(language.text("Activity calendar", "活动日历"))
    }

    private func date(at index: Int) -> Date? { calendar.date(byAdding: .day, value: index, to: first) }

    private func day(at point: CGPoint, in grid: ActivityCalendarGeometry) -> Date? {
        guard let index = grid.index(at: point), let date = date(at: index), date >= earliest, date <= today else { return nil }
        return date
    }

    private func focus(_ date: Date, offset: Int) {
        guard let next = calendar.date(byAdding: .day, value: offset, to: date) else { return }
        focusedDay = min(today, max(earliest, next))
    }

    private struct Tiles: View, Equatable {
        let calendar: Calendar
        let language: AppLanguage
        let first: Date
        let earliest: Date
        let levels: [Date: Int]
        let grid: ActivityCalendarGeometry
        let last: Int

        var body: some View {
            Canvas { context, size in
                var paths = [Path](repeating: Path(), count: 5)
                let month = Date.FormatStyle.dateTime.month(.abbreviated).locale(language.locale)
                var nextLabel = 0.0
                for index in 0...last {
                    guard let date = calendar.date(byAdding: .day, value: index, to: first) else { continue }
                    let rect = grid.frame(at: index)
                    if index.isMultiple(of: 7), index == 0 || calendar.component(.day, from: date) <= 7 {
                        let caption = context.resolve(Text(date.formatted(month)).font(.caption2).foregroundStyle(.secondary))
                        let width = caption.measure(in: size).width
                        let x = min(rect.minX, max(0, size.width - width))
                        if x >= nextLabel {
                            context.draw(caption, at: CGPoint(x: x, y: 0), anchor: .topLeading)
                            nextLabel = x + width + 3
                        }
                    }
                    guard date >= earliest else { continue }
                    paths[levels[date, default: 0]].addRoundedRect(in: rect, cornerSize: CGSize(width: 2, height: 2))
                }
                for (level, path) in paths.enumerated() where !path.isEmpty {
                    context.fill(path, with: .color(ActivityCalendarGrid.color(level: level)))
                }
            }
        }
    }

    static func color(level: Int) -> Color {
        level == 0 ? Color.secondary.opacity(0.16) : Color.green.opacity(0.19 + Double(level) * 0.19)
    }
}

private struct TokenDistribution: View {
    let totals: [TokenSeries: Double]
    let language: AppLanguage

    var body: some View {
        let series = TokenSeries.allCases
        let total = totals.values.reduce(0, +)
        VStack(alignment: .leading, spacing: 10) {
            Text(language.text("Token distribution", "Token 分布")).font(.headline)
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ForEach(series) { item in
                        if total > 0, let amount = totals[item], amount > 0 {
                            Rectangle().fill(item.color).frame(width: amount / total * geometry.size.width)
                        }
                    }
                }
            }
            .frame(height: 8)
            .background(Color.secondary.opacity(0.14), in: Capsule())
            .clipShape(Capsule())
            .accessibilityHidden(true)

            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], spacing: 9) {
                ForEach(series) { item in
                    distributionLabel(item, tokens: totals[item])
                }
            }
        }
        .frame(minHeight: 111, alignment: .topLeading)
        .dashboardPanel(inset: 12)
    }

    private func distributionLabel(_ series: TokenSeries, tokens: Double?) -> some View {
        let display = tokens.map(TokenCountDisplay.compact) ?? "—"
        let exact = tokens.map { " · " + $0.formatted(.number.locale(language.locale)) } ?? ""
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            Circle().fill(series.color).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(series.title(language)).foregroundStyle(.secondary)
            Text(display).monospacedDigit()
        }
        .font(.caption2).lineLimit(1).minimumScaleFactor(0.7)
        .accessibilityElement(children: .combine)
        .help(series.explanation(language) + exact)
    }
}

struct UsageBreakdown: Identifiable, Sendable {
    let id: String
    let title: String
    var detail: String?
    var project: HistoryProjectKey?
    let tokens: Int64?
    let cacheHitRate: Double?
    let partialTokens: Bool
    let conversations: Int
    let eventCount: Int

    init(id: String, title: String, detail: String? = nil, project: HistoryProjectKey? = nil, events: [UsageRecord]) {
        self.id = id
        self.title = title
        self.detail = detail
        self.project = project
        let measured = events.lazy.compactMap(\.tokens.resolvedTotal)
        partialTokens = measured.count < events.count
        tokens = measured.isEmpty ? nil : measured.reduce(Int64?(0)) { total, count in
            guard let total else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(count)
            return overflow ? nil : sum
        }
        conversations = ConversationUsage.count(events)
        eventCount = events.count
        cacheHitRate = project == nil ? UsageSummary(events, pricing: PricingCatalog()).cacheHitRate : nil
    }
}

private struct UsageBreakdownPanel: View {
    let title: String
    let rows: [UsageBreakdown]
    let language: AppLanguage
    var openProject: ((HistoryProjectKey) -> Void)? = nil
    @State private var expanded = false

    var body: some View {
        let sorted = rows.sorted {
            if $0.tokens != $1.tokens { return ($0.tokens ?? -1) > ($1.tokens ?? -1) }
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            if sorted.isEmpty {
                Text(language.text("No usage for this period.", "此时段暂无用量。")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(sorted.prefix(expanded ? sorted.count : 5)) { row in
                Divider()
                if let project = row.project, let openProject {
                    Button { openProject(project) } label: { summaryRow(row) }
                        .buttonStyle(.plain)
                        .accessibilityHint(language.text("Opens all conversations for this project", "查看此项目的全部对话"))
                } else {
                    summaryRow(row)
                }
            }
            if sorted.count > 5 {
                Button(expanded ? language.text("Show fewer", "收起") : language.text("Show all", "显示全部")) {
                    expanded.toggle()
                }
                .buttonStyle(.link)
            }
        }
        .dashboardPanel()
    }

    private func summaryRow(_ row: UsageBreakdown) -> some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title).fontWeight(.medium).lineLimit(1).help(row.detail ?? row.title)
                    .foregroundStyle(row.project == nil ? Color.primary : Color.accentColor)
                Text(eventDescription(row)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 3)
            VStack(alignment: .trailing, spacing: 3) {
                Text(tokenText(row, compact: true)).help(tokenText(row, compact: false))
                if row.project == nil {
                    let rate = row.cacheHitRate?.formatted(.percent.precision(.fractionLength(0...1)).locale(language.locale)) ?? "—"
                    Text(rate).font(.caption2)
                        .accessibilityLabel(language.text("Cache hit rate", "缓存命中率") + " " + rate)
                        .help(language.text("Cache hit rate", "缓存命中率"))
                }
            }
            .monospacedDigit().foregroundStyle(.secondary)
            if row.project != nil {
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }

    private func tokenText(_ row: UsageBreakdown, compact: Bool) -> String {
        guard let tokens = row.tokens else { return "—" }
        let count = compact ? TokenCountDisplay.compact(tokens) : tokens.formatted(.number.locale(language.locale))
        return count + (row.partialTokens ? " +" : "")
    }

    private func eventDescription(_ row: UsageBreakdown) -> String {
        let sessions = row.conversations.formatted(.number.locale(language.locale))
        let events = row.eventCount.formatted(.number.locale(language.locale))
        let conversationWord = row.conversations == 1 ? "conversation" : "conversations"
        let eventWord = row.eventCount == 1 ? "event" : "events"
        return language.text("\(sessions) \(conversationWord) · \(events) \(eventWord)", "\(sessions) 个对话 · \(events) 个事件")
    }
}

func providerColor(_ provider: Provider) -> Color {
    switch provider {
    case .codex: .indigo
    case .claude: .orange
    case .grok: .gray
    case .cursor: .blue
    case .antigravity: .purple
    case .opencode: .teal
    case .zcode: .pink
    case .kimi: .cyan
    case .devin: .mint
    case .minimax: .red
    default: .secondary
    }
}

func pageHeading(_ title: String, subtitle: String) -> some View {
    VStack(alignment: .leading, spacing: 7) {
        Text(title).font(.system(size: 29, weight: .semibold))
        Text(subtitle).font(.callout).foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
}

private extension DashboardSectionID {
    var requiresDashboardWidth: Bool {
        switch self {
        case .dailyActivity, .tokenDistribution, .byModel, .byProject, .recentConversations: false
        default: true
        }
    }
}

private struct DashboardFullWidthSection: LayoutValueKey {
    static let defaultValue = true
}

private struct DashboardSectionLayout: Layout {
    let twoColumnMinimumWidth: CGFloat?
    let spacing: CGFloat

    private struct Row {
        let indices: Range<Int>
        let columnWidth: CGFloat
        let height: CGFloat
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposedWidth = proposal.width ?? 760
        let width = proposedWidth.isFinite ? proposedWidth : 760
        let rows = rows(at: width, subviews: subviews)
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(at: bounds.width, subviews: subviews) {
            for (column, index) in row.indices.enumerated() {
                let x = bounds.minX + CGFloat(column) * (row.columnWidth + spacing)
                subviews[index].place(
                    at: CGPoint(x: x, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: row.columnWidth, height: nil)
                )
            }
            y += row.height + spacing
        }
    }

    private func rows(at width: CGFloat, subviews: Subviews) -> [Row] {
        let permitsColumns = twoColumnMinimumWidth.map { width >= $0 } ?? false
        var rows: [Row] = []
        var index = 0
        while index < subviews.count {
            let pair = permitsColumns && index + 1 < subviews.count
                && !subviews[index][DashboardFullWidthSection.self] && !subviews[index + 1][DashboardFullWidthSection.self]
            let indices = index..<(index + (pair ? 2 : 1))
            let columnWidth = pair ? (width - spacing) / 2 : width
            let height = indices.map { child in
                subviews[child].sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)).height
            }.max() ?? 0
            rows.append(Row(indices: indices, columnWidth: columnWidth, height: height))
            index = indices.upperBound
        }
        return rows
    }
}

private extension EnvironmentValues {
    @Entry var compactDashboardSections = false
}

private struct DashboardPanel: ViewModifier {
    let inset: CGFloat
    @Environment(\.compactDashboardSections) private var compact
    @Environment(\.appPalette) private var palette

    func body(content: Content) -> some View {
        content
            .padding(compact ? inset * 0.65 : inset)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .usageSurface(palette.panel)
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border, lineWidth: 1) }
    }
}

extension View {
    func dashboardPanel(inset: CGFloat = 16) -> some View {
        modifier(DashboardPanel(inset: inset))
    }
}
