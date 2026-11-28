import Charts
import SwiftUI
import UsageCore

enum DashboardPage: String, CaseIterable, Hashable {
    case overview, conversations, models, sources, settings

    var icon: String {
        switch self {
        case .overview: "chart.xyaxis.line"
        case .conversations: "bubble.left.and.bubble.right"
        case .models: "cpu"
        case .sources: "externaldrive.connected.to.line.below"
        case .settings: "gearshape"
        }
    }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .overview: language.text("Overview", "概览")
        case .conversations: language.text("Conversations", "对话")
        case .models: language.text("Models", "模型")
        case .sources: language.text("Sources", "数据源")
        case .settings: language.text("Settings", "设置")
        }
    }
}

struct DashboardView: View {
    @Bindable var model: UsageAppModel
    @State private var window: UsageWindow = .all
    @State private var provider: Provider?
    @State private var origin: UsageOrigin = .all
    @State private var search = ""
    @State private var selectedConversation: ConversationKey?
    @State private var expandedModelCosts: Set<Provider?> = []

    private var l: AppLanguage { model.language }

    private var records: [UsageRecord] {
        let since = window.since
        return model.snapshot.records.filter { record in
            guard (provider == nil || record.provider == provider), origin.includes(record) else { return false }
            guard let since else { return true }
            return (record.timestamp ?? .distantPast) >= since
        }
    }

    private var remoteOrigins: [String] {
        Set(model.snapshot.records.compactMap(\.origin) + model.settings.remoteHosts.map(\.destination)).sorted()
    }

    private var conversationInventory: [ConversationInventoryEntry] {
        model.snapshot.filteredInventory(provider: provider, since: window.since).filter { origin.includes($0.origin) }
    }

    private var usageProviders: [Provider] {
        model.settings.orderedProviders.filter(Provider.usageProviders.contains)
    }

    private var layoutScope: DashboardLayoutScope { provider == nil ? .overall : .provider }

    private var showsCursorAccount: Bool { provider == .cursor && origin.includes(nil) }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 172, ideal: 208, max: 260)
        } detail: {
            Group {
                switch model.page {
                case .overview:
                    dashboard
                case .conversations:
                    conversations
                case .models:
                    modelPage
                case .sources:
                    SourcesView(model: model)
                case .settings:
                    PreferencesView(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
            .navigationTitle(model.page.title(l))
            .toolbar {
                ToolbarItemGroup(placement: .automatic) {
                    if model.page == .overview || model.page == .conversations || model.page == .models {
                        Picker(l.text("Period", "时段"), selection: $window) {
                            ForEach(UsageWindow.allCases) { item in Text(item.title(l)).tag(item) }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        if !remoteOrigins.isEmpty {
                            Picker(l.text("Host", "主机"), selection: $origin) {
                                Text(l.text("All hosts", "所有主机")).tag(UsageOrigin.all)
                                Text(l.text("This Mac", "本机")).tag(UsageOrigin.local)
                                ForEach(remoteOrigins, id: \.self) { host in Text(host).tag(UsageOrigin.remote(host)) }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }
                        Picker(l.text("CLI", "CLI"), selection: $provider) {
                            Text(l.text("All CLIs", "所有 CLI")).tag(Provider?.none)
                            ForEach(usageProviders) { item in Text(item.name).tag(Optional(item)) }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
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
        .frame(minWidth: 850, minHeight: 600)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(.indigo.gradient, in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    Text(l.text("Token Usage", "Token 用量")).font(.headline)
                    Text(l.text("CLI activity", "CLI 活动")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 20)

            List(selection: $model.page) {
                Section(l.text("Usage", "用量")) {
                    ForEach([DashboardPage.overview, .conversations, .models]) { page in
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

            Divider().padding(.horizontal, 12)
            HStack(spacing: 7) {
                if model.isRefreshing {
                    ProgressView().controlSize(.mini)
                    Text(l.text("Scanning…", "扫描中…"))
                } else {
                    Circle().fill(model.snapshot.scannedAt == nil ? Color.secondary : Color.green)
                        .frame(width: 6, height: 6)
                    if let date = model.snapshot.scannedAt {
                        Text(l.text("Last scan", "上次扫描"))
                        Text(date, format: .dateTime.hour().minute()).monospacedDigit()
                    } else {
                        Text(l.text("Waiting for first scan", "等待首次扫描"))
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(13)
        }
    }

    private var dashboard: some View {
        let visibleRecords = records
        let summary = UsageSummary(visibleRecords, pricing: model.snapshot.pricing)
        let display = model.settings.dashboardDisplay
        let layout = display.layout(for: layoutScope)
        let compact = display.enabled && layout.density == .compact
        let heading = provider.map { l.text("\($0.name) overview", "\($0.name) 概览") }
            ?? l.text("Usage overview", "用量概览")
        return ScrollView {
            VStack(alignment: .leading, spacing: compact ? 10 : 18) {
                Text(heading).font(.system(size: 29, weight: .semibold))
                if display.enabled {
                    customDashboard(layout, records: visibleRecords, summary: summary, compact: compact)
                } else {
                    defaultDashboard(visibleRecords, summary: summary)
                }
            }
            .padding(compact ? 18 : 28)
            .frame(maxWidth: 1280)
            .frame(maxWidth: .infinity)
        }
        .id(provider)
    }

    private func openLayoutSettings() {
        model.dashboardLayoutScope = layoutScope
        model.settingsPage = .layout
        model.page = .settings
    }

    @ViewBuilder
    private func defaultDashboard(_ visibleRecords: [UsageRecord], summary: UsageSummary) -> some View {
        if let provider {
            providerOverview(provider, records: visibleRecords, summary: summary)
            if showsCursorAccount { CursorAccountUsageView(model: model, since: window.sinceUTC) }
        } else {
            overallOverview(visibleRecords, summary: summary)
        }
        ModelCostPanel(model: model, records: visibleRecords, expanded: modelCostExpansion)
        recentPanel
    }

    @ViewBuilder
    private func customDashboard(
        _ layout: DashboardLayoutPreferences, records events: [UsageRecord], summary: UsageSummary, compact: Bool
    ) -> some View {
        let sections = layout.visibleSections(in: layoutScope).filter { $0 != .cursorAccount || showsCursorAccount }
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
            DashboardSectionLayout(twoColumnMinimumWidth: minimumWidth, spacing: compact ? 10 : 16) {
                ForEach(sections, id: \.self) { section in
                    dashboardSection(section, records: events, summary: summary)
                        .layoutValue(key: DashboardFullWidthSection.self, value: section.requiresDashboardWidth)
                }
            }
            .environment(\.compactDashboardSections, compact)
        }
    }

    @ViewBuilder
    private func dashboardSection(_ section: DashboardSectionID, records events: [UsageRecord], summary: UsageSummary) -> some View {
        switch section {
        case .activitySummary:
            activitySummary(events)
        case .usageSummary:
            VStack(alignment: .leading, spacing: 14) {
                analyticsHeader(l.text("Usage summary", "用量概要"), provider: provider)
                if provider != nil {
                    providerMetrics(events, summary: summary)
                } else {
                    overallMetrics(events, summary: summary)
                }
            }
            .dashboardPanel()
        case .dailyActivity:
            DailyHeatmap(records: events, language: l)
        case .tokenDistribution:
            TokenDistribution(records: events, language: l)
        case .providers:
            providerCards(events)
        case .dailyUsage:
            ProviderDailyChart(records: events, language: l)
        case .byModel:
            UsageBreakdownPanel(title: l.text("By model", "按模型"), rows: modelBreakdown(events), language: l)
        case .byProject:
            UsageBreakdownPanel(title: l.text("By project", "按项目"), rows: projectBreakdown(events), language: l)
        case .cursorAccount:
            CursorAccountUsageView(model: model, since: window.sinceUTC)
        case .modelCosts:
            ModelCostPanel(model: model, records: events, expanded: modelCostExpansion)
        case .recentConversations:
            recentPanel
        }
    }

    private var modelCostExpansion: Binding<Bool> {
        let scope = provider
        return Binding(
            get: { expandedModelCosts.contains(scope) },
            set: { expanded in
                if expanded {
                    expandedModelCosts.insert(scope)
                } else {
                    expandedModelCosts.remove(scope)
                }
            }
        )
    }

    private func overallOverview(_ events: [UsageRecord], summary: UsageSummary) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            activitySummary(events)

            VStack(alignment: .leading, spacing: 14) {
                analyticsHeader(l.text("Usage summary", "用量概要"))
                overallMetrics(events, summary: summary)

                HStack(alignment: .top, spacing: 12) {
                    DailyHeatmap(records: events, language: l)
                    TokenDistribution(records: events, language: l)
                }
            }
            .dashboardPanel()

            providerCards(events)
        }
    }

    private func activitySummary(_ events: [UsageRecord]) -> some View {
        let conversations = Set(events.map(\.conversation)).union(conversationInventory.map(\.id)).count
        let models = Set(events.compactMap(\.model)).count
        return LazyVGrid(columns: metricColumns(3), spacing: 10) {
            metric(l.text("Conversations", "对话"), number(conversations), "bubble.left.and.bubble.right", .indigo)
            metric(l.text("Models", "模型"), number(models), "cpu", .purple)
            metric(l.text("Usage events", "用量事件"), number(events.count), "waveform.path", .teal)
        }
    }

    private func overallMetrics(_ events: [UsageRecord], summary: UsageSummary) -> some View {
        let days = Set(events.compactMap(\.timestamp).map { Calendar.current.startOfDay(for: $0) }).count
        let ratio = summary.cacheHitRate?.formatted(.percent.precision(.fractionLength(0...1)).locale(l.locale)) ?? "—"
        return LazyVGrid(columns: metricColumns(2), spacing: 10) {
            metric(l.text("Total tokens", "Token 总量"), summary.total.displayText(l.locale), "number", .indigo)
            metric(l.text("Est. API cost", "预估 API 成本"), model.costText(summary.cost), "dollarsign", .teal)
            metric(l.text("Active days", "活跃天数"), number(days), "calendar", .blue)
            metric(l.text("Cache hit rate", "缓存命中率"), ratio, "archivebox", .purple)
                .help(l.text("Cache reads as a share of measured input.", "缓存读取量占已记录输入量的比重。"))
        }
    }

    private func providerOverview(_ cli: Provider, records: [UsageRecord], summary: UsageSummary) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 14) {
                analyticsHeader(l.text("Usage summary", "用量概要"), provider: cli)
                providerMetrics(records, summary: summary)
                ProviderDailyChart(records: records, language: l)
            }
            .dashboardPanel()

            HStack(alignment: .top, spacing: 12) {
                UsageBreakdownPanel(title: l.text("By model", "按模型"), rows: modelBreakdown(records), language: l)
                UsageBreakdownPanel(title: l.text("By project", "按项目"), rows: projectBreakdown(records), language: l)
            }
        }
    }

    private func providerMetrics(_ records: [UsageRecord], summary: UsageSummary) -> some View {
        let conversations = Set(records.map(\.conversation)).union(conversationInventory.map(\.id)).count
        return LazyVGrid(columns: metricColumns(3), spacing: 10) {
            metric(l.text("Input tokens", "输入 Token"), summary.input.displayText(l.locale), "arrow.down.left", .blue)
            metric(l.text("Output tokens", "输出 Token"), summary.output.displayText(l.locale), "arrow.up.right", .teal)
            metric(l.text("Cache tokens", "缓存 Token"), summary.cacheTokens.displayText(l.locale), "archivebox", .orange)
            metric(l.text("Reasoning tokens", "推理 Token"), summary.reasoning.displayText(l.locale), "sparkle", .purple)
            metric(l.text("Conversations / events", "对话 / 事件"), number(conversations) + " / " + number(records.count), "bubble.left.and.bubble.right", .indigo)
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

    private func providerCards(_ events: [UsageRecord]) -> some View {
        let grouped = Dictionary(grouping: events, by: \.provider)
        let sources = usageProviders.map { cli in
            ProviderCardData(provider: cli, records: grouped[cli, default: []], pricing: model.snapshot.pricing)
        }
        let maximum = sources.map(\.summary.total.sum).max() ?? 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(l.text("CLI providers", "CLI 提供方")).font(.headline)
                Spacer()
                let available = sources.filter { !$0.records.isEmpty }.count
                Text(l.text("\(number(available)) with data", "\(number(available)) 个有数据"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: metricColumns(2), spacing: 10) {
                ForEach(sources) { source in
                    Button {
                        provider = source.provider
                    } label: {
                        providerCard(source, maximum: maximum)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(l.text("Opens the CLI overview", "打开该 CLI 的概览"))
                }
            }
        }
    }

    private func providerCard(_ source: ProviderCardData, maximum: Int64) -> some View {
        let cli = source.provider
        let tint = providerColor(cli)
        let hasData = !source.records.isEmpty
        let isPolling = model.settings.polling(for: cli).usageSeconds != nil
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProviderMark(provider: cli)
                Text(cli.name).font(.headline)
                Spacer(minLength: 4)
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
        .dashboardPanel(inset: 12)
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }

    private func modelBreakdown(_ records: [UsageRecord]) -> [UsageBreakdown] {
        Dictionary(grouping: records, by: \.model).map { modelName, events in
            let name = modelName ?? l.text("Unknown model", "未知模型")
            return UsageBreakdown(id: modelName.map { "model:\($0)" } ?? "unknown", title: name, events: events)
        }
    }

    private func projectBreakdown(_ records: [UsageRecord]) -> [UsageBreakdown] {
        Dictionary(grouping: records, by: \.project).map { path, events in
            let name = path?.split { $0 == "/" || $0 == "\\" }.last.map(String.init) ?? l.text("Unknown project", "未知项目")
            return UsageBreakdown(id: path.map { "project:\($0)" } ?? "unknown", title: name, detail: path, events: events)
        }
    }

    private func number(_ value: Int) -> String { value.formatted(.number.locale(l.locale)) }

    private func metricColumns(_ count: Int) -> [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: count)
    }

    private var recentPanel: some View {
        let items = ConversationUsage.group(records, inventory: conversationInventory).prefix(5)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(l.text("Recent conversations", "最近对话")).font(.headline)
                Spacer(minLength: 4)
                Button(l.text("View all", "查看全部")) { model.page = .conversations }
                    .buttonStyle(.link)
            }
            if items.isEmpty {
                Text(l.text("No recent conversations.", "暂无最近对话。")).foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                Button {
                    selectedConversation = item.id
                    search = ""
                    model.page = .conversations
                } label: {
                    HStack(spacing: 9) {
                        ProviderMark(provider: item.id.provider)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).fontWeight(.medium).lineLimit(1)
                            Text(conversationSource(item))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }
        }
        .dashboardPanel()
    }

    private var conversations: some View {
        let grouped = ConversationUsage.group(records, inventory: conversationInventory).filter { conversation in
            search.isEmpty || [conversation.title, conversation.project ?? "", conversation.id.conversationID, conversation.id.origin ?? ""]
                .contains { $0.localizedStandardContains(search) }
                || conversation.models.contains { $0.localizedStandardContains(search) }
        }
        return VStack(alignment: .leading, spacing: 14) {
            pageHeading(l.text("Conversations", "对话"),
                        subtitle: l.text("Inspect token counts and model changes for each conversation.", "查看各个对话的 Token 用量和模型切换。"))
                .padding(.horizontal, 28)
                .padding(.top, 28)
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    HStack(spacing: 7) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField(l.text("Search conversations", "搜索对话"), text: $search)
                            .textFieldStyle(.plain)
                    }
                    .padding(9)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
                    .padding(10)
                    if grouped.isEmpty {
                        ContentUnavailableView(l.text("No conversations", "暂无对话"), systemImage: "bubble.left.and.bubble.right")
                            .frame(maxHeight: .infinity)
                    } else {
                        List(grouped, selection: $selectedConversation) { item in
                            HStack(spacing: 8) {
                                ProviderMark(provider: item.id.provider)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title).lineLimit(1)
                                    Text(conversationSource(item))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                if let latest = item.latest {
                                    Text(latest, format: .dateTime.month(.abbreviated).day())
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                            .tag(item.id)
                        }
                        .listStyle(.plain)
                    }
                }
                .frame(minWidth: 240, idealWidth: 295, maxWidth: 320)
                Divider()
                if let item = grouped.first(where: { $0.id == selectedConversation }) {
                    conversationDetail(item)
                } else {
                    ContentUnavailableView(l.text("Select a conversation", "选择一个对话"), systemImage: "bubble.left")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary, lineWidth: 1) }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
        }
    }

    private func conversationSource(_ item: ConversationUsage) -> String {
        [item.id.provider.name, item.source == "ide" ? "IDE" : nil, item.id.origin].compactMap { $0 }.joined(separator: " · ")
    }

    private func conversationDetail(_ item: ConversationUsage) -> some View {
        let summary = UsageSummary(item.records, pricing: model.snapshot.pricing)
        return ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                HStack {
                    ProviderMark(provider: item.id.provider)
                    Text(conversationSource(item))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let latest = item.latest { Text(latest, format: .dateTime.year().month().day()).foregroundStyle(.secondary) }
                }
                .font(.caption)
                Text(item.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                if let project = item.project {
                    Label(project, systemImage: "folder").font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if item.title != item.id.conversationID {
                    Text(item.id.conversationID).font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                if item.records.isEmpty {
                    Label(l.text("Token counts unavailable", "暂无 Token 计数"), systemImage: "number")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                } else {
                    countBreakdown(summary)
                    Text(l.text("Model breakdown", "按模型统计")).font(.headline)
                    modelRows(item.records)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var modelPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                pageHeading(l.text("Model usage", "模型用量"),
                            subtitle: l.text("Compare tokens and estimated API cost by model.", "按模型比较 Token 用量和预估 API 成本。"))
                modelRows(records)
            }
            .padding(28)
            .frame(maxWidth: 1280)
            .frame(maxWidth: .infinity)
        }
    }

    private func modelRows(_ events: [UsageRecord]) -> some View {
        let groups = Dictionary(grouping: events, by: ModelRow.Key.init)
        let rows = groups.map { key, records in
            ModelRow(id: key, summary: UsageSummary(records, pricing: model.snapshot.pricing))
        }.sorted(by: ModelRow.isHigherUsage)
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(l.text("Model", "模型")).frame(maxWidth: .infinity, alignment: .leading)
                Text(l.text("Tokens", "Token 数")).frame(width: 92, alignment: .trailing)
                Text(l.text("Est. cost", "预估成本")).frame(width: 92, alignment: .trailing)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(12)
            if rows.isEmpty {
                Divider()
                Text(l.text("No model usage for this period.", "此时段暂无模型用量。"))
                    .foregroundStyle(.secondary).padding(12)
            }
            ForEach(rows) { item in
                Divider()
                DisclosureGroup {
                    countBreakdown(item.summary).padding(.vertical, 8)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.id.name ?? l.text("Unknown model", "未知模型")).fontWeight(.medium)
                            Text([item.id.provider.name, item.id.vendor].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(item.summary.total.displayText(l.locale)).frame(width: 92, alignment: .trailing)
                        Text(model.costText(item.summary.cost)).frame(width: 92, alignment: .trailing)
                    }
                    .monospacedDigit()
                }
                .padding(12)
            }
        }
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary, lineWidth: 1) }
    }

    private func countBreakdown(_ summary: UsageSummary) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), alignment: .leading)], alignment: .leading, spacing: 10) {
            amount(l.text("Total", "总量"), summary.total.displayText(l.locale))
            amount(l.text("Input", "输入"), summary.input.displayText(l.locale))
            amount(l.text("Output", "输出"), summary.output.displayText(l.locale))
            amount(l.text("Cache hit", "缓存命中"), summary.cacheHit.displayText(l.locale))
            amount(l.text("Cache miss", "缓存未命中"), summary.cacheMiss.displayText(l.locale))
            amount(l.text("Cache write", "缓存写入"), summary.cacheWrite.displayText(l.locale))
            amount(l.text("Cache tokens", "缓存 Token"), summary.cacheTokens.displayText(l.locale))
            amount(l.text("Reasoning", "推理"), summary.reasoning.displayText(l.locale))
            amount(l.text("Est. cost", "预估成本"), model.costText(summary.cost))
        }
        .padding(12)
        .background(.quaternary.opacity(0.36), in: RoundedRectangle(cornerRadius: 8))
    }

    private func amount(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.body, design: .monospaced).weight(.medium)).textSelection(.enabled)
        }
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

private enum UsageOrigin: Hashable {
    case all, local, remote(String)

    func includes(_ record: UsageRecord) -> Bool {
        includes(record.origin)
    }

    func includes(_ source: String?) -> Bool {
        switch self {
        case .all: true
        case .local: source == nil
        case .remote(let host): source == host
        }
    }
}

private enum UsageWindow: String, CaseIterable, Identifiable {
    case all, today, week, month

    var id: Self { self }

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
        case .all: return nil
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
        }
    }
}

private struct ModelRow: Identifiable {
    struct Key: Hashable {
        let provider: Provider
        let name: String?
        let vendor: String?

        init(_ record: UsageRecord) {
            provider = record.provider
            name = record.model
            vendor = record.modelVendor
        }
    }

    let id: Key
    let summary: UsageSummary

    static func isHigherUsage(_ first: Self, _ second: Self) -> Bool {
        if first.summary.total.sum != second.summary.total.sum { return first.summary.total.sum > second.summary.total.sum }
        return [first.id.name ?? "", first.id.provider.name, first.id.vendor ?? ""].lexicographicallyPrecedes(
            [second.id.name ?? "", second.id.provider.name, second.id.vendor ?? ""]
        )
    }
}

private struct ModelCostPanel: View {
    let model: UsageAppModel
    let records: [UsageRecord]
    @Binding var expanded: Bool

    private let initialCount = 3
    private var l: AppLanguage { model.language }

    private struct Spend: Identifiable {
        struct Key: Hashable {
            let name: String?
            let vendor: String?
        }

        let id: Key
        let latest: Date?
        let providers: String
        let cost: CostSummary

        static func isMoreRecent(_ left: Self, _ right: Self) -> Bool {
            if left.latest != right.latest { return (left.latest ?? .distantPast) > (right.latest ?? .distantPast) }
            return [left.id.name ?? "", left.id.vendor ?? ""].lexicographicallyPrecedes(
                [right.id.name ?? "", right.id.vendor ?? ""]
            )
        }
    }

    private var spending: [Spend] {
        let grouped = Dictionary(grouping: records) { Spend.Key(name: $0.model, vendor: $0.modelVendor) }
        return grouped.map { key, events in
            Spend(
                id: key, latest: events.compactMap(\.timestamp).max(),
                providers: Set(events.map { $0.provider.name }).sorted().joined(separator: " · "),
                cost: UsageSummary(events, pricing: model.snapshot.pricing).cost
            )
        }.sorted(by: Spend.isMoreRecent)
    }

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

    private func spendRow(_ item: Spend) -> some View {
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

private struct ProviderCardData: Identifiable {
    let provider: Provider
    let records: [UsageRecord]
    let summary: UsageSummary

    var id: Provider { provider }

    init(provider: Provider, records: [UsageRecord], pricing: PricingCatalog) {
        self.provider = provider
        self.records = records
        summary = UsageSummary(records, pricing: pricing)
    }
}

private enum TokenSeries: String, CaseIterable, Identifiable {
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
    let records: [UsageRecord]
    let language: AppLanguage
    @State private var visible: Set<TokenSeries> = Set(TokenSeries.allCases)
    @Environment(\.compactDashboardSections) private var compact

    private struct Segment: Identifiable {
        let date: Date
        let series: TokenSeries
        let tokens: Double
        var id: String { "\(date.timeIntervalSinceReferenceDate):\(series.rawValue)" }
    }

    private var segments: [Segment] {
        let calendar = Calendar.current
        let selectedSeries = TokenSeries.allCases.filter { visible.contains($0) }
        var usage: [Date: [TokenSeries: Double]] = [:]
        for record in records {
            guard let timestamp = record.timestamp else { continue }
            let date = calendar.startOfDay(for: timestamp)
            for series in selectedSeries {
                if let count = series.count(record.tokens), count > 0 {
                    usage[date, default: [:]][series, default: 0] += count
                }
            }
        }
        return usage.keys.sorted().flatMap { date in
            selectedSeries.compactMap { series in
                usage[date]?[series].map { Segment(date: date, series: series, tokens: $0) }
            }
        }
    }

    var body: some View {
        let values = segments
        VStack(alignment: .leading, spacing: 12) {
            Text(language.text("Daily token usage", "每日 Token 用量")).font(.headline)
            if values.isEmpty {
                let label = visible.isEmpty ? language.text("Select a token series", "选择 Token 类别")
                    : language.text("No daily token activity", "暂无每日用量")
                ContentUnavailableView(label, systemImage: "chart.bar.xaxis").frame(height: compact ? 155 : 185)
            } else {
                Chart(values) { segment in
                    BarMark(x: .value(language.text("Day", "日期"), segment.date, unit: .day),
                            y: .value(language.text("Tokens", "Token 数"), segment.tokens))
                        .foregroundStyle(by: .value(language.text("Token category", "Token 类别"), segment.series.rawValue))
                        .accessibilityLabel(segment.series.title(language))
                        .accessibilityValue(segment.tokens.formatted(.number.locale(language.locale)))
                }
                .chartForegroundStyleScale(domain: TokenSeries.allCases.map(\.rawValue), range: TokenSeries.allCases.map(\.color))
                .chartLegend(.hidden)
                .chartYAxis { AxisMarks(position: .leading) }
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

    private func seriesToggle(_ series: TokenSeries) -> some View {
        let selected = visible.contains(series)
        return Button {
            if selected { visible.remove(series) }
            else { visible.insert(series) }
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
    let records: [UsageRecord]
    let language: AppLanguage

    private struct Day: Identifiable {
        let date: Date
        let tokens: Double
        var id: Date { date }
    }

    private var days: [Day] {
        let calendar = Calendar.current
        var activity: [Date: Double] = [:]
        for record in records {
            guard let date = record.timestamp, let tokens = record.tokens.resolvedTotal else { continue }
            activity[calendar.startOfDay(for: date), default: 0] += Double(tokens)
        }
        let latest = activity.keys.max() ?? calendar.startOfDay(for: Date())
        return (-41...0).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: latest) else { return nil }
            return Day(date: date, tokens: activity[date, default: 0])
        }
    }

    var body: some View {
        let days = days
        let maximum = days.map(\.tokens).max() ?? 0
        VStack(alignment: .leading, spacing: 10) {
            Text(language.text("Daily activity", "每日活动")).font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 14), spacing: 3) {
                ForEach(days) { day in
                    let intensity = maximum > 0 ? sqrt(day.tokens / maximum) : 0
                    RoundedRectangle(cornerRadius: 3)
                        .fill(day.tokens > 0 ? Color.indigo.opacity(0.22 + 0.72 * intensity) : Color.secondary.opacity(0.12))
                        .frame(height: 15)
                        .accessibilityLabel(tooltip(day))
                        .help(tooltip(day))
                }
            }
            HStack {
                if let first = days.first { Text(first.date, format: .dateTime.month(.abbreviated).day()) }
                Spacer()
                if let last = days.last { Text(last.date, format: .dateTime.month(.abbreviated).day()) }
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .frame(minHeight: 111, alignment: .topLeading)
        .dashboardPanel(inset: 12)
    }

    private func tooltip(_ day: Day) -> String {
        let date = day.date.formatted(.dateTime.year().month().day().locale(language.locale))
        let count = day.tokens.formatted(.number.locale(language.locale))
        return date + " · " + language.text("\(count) tokens recorded", "已记录 \(count) 个 Token")
    }
}

private struct TokenDistribution: View {
    let records: [UsageRecord]
    let language: AppLanguage

    var body: some View {
        let series = TokenSeries.allCases
        let totals = records.reduce(into: [TokenSeries: Double]()) { totals, record in
            for kind in series {
                if let count = kind.count(record.tokens) { totals[kind, default: 0] += count }
            }
        }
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
        let display = tokens?.formatted(.number.notation(.compactName).locale(language.locale)) ?? "—"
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

private struct UsageBreakdown: Identifiable {
    let id: String
    let title: String
    var detail: String?
    let tokens: Int64?
    let partialTokens: Bool
    let conversations: Int
    let eventCount: Int

    init(id: String, title: String, detail: String? = nil, events: [UsageRecord]) {
        self.id = id
        self.title = title
        self.detail = detail
        let measured = events.compactMap(\.tokens.resolvedTotal)
        partialTokens = measured.count < events.count
        tokens = measured.isEmpty ? nil : measured.reduce(Int64?(0)) { total, count in
            guard let total else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(count)
            return overflow ? nil : sum
        }
        conversations = Set(events.map(\.conversation)).count
        eventCount = events.count
    }
}

private struct UsageBreakdownPanel: View {
    let title: String
    let rows: [UsageBreakdown]
    let language: AppLanguage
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
                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.title).fontWeight(.medium).lineLimit(1).help(row.detail ?? row.title)
                        Text(eventDescription(row)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 3)
                    Text(tokenText(row, compact: true))
                        .monospacedDigit().foregroundStyle(.secondary)
                        .help(tokenText(row, compact: false))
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

    private func tokenText(_ row: UsageBreakdown, compact: Bool) -> String {
        guard let tokens = row.tokens else { return "—" }
        let style = IntegerFormatStyle<Int64>.number.locale(language.locale)
        return tokens.formatted(compact ? style.notation(.compactName) : style) + (row.partialTokens ? " +" : "")
    }

    private func eventDescription(_ row: UsageBreakdown) -> String {
        let sessions = row.conversations.formatted(.number.locale(language.locale))
        let events = row.eventCount.formatted(.number.locale(language.locale))
        let conversationWord = row.conversations == 1 ? "conversation" : "conversations"
        let eventWord = row.eventCount == 1 ? "event" : "events"
        return language.text("\(sessions) \(conversationWord) · \(events) \(eventWord)", "\(sessions) 个对话 · \(events) 个事件")
    }
}

struct ProviderMark: View {
    let provider: Provider

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(providerColor(provider))
            .frame(width: 25, height: 25)
            .background(providerColor(provider).opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityHidden(true)
    }

    private var icon: String {
        switch provider {
        case .codex: "terminal"
        case .claude: "asterisk"
        case .grok: "bolt"
        case .cursor: "cursorarrow"
        case .antigravity: "sparkles"
        case .opencode: "chevron.left.forwardslash.chevron.right"
        case .zcode: "z.square"
        case .kimi: "moon"
        case .devin: "point.3.connected.trianglepath.dotted"
        case .minimax: "waveform.path"
        }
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

    func body(content: Content) -> some View {
        content
            .padding(compact ? inset * 0.65 : inset)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary, lineWidth: 1) }
    }
}

extension View {
    func dashboardPanel(inset: CGFloat = 16) -> some View {
        modifier(DashboardPanel(inset: inset))
    }
}
