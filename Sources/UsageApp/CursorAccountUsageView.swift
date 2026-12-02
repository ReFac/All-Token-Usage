import SwiftUI
import UsageCore

struct CursorAccountUsageView: View {
    let model: UsageAppModel
    let since: Date?
    var until: Date? = nil
    @State private var expanded = false
    @State private var showCSV = false

    private var l: AppLanguage { model.language }
    private var report: CursorAccountUsage? {
        if showCSV, let imported = model.snapshot.cursorImportedUsage { return imported }
        return model.snapshot.cursorAccountUsage ?? model.snapshot.cursorImportedUsage
    }

    var body: some View {
        let rows = report?.buckets.filter { bucket in
            (since.map { bucket.day >= $0 } ?? true) && (until.map { bucket.day.addingTimeInterval(86_400) <= $0 } ?? true)
        } ?? []
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                ProviderMark(provider: .cursor)
                Text(l.text("Grok Build account usage", "Grok Build 账户用量")).font(.headline)
                Spacer()
                Button(l.text("Refresh account usage", "刷新账户用量"), systemImage: "arrow.clockwise") {
                    model.requestCursorQuotaAccess()
                }
                .labelStyle(.iconOnly)
                .help(l.text("Refresh account usage", "刷新账户用量"))
                .disabled(model.isRefreshing)
            }

            if model.snapshot.cursorAccountUsage != nil, model.snapshot.cursorImportedUsage != nil {
                Picker(l.text("Account report", "账户用量来源"), selection: $showCSV) {
                    Text(l.text("Live dashboard", "账户面板")).tag(false)
                    Text(l.text("Imported CSV", "已导入的 CSV")).tag(true)
                }
                .pickerStyle(.segmented)
            }
            Text(report?.importedFromCSV == true
                ? l.text("Account events from the imported CSV, grouped by UTC day and model.", "从 CSV 导入的账户事件，按 UTC 日期和模型汇总。")
                : l.text("Account-wide billing events from the past 30 days. Daily buckets use UTC and can include events shown in conversations.",
                         "来自最近 30 天的整个账户计费事件。按 UTC 日期汇总，可能包含已在对话中展示的事件。"))
                .font(.caption).foregroundStyle(.secondary)
            if until != nil {
                Text(l.text("Only complete UTC days are included in the selected range.", "所选范围仅包含完整的 UTC 日期。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if report?.importedFromCSV != true, let message = model.snapshot.cursorAccountUsageMessage {
                Text(localizedMessage(message)).font(.caption).foregroundStyle(.secondary)
            }
            if let report {
                HStack(spacing: 4) {
                    Text(report.importedFromCSV == true ? l.text("CSV imported", "已导入 CSV") : l.text("Last synced", "上次同步"))
                    Text(report.fetchedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                }
                .font(.caption2).foregroundStyle(.secondary)

                if rows.isEmpty {
                    Text(l.text("No account usage for this period.", "此时段暂无账户用量。"))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    totals(rows)
                    bucketTable(rows)
                }
            } else if model.snapshot.cursorAccountUsageMessage == nil {
                Text(l.text("Waiting for the first account sync.", "等待首次同步账户用量。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .dashboardPanel()
    }

    private func totals(_ rows: [CursorAccountUsageBucket]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), alignment: .leading)], spacing: 8) {
            metric(l.text("Total tokens", "Token 总量"), sum(rows, \.resolvedTotal))
            metric(l.text("Input", "输入"), sum(rows, \.input))
            metric(l.text("Output", "输出"), sum(rows, \.output))
            metric(l.text("Cache reads", "缓存读取"), sum(rows, \.cachedInput))
            metric(l.text("Billing events", "计费事件"), rows.reduce(0) { $0 + $1.events }.formatted(.number.locale(l.locale)))
        }
        .padding(9)
        .background(.quaternary.opacity(0.36), in: RoundedRectangle(cornerRadius: 8))
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.body, design: .monospaced).weight(.medium)).textSelection(.enabled)
        }
    }

    private func bucketTable(_ rows: [CursorAccountUsageBucket]) -> some View {
        let shown = rows.prefix(expanded ? rows.count : 8)
        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                bucketRows(shown, narrow: false).frame(minWidth: 475)
                bucketRows(shown, narrow: true)
            }
            if rows.count > 8 {
                Button(expanded ? l.text("Show fewer days and models", "收起明细") : l.text("Show all days and models", "展开日期和模型明细")) {
                    expanded.toggle()
                }
                .buttonStyle(.link)
            }
        }
    }

    private func bucketRows(_ rows: ArraySlice<CursorAccountUsageBucket>, narrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !narrow {
                HStack(spacing: 8) {
                    Text(l.text("Day (UTC)", "日期（UTC）")).frame(width: 93, alignment: .leading)
                    Text(l.text("Model / source", "模型 / 来源")).frame(maxWidth: .infinity, alignment: .leading)
                    Text(l.text("Tokens", "Token 数")).frame(minWidth: 105, alignment: .trailing)
                    Text(l.text("Events", "事件")).frame(width: 60, alignment: .trailing)
                }
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                Divider()
                if narrow {
                    VStack(alignment: .leading, spacing: 5) {
                        bucketModel(row)
                        HStack(spacing: 6) {
                            Text(utcDay(row.day)).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            Text(bucketTokens(row) + " Token")
                            Text(l.text("\(eventCount(row)) events", "\(eventCount(row)) 个事件"))
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption.monospacedDigit())
                    }
                } else {
                    HStack(spacing: 8) {
                        Text(utcDay(row.day)).frame(width: 93, alignment: .leading)
                        bucketModel(row).frame(maxWidth: .infinity, alignment: .leading)
                        Text(bucketTokens(row)).frame(minWidth: 105, alignment: .trailing)
                        Text(eventCount(row)).frame(width: 60, alignment: .trailing)
                    }
                    .font(.callout.monospacedDigit())
                }
            }
        }
    }

    private func bucketModel(_ row: CursorAccountUsageBucket) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.model ?? l.text("Unknown model", "未知模型")).lineLimit(2)
            Text(row.source.map(sourceTitle) ?? l.text("Source unknown · account-wide", "来源未知 · 全账户"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func bucketTokens(_ row: CursorAccountUsageBucket) -> String {
        row.tokens.resolvedTotal?.formatted(.number.locale(l.locale)) ?? "—"
    }

    private func eventCount(_ row: CursorAccountUsageBucket) -> String {
        row.events.formatted(.number.locale(l.locale))
    }

    private func sum(_ rows: [CursorAccountUsageBucket], _ field: KeyPath<TokenCounts, Int64?>) -> String {
        var total: Int64 = 0
        var measured = 0
        for row in rows {
            guard let value = row.tokens[keyPath: field] else { continue }
            let (next, overflow) = total.addingReportingOverflow(value)
            if overflow { return "—" }
            total = next
            measured += 1
        }
        guard measured > 0 else { return "—" }
        return total.formatted(.number.locale(l.locale)) + (measured < rows.count ? " +" : "")
    }

    private func utcDay(_ date: Date) -> String {
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day().locale(l.locale)
        style.timeZone = .gmt
        return date.formatted(style)
    }

    private func sourceTitle(_ source: String) -> String {
        switch source {
        case "ide": "IDE"
        case "cli": "CLI"
        case "cloud": l.text("Cloud", "云端")
        default: source
        }
    }

    private func localizedMessage(_ message: String) -> String {
        guard l.isChinese else { return l.accountNote(message) }
        switch message {
        case "Allow Cursor sign-in access to load dashboard token usage.": return "允许访问 Grok Build 登录状态后可读取账户用量。"
        case "Sign in to Cursor to load dashboard token usage.": return "登录 Grok Build 后可读取账户用量。"
        case "Cursor dashboard token usage is temporarily unavailable.": return "Grok Build 账户用量暂不可用。"
        case "Cursor dashboard returned an incomplete usage history.": return "Grok Build 返回的用量历史不完整。"
        default: return l.accountNote(message)
        }
    }
}
