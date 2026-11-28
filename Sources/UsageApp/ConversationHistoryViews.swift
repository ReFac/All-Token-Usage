import SwiftUI
import UsageCore

struct HistoryProjectKey: Codable, Hashable {
    let path: String?
    let origin: String?

    init(_ item: ConversationUsage) {
        self.init(path: item.project, origin: item.id.origin)
    }

    init(path: String?, origin: String?) {
        self.path = path
        self.origin = origin
    }

    var stableID: String {
        [path, origin].map { field in
            guard let field else { return "-" }
            return "\(field.utf8.count):\(field)"
        }.joined()
    }

    func title(_ language: AppLanguage) -> String {
        guard let path else { return language.text("No project", "未归属项目") }
        return path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
    }

    func filterTitle(_ language: AppLanguage) -> String {
        [path ?? title(language), origin].compactMap { $0 }.joined(separator: " · ")
    }
}

struct HistoryProjectGroup: Identifiable {
    let id: HistoryProjectKey
    let conversations: [ConversationUsage]

    static func group(_ conversations: [ConversationUsage]) -> [Self] {
        Dictionary(grouping: conversations, by: HistoryProjectKey.init).map { Self(id: $0.key, conversations: $0.value) }
            .sorted { left, right in
                let l = left.conversations.first?.latest ?? .distantPast
                let r = right.conversations.first?.latest ?? .distantPast
                if l != r { return l > r }
                let lhs = left.id.path ?? ""
                let rhs = right.id.path ?? ""
                if lhs != rhs { return lhs.localizedStandardCompare(rhs) == .orderedAscending }
                return (left.id.origin ?? "") < (right.id.origin ?? "")
            }
    }
}

extension ConversationUsage {
    func displayTitle(_ l: AppLanguage) -> String {
        if isUnlinkedReviewGroup { return l.text("Automatic reviews", "自动审核") }
        guard title == id.conversationID || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return title }
        return l.text("Untitled conversation", "未命名对话") + " · " + String(id.conversationID.prefix(8))
    }

    var knownModelNames: [String] { Set(records.compactMap(\.model)).sorted() }

    func displayModel(_ l: AppLanguage) -> String? {
        let names = knownModelNames
        if names.count > 1 { return l.text("Mixed models", "多个模型") }
        return names.first ?? (records.isEmpty ? nil : l.text("Unknown model", "未知模型"))
    }

    var providerLabel: String {
        let surface = source == "ide" ? "IDE" : source == "cli" ? "CLI" : nil
        return [id.provider.name, surface].compactMap { $0 }.joined(separator: " · ")
    }

    func matchesHistory(_ query: String, language: AppLanguage) -> Bool {
        query.isEmpty || [displayTitle(language), project ?? "", providerLabel, id.origin ?? ""]
            .contains { $0.localizedStandardContains(query) }
            || knownModelNames.contains { $0.localizedStandardContains(query) }
            || members.contains { $0.conversationID.localizedStandardContains(query) }
    }
}

struct RecentConversationRows: View {
    let items: [ConversationUsage]
    let pricing: PricingCatalog
    let language: AppLanguage
    let openProject: (HistoryProjectKey) -> Void
    let open: (ConversationUsage) -> Void

    private var l: AppLanguage { language }

    var body: some View {
        let rows = items.map { Row(item: $0, usage: UsageSummary($0.records, pricing: pricing)) }
        ViewThatFits(in: .horizontal) {
            VStack(spacing: 0) {
                tableHeader
                ForEach(rows) { row in
                    Divider()
                    tableRow(row)
                }
            }
            .frame(minWidth: 644)

            VStack(spacing: 0) {
                ForEach(rows) { row in
                    Divider()
                    narrowRow(row)
                }
            }
        }
    }

    private struct Row: Identifiable {
        let item: ConversationUsage
        let usage: UsageSummary

        var id: ConversationKey { item.id }
    }

    private var tableHeader: some View {
        HStack(spacing: 8) {
            Text(l.text("Project", "项目")).frame(width: 110, alignment: .leading)
            Text(l.text("Conversation", "对话")).frame(minWidth: 110, maxWidth: .infinity, alignment: .leading)
            Text(l.text("Last active", "最近活动")).frame(width: 79, alignment: .leading)
            Text(l.text("Model", "模型")).frame(width: 84, alignment: .leading)
            numeric(l.text("Events", "事件"), width: 38)
            numeric(l.text("Input", "输入"))
            numeric(l.text("Output", "输出"))
            numeric(l.text("Total", "合计"))
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.bottom, 6)
        .accessibilityHidden(true)
    }

    private func tableRow(_ row: Row) -> some View {
        HStack(spacing: 8) {
            projectButton(row.item)
                .frame(width: 110, alignment: .leading)
            Button { open(row.item) } label: {
                HStack(spacing: 8) {
                    itemTitle(row.item).frame(minWidth: 110, maxWidth: .infinity, alignment: .leading)
                    date(row.item.latest, stacked: true).frame(width: 79, alignment: .leading)
                    Text(row.item.displayModel(l) ?? "—")
                        .lineLimit(1).frame(width: 84, alignment: .leading)
                        .help(row.item.knownModelNames.joined(separator: ", "))
                    numeric(events(row), width: 38).accessibilityLabel(l.text("Events \(events(row))", "\(events(row)) 个事件"))
                    numeric(row.usage.input.displayText(l.locale)).accessibilityLabel(l.text("Input tokens", "输入 Token") + " " + row.usage.input.displayText(l.locale))
                    numeric(row.usage.output.displayText(l.locale)).accessibilityLabel(l.text("Output tokens", "输出 Token") + " " + row.usage.output.displayText(l.locale))
                    numeric(row.usage.total.displayText(l.locale)).accessibilityLabel(l.text("Total tokens", "总 Token") + " " + row.usage.total.displayText(l.locale))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private func narrowRow(_ row: Row) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                projectButton(row.item)
                Spacer(minLength: 0)
                date(row.item.latest)
            }
            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            Button { open(row.item) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        itemTitle(row.item)
                        Spacer(minLength: 0)
                        Text(row.item.displayModel(l) ?? "—").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            .help(row.item.knownModelNames.joined(separator: ", "))
                    }
                    HStack(spacing: 7) {
                        narrowMetric(l.text("Events", "事件"), events(row))
                        narrowMetric(l.text("Input", "输入"), row.usage.input.displayText(l.locale))
                        narrowMetric(l.text("Output", "输出"), row.usage.output.displayText(l.locale))
                        narrowMetric(l.text("Total", "合计"), row.usage.total.displayText(l.locale))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func itemTitle(_ item: ConversationUsage) -> some View {
        HStack(spacing: 4) {
            ProviderMark(provider: item.id.provider, size: 16)
            Text(item.displayTitle(l)).font(.caption.weight(.medium)).lineLimit(1)
        }
        .help(item.providerLabel + " · " + item.displayTitle(l))
    }

    private func date(_ value: Date?, stacked: Bool = false) -> some View {
        Group {
            if let value {
                if stacked {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(value, format: .dateTime.month(.abbreviated).day())
                        Text(value, format: .dateTime.hour().minute())
                    }
                } else {
                    Text(value, format: .dateTime.month(.abbreviated).day().hour().minute())
                }
            } else { Text("—") }
        }
        .foregroundStyle(.secondary)
    }

    private func projectButton(_ item: ConversationUsage) -> some View {
        let key = HistoryProjectKey(item)
        return Button { openProject(key) } label: {
            Text(key.title(l)).foregroundStyle(.tint).lineLimit(1)
        }
        .buttonStyle(.plain)
        .help(key.filterTitle(l))
        .accessibilityHint(l.text("Shows the project's token usage and conversations", "查看此项目的 Token 用量及对话"))
    }

    private func events(_ row: Row) -> String {
        row.usage.eventCount > 0 ? row.usage.eventCount.formatted(.number.locale(l.locale)) : "—"
    }

    private func numeric(_ value: String, width: CGFloat = 61) -> some View {
        Text(value).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            .frame(width: width, alignment: .trailing)
    }

    private func narrowMetric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption.monospacedDigit()).minimumScaleFactor(0.75)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
