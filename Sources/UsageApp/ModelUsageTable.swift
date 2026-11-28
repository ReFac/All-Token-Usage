import SwiftUI
import UsageCore

struct ModelUsageTable: View {
    let model: UsageAppModel
    let events: [UsageRecord]
    @State private var configuring = false
    @State private var aggregates = Aggregates()

    private var sort: ModelTableOrder? {
        get { model.interface.modelSort }
        nonmutating set { model.interface.modelSort = newValue }
    }

    private struct Row: Identifiable {
        let id: ModelTableRowKey
        let summary: UsageSummary
        let latest: Date?

        var value: ModelUsageSortValue {
            ModelUsageSortValue(name: id.name, provider: id.provider, vendor: id.vendor, summary: summary, latest: latest)
        }
    }

    // The retained event array shares storage with the last presentation. A real filter
    // or price change invalidates the summaries, while header clicks only sort the rows.
    @MainActor
    private final class Aggregates {
        private var events: [UsageRecord]?
        private var pricing: PricingCatalog?
        private var values: [Row] = []

        func rows(for updatedEvents: [UsageRecord], pricing updatedPricing: PricingCatalog) -> [Row] {
            if events == updatedEvents, pricing == updatedPricing { return values }
            events = updatedEvents
            pricing = updatedPricing
            values = Dictionary(grouping: updatedEvents, by: ModelTableRowKey.init).map { key, records in
                Row(id: key, summary: UsageSummary(records, pricing: updatedPricing), latest: records.compactMap(\.timestamp).max())
            }
            return values
        }
    }

    private var l: AppLanguage { model.language }
    private static let columns: [ModelUsageSort] = [
        .name, .input, .output, .tokens, .cacheHit, .cacheMiss, .cacheWrite, .cacheTokens, .reasoning, .cost, .cacheHitRate, .events, .recent,
    ]
    private static let defaultColumns: Set<ModelUsageSort> = [.name, .tokens, .cacheHitRate, .cost, .recent]
    private static let columnSpacing: CGFloat = 8
    private static let rowInset: CGFloat = 10
    private static let disclosureWidth: CGFloat = 12

    private var columns: [ModelUsageSort] {
        let stored = model.settings.modelUsageColumns.map { Set($0.compactMap(ModelUsageSort.init(rawValue:))) }
        let enabled = stored.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultColumns
        return Self.columns.filter(enabled.contains)
    }

    private var rows: [Row] {
        let order = sort ?? ModelTableOrder(field: .tokens, ascending: false)
        return aggregates.rows(for: events, pricing: model.snapshot.pricing)
            .sorted { $0.value.precedes($1.value, by: order.field, ascending: order.ascending) }
    }

    var body: some View {
        let visible = columns
        let entries = rows
        let minimumWidth = visible.reduce(Self.rowInset * 2 + Self.disclosureWidth) { width, column in
            width + Self.columnSpacing + column.minimumWidth
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Spacer(minLength: 0)
                Button(l.text("Filter", "筛选")) { configuring.toggle() }
                    .sheet(isPresented: $configuring) { columnPreferences }
            }
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: Self.columnSpacing) {
                        Color.clear.frame(width: Self.disclosureWidth).accessibilityHidden(true)
                        ForEach(visible) { column in sortButton(column) }
                    }
                    .padding(Self.rowInset)
                    if entries.isEmpty {
                        Divider()
                        Text(l.text("No model usage for this period.", "此时段暂无模型用量。"))
                            .foregroundStyle(.secondary).padding(12)
                    }
                    ForEach(entries) { row in
                        Divider()
                        DisclosureGroup(isExpanded: expansion(for: row.id)) {
                            VStack(alignment: .leading, spacing: 6) {
                                if !visible.contains(.name) { Text(name(row)).font(.subheadline.weight(.semibold)) }
                                ModelUsageMetrics(summary: row.summary, cost: model.costText(row.summary.cost), language: l)
                            }
                            .padding(.vertical, 8)
                        } label: {
                            HStack(spacing: Self.columnSpacing) {
                                ForEach(visible) { column in cell(row, column: column) }
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(name(row) + " · " + visible.filter { $0 != .name }.map { value(row, column: $0) }.joined(separator: " · "))
                        }
                        .disclosureGroupStyle(RowDisclosureStyle(language: l))
                    }
                }
                .containerRelativeFrame(.horizontal) { width, _ in max(width, minimumWidth) }
            }
        }
        .dashboardPanel(inset: 10)
        .onChange(of: visible) { _, next in
            if let sort, !next.contains(sort.field) { self.sort = nil }
        }
    }

    private func expansion(for key: ModelTableRowKey) -> Binding<Bool> {
        Binding(get: { model.interface.expandedModelRows?.contains(key) == true }, set: { expanded in
            var rows = model.interface.expandedModelRows ?? []
            if expanded { rows.insert(key) }
            else { rows.remove(key) }
            model.interface.expandedModelRows = rows.isEmpty ? nil : rows
        })
    }

    private var columnPreferences: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l.text("Visible model columns", "显示的模型列")).font(.headline)
            ForEach(Self.columns) { column in
                Toggle(column.displayTitle(l), isOn: Binding(get: { columns.contains(column) }, set: { enabled in
                    var enabledColumns = Set(columns)
                    if enabled { enabledColumns.insert(column) }
                    else { enabledColumns.remove(column) }
                    model.modifySettings {
                        $0.modelUsageColumns = enabledColumns == Self.defaultColumns ? nil : Self.columns.filter(enabledColumns.contains).map(\.rawValue)
                    }
                }))
                .disabled(columns.count == 1 && columns.contains(column))
            }
            Divider()
            HStack {
                Button(l.text("Restore default columns", "恢复默认列")) { model.modifySettings { $0.modelUsageColumns = nil } }
                Spacer()
                Button(l.text("Done", "完成")) { configuring = false }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(minWidth: 320, alignment: .leading)
    }

    private func sortButton(_ column: ModelUsageSort) -> some View {
        let selection = sort.flatMap { $0.field == column ? $0 : nil }
        return Button {
            if let selection, selection.ascending { sort = nil }
            else { sort = ModelTableOrder(field: column, ascending: selection != nil) }
        } label: {
            HStack(spacing: 4) {
                Text(column.displayTitle(l)).font(.caption.weight(.medium)).lineLimit(1)
                if let selection {
                    Image(systemName: selection.ascending ? "arrow.up" : "arrow.down").font(.caption2.weight(.medium))
                }
            }
            .frame(minWidth: column.minimumWidth, maxWidth: .infinity, alignment: column.cellAlignment)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(selection == nil ? Color.secondary : Color.accentColor)
        .accessibilityValue(selection.map { $0.ascending ? l.text("Ascending", "升序") : l.text("Descending", "降序") }
                            ?? l.text("Original order", "原始顺序"))
    }

    private func cell(_ row: Row, column: ModelUsageSort) -> some View {
        Group {
            if column == .name {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name(row)).fontWeight(.medium).help(name(row))
                    Text([row.id.provider.name, row.id.vendor].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text(value(row, column: column)).font(.callout.monospacedDigit()).minimumScaleFactor(0.75)
            }
        }
        .lineLimit(1)
        .frame(minWidth: column.minimumWidth, maxWidth: .infinity, alignment: column.cellAlignment)
    }

    private func name(_ row: Row) -> String { row.id.name ?? l.text("Unknown model", "未知模型") }

    private func value(_ row: Row, column: ModelUsageSort) -> String {
        let summary = row.summary
        if let count = column.measured(in: summary) { return count.displayText(l.locale) }
        return switch column {
        case .name: name(row)
        case .cost: model.costText(summary.cost)
        case .cacheHitRate: modelCacheRate(summary, language: l)
        case .events: summary.eventCount.formatted(.number.locale(l.locale))
        case .recent: row.latest?.formatted(.dateTime.month(.abbreviated).day().hour().minute().locale(l.locale)) ?? "—"
        default: "—"
        }
    }

    // A shared disclosure gutter keeps the column edges aligned in the header and each row.
    private struct RowDisclosureStyle: DisclosureGroupStyle {
        let language: AppLanguage

        func makeBody(configuration: Configuration) -> some View {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    configuration.isExpanded.toggle()
                } label: {
                    HStack(spacing: ModelUsageTable.columnSpacing) {
                        Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .frame(width: ModelUsageTable.disclosureWidth)
                            .accessibilityHidden(true)
                        configuration.label
                    }
                    .padding(ModelUsageTable.rowInset)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(configuration.isExpanded ? language.text("Expanded", "已展开") : language.text("Collapsed", "已折叠"))
                if configuration.isExpanded {
                    configuration.content.padding(.horizontal, ModelUsageTable.rowInset)
                }
            }
        }
    }
}

struct ModelUsageMetrics: View {
    let summary: UsageSummary
    let cost: String
    let language: AppLanguage

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), alignment: .leading)], alignment: .leading, spacing: 10) {
            ForEach([ModelUsageSort.tokens, .input, .output, .cacheHit, .cacheMiss, .cacheHitRate,
                     .cacheWrite, .cacheTokens, .reasoning, .cost]) { column in
                VStack(alignment: .leading, spacing: 4) {
                    Text(column.displayTitle(language)).font(.caption).foregroundStyle(.secondary)
                    Text(amount(column)).font(.system(.body, design: .monospaced).weight(.medium)).textSelection(.enabled)
                }
                .help(column == .cacheHitRate ? modelCacheRateHelp(language) : "")
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.36), in: RoundedRectangle(cornerRadius: 8))
    }

    private func amount(_ column: ModelUsageSort) -> String {
        if let count = column.measured(in: summary) { return count.displayText(language.locale) }
        if column == .cost { return cost }
        return modelCacheRate(summary, language: language)
    }
}

func modelCacheRate(_ summary: UsageSummary, language: AppLanguage) -> String {
    summary.cacheHitRate?.formatted(.percent.precision(.fractionLength(0...1)).locale(language.locale)) ?? "—"
}

func modelCacheRateHelp(_ language: AppLanguage) -> String {
    language.text("Cached input divided by input for requests that report both counts.",
                  "仅对同时报告输入与缓存命中的请求计算命中率。")
}

private extension ModelUsageSort {
    var cellAlignment: Alignment { self == .name ? .leading : .trailing }

    var minimumWidth: CGFloat {
        switch self {
        case .name: 156
        case .recent: 105
        case .events: 76
        default: 96
        }
    }

    func displayTitle(_ language: AppLanguage) -> String {
        switch self {
        case .name: language.text("Model", "模型")
        case .input: language.text("Input", "输入")
        case .output: language.text("Output", "输出")
        case .tokens: language.text("Total tokens", "Token 总量")
        case .cacheHit: language.text("Cache hits", "缓存命中")
        case .cacheMiss: language.text("Cache misses", "缓存未命中")
        case .cacheWrite: language.text("Cache writes", "缓存写入")
        case .cacheTokens: language.text("Cache tokens", "缓存 Token")
        case .reasoning: language.text("Reasoning", "推理")
        case .cost: language.text("Est. cost", "预估成本")
        case .cacheHitRate: language.text("Cache hit rate", "缓存命中率")
        case .events: language.text("Events", "事件")
        case .recent: language.text("Last used", "最近使用")
        }
    }

    func measured(in summary: UsageSummary) -> MeasuredCount? {
        switch self {
        case .tokens: summary.total
        case .input: summary.input
        case .output: summary.output
        case .cacheHit: summary.cacheHit
        case .cacheMiss: summary.cacheMiss
        case .cacheWrite: summary.cacheWrite
        case .cacheTokens: summary.cacheTokens
        case .reasoning: summary.reasoning
        default: nil
        }
    }
}
