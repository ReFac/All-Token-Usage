import SwiftUI
import UsageCore

struct HistoryProjectKey: Codable, Hashable, Sendable {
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

struct HistoryProjectGroup: Identifiable, Sendable {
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

    var knownModelNames: [String] { Set(records.lazy.compactMap(\.model)).sorted() }

    func displayModel(_ l: AppLanguage, names: [String]) -> String? {
        if names.count > 1 { return l.text("Mixed models", "多个模型") }
        return names.first ?? (records.isEmpty ? nil : l.text("Unknown model", "未知模型"))
    }

    var providerLabel: String {
        let surface = source == "ide" ? "IDE" : source == "cli" ? "CLI" : nil
        return [id.provider.name, surface].compactMap { $0 }.joined(separator: " · ")
    }

    func matchesHistory(_ query: String, language: AppLanguage, modelNames: [String]) -> Bool {
        query.isEmpty || [displayTitle(language), project ?? "", providerLabel, id.origin ?? ""]
            .contains { $0.localizedStandardContains(query) }
            || modelNames.contains { $0.localizedStandardContains(query) }
            || members.contains { $0.conversationID.localizedStandardContains(query) }
    }
}

struct RecentConversationRow: Identifiable, Sendable {
    let id: ConversationKey
    let project: HistoryProjectKey
    let title: String
    let providerLabel: String
    let latest: Date?
    let modelLabel: String?
    let modelNames: [String]
    let usage: UsageSummary

    init(_ item: ConversationUsage, language: AppLanguage, pricing: PricingCatalog) {
        id = item.id
        project = HistoryProjectKey(item)
        title = item.displayTitle(language)
        providerLabel = item.providerLabel
        latest = item.latest
        modelNames = item.knownModelNames
        modelLabel = item.displayModel(language, names: modelNames)
        usage = UsageSummary(item.records, pricing: pricing)
    }
}

struct RecentConversationRows: View {
    let rows: [RecentConversationRow]
    let language: AppLanguage
    let openProject: (HistoryProjectKey) -> Void
    let open: (RecentConversationRow) -> Void

    private var l: AppLanguage { language }

    var body: some View {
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

    private func tableRow(_ row: RecentConversationRow) -> some View {
        HStack(spacing: 8) {
            projectButton(row)
                .frame(width: 110, alignment: .leading)
            Button { open(row) } label: {
                HStack(spacing: 8) {
                    itemTitle(row).frame(minWidth: 110, maxWidth: .infinity, alignment: .leading)
                    date(row.latest, stacked: true).frame(width: 79, alignment: .leading)
                    Text(row.modelLabel ?? "—")
                        .lineLimit(1).frame(width: 84, alignment: .leading)
                        .help(row.modelNames.joined(separator: ", "))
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

    private func narrowRow(_ row: RecentConversationRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                projectButton(row)
                Spacer(minLength: 0)
                date(row.latest)
            }
            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            Button { open(row) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        itemTitle(row)
                        Spacer(minLength: 0)
                        Text(row.modelLabel ?? "—").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            .help(row.modelNames.joined(separator: ", "))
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

    private func itemTitle(_ item: RecentConversationRow) -> some View {
        HStack(spacing: 4) {
            ProviderMark(provider: item.id.provider, size: 16)
            Text(item.title).font(.caption.weight(.medium)).lineLimit(1)
        }
        .help(item.providerLabel + " · " + item.title)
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

    private func projectButton(_ item: RecentConversationRow) -> some View {
        let key = item.project
        return Button { openProject(key) } label: {
            Text(key.title(l)).foregroundStyle(.tint).lineLimit(1)
        }
        .buttonStyle(.plain)
        .help(key.filterTitle(l))
        .accessibilityHint(l.text("Shows the project's token usage and conversations", "查看此项目的 Token 用量及对话"))
    }

    private func events(_ row: RecentConversationRow) -> String {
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
