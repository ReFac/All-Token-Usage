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
                            ForEach(Provider.allCases) { item in Text(item.name).tag(Optional(item)) }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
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
        let summary = UsageSummary(records, pricing: model.snapshot.pricing)
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                pageHeading(l.text("Usage overview", "用量概览"),
                            subtitle: l.text("Token consumption across your coding sessions.", "查看编程对话中的 Token 消耗。"))
                metrics(summary)
                TrendPanel(records: records, language: l)
                HStack(alignment: .top, spacing: 14) {
                    providersPanel
                    recentPanel
                }
            }
            .padding(28)
            .frame(maxWidth: 1280)
            .frame(maxWidth: .infinity)
        }
    }

    private var providersPanel: some View {
        let groups = Dictionary(grouping: records, by: \.provider)
        let rows = groups.map { provider, events in
            (provider, UsageSummary(events, pricing: model.snapshot.pricing))
        }.sorted { $0.1.total.sum > $1.1.total.sum }
        let maximum = rows.first?.1.total.sum ?? 0
        return VStack(alignment: .leading, spacing: 15) {
            Text(l.text("Usage by CLI", "各 CLI 用量")).font(.headline)
            if rows.isEmpty {
                Text(l.text("No activity for this period.", "此时段暂无活动。")).foregroundStyle(.secondary)
            }
            ForEach(rows, id: \.0) { cli, summary in
                Button {
                    provider = cli
                    model.page = .conversations
                } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            ProviderMark(provider: cli)
                            Text(cli.name).fontWeight(.medium)
                            Spacer(minLength: 4)
                            Text(summary.total.displayText(l.locale)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.quaternary)
                                Capsule().fill(providerColor(cli))
                                    .frame(width: maximum > 0 ? geometry.size.width * Double(summary.total.sum) / Double(maximum) : 0)
                            }
                        }
                        .frame(height: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .dashboardPanel()
    }

    private var recentPanel: some View {
        let items = ConversationUsage.group(records).prefix(5)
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
                            Text([item.id.provider.name, item.id.origin].compactMap { $0 }.joined(separator: " · "))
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
        let grouped = ConversationUsage.group(records).filter { conversation in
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
                                    Text([item.id.provider.name, item.id.origin].compactMap { $0 }.joined(separator: " · "))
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

    private func conversationDetail(_ item: ConversationUsage) -> some View {
        let summary = UsageSummary(item.records, pricing: model.snapshot.pricing)
        return ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                HStack {
                    ProviderMark(provider: item.id.provider)
                    Text([item.id.provider.name, item.id.origin].compactMap { $0 }.joined(separator: " · "))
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
                countBreakdown(summary)
                Text(l.text("Model breakdown", "按模型统计")).font(.headline)
                modelRows(item.records)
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

    private func metrics(_ summary: UsageSummary) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 12) {
            metric(l.text("Total tokens", "Token 总量"), summary.total.displayText(l.locale), "number", .indigo)
            metric(l.text("Input tokens", "输入 Token"), summary.input.displayText(l.locale), "arrow.down.left", .blue)
            metric(l.text("Output tokens", "输出 Token"), summary.output.displayText(l.locale), "arrow.up.right", .teal)
            metric(l.text("Est. API cost", "预估 API 成本"), model.costText(summary.cost), "dollarsign", .mint)
            metric(l.text("Cache hit", "缓存命中"), summary.cacheHit.displayText(l.locale), "tray.and.arrow.down", .purple)
            metric(l.text("Cache miss", "缓存未命中"), summary.cacheMiss.displayText(l.locale), "tray", .orange)
            metric(l.text("Cache write", "缓存写入"), summary.cacheWrite.displayText(l.locale), "tray.and.arrow.up", .pink)
            metric(l.text("Cache tokens", "缓存 Token"), summary.cacheTokens.displayText(l.locale), "archivebox", .purple)
            metric(l.text("Reasoning", "推理"), summary.reasoning.displayText(l.locale), "sparkle", .cyan)
        }
    }

    private func metric(_ label: String, _ value: String, _ icon: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint).frame(width: 25, height: 25)
                    .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
                Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            Text(value).font(.system(size: 25, weight: .semibold, design: .monospaced))
                .lineLimit(1).minimumScaleFactor(0.53).textSelection(.enabled)
        }
        .dashboardPanel(inset: 13)
    }
}

extension DashboardPage: Identifiable { var id: Self { self } }

private enum UsageOrigin: Hashable {
    case all, local, remote(String)

    func includes(_ record: UsageRecord) -> Bool {
        switch self {
        case .all: true
        case .local: record.origin == nil
        case .remote(let host): record.origin == host
        }
    }
}

private enum UsageWindow: String, CaseIterable, Identifiable {
    case all, today, week, month

    var id: Self { self }

    var since: Date? {
        let calendar = Calendar.current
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

private struct TrendPanel: View {
    let records: [UsageRecord]
    let language: AppLanguage

    private struct DayUsage: Identifiable {
        let date: Date
        let provider: Provider
        let tokens: Double
        var id: String { "\(provider.rawValue):\(date.timeIntervalSinceReferenceDate)" }
    }

    private var days: [DayUsage] {
        let calendar = Calendar.current
        var usage: [Date: [Provider: Double]] = [:]
        for record in records {
            guard let timestamp = record.timestamp, let tokens = record.tokens.resolvedTotal else { continue }
            let date = calendar.startOfDay(for: timestamp)
            usage[date, default: [:]][record.provider, default: 0] += Double(tokens)
        }
        let values = usage.flatMap { date, byProvider in
            byProvider.map { provider, tokens in DayUsage(date: date, provider: provider, tokens: tokens) }
        }
        return values.sorted { first, second in
            if first.date == second.date { return first.provider.rawValue < second.provider.rawValue }
            return first.date < second.date
        }
    }

    var body: some View {
        let values = days
        let observed = Set(values.map(\.provider))
        let providers = Provider.allCases.filter { observed.contains($0) }
        VStack(alignment: .leading, spacing: 12) {
            Text(language.text("Daily token activity", "每日 Token 用量")).font(.headline)
            if values.isEmpty {
                ContentUnavailableView(language.text("No daily token activity", "暂无每日用量"), systemImage: "chart.bar.xaxis")
                    .frame(height: 175)
            } else {
                Chart(values) { day in
                    BarMark(x: .value(language.text("Day", "日期"), day.date, unit: .day),
                            y: .value(language.text("Tokens", "Token 数"), day.tokens))
                        .foregroundStyle(by: .value("CLI", day.provider.name))
                }
                .chartForegroundStyleScale(domain: providers.map(\.name), range: providers.map(providerColor))
                .chartLegend(.hidden)
                .chartYAxis { AxisMarks(position: .leading) }
                .frame(height: 195)
                HStack(spacing: 12) {
                    ForEach(providers) { item in
                        HStack(spacing: 4) {
                            Circle().fill(providerColor(item)).frame(width: 6, height: 6)
                            Text(item.name).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .dashboardPanel()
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
    }
}

func pageHeading(_ title: String, subtitle: String) -> some View {
    VStack(alignment: .leading, spacing: 7) {
        Text(title).font(.system(size: 29, weight: .semibold))
        Text(subtitle).font(.callout).foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
}

extension View {
    func dashboardPanel(inset: CGFloat = 16) -> some View {
        self
            .padding(inset)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary, lineWidth: 1) }
    }
}
