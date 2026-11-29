import SwiftUI
import WidgetKit

struct UsageWidgetView: View {
    let entry: UsageWidgetEntry
    let layout: WidgetLayout

    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var usesGlass: Bool {
        renderingMode == .fullColor && !reduceTransparency &&
            (entry.material == .glass || (entry.material == .app && entry.data?.glass == true))
    }
    private var l: WidgetLanguage { WidgetLanguage(locale: entry.data?.language.map(Locale.init(identifier:)) ?? locale) }
    private var surfaceScheme: ColorScheme {
        // WidgetKit manages the presentation in accented and vibrant modes.
        guard renderingMode == .fullColor else { return colorScheme }
        switch entry.appearance {
        case .system: return entry.data?.darkAppearance.map { $0 ? .dark : .light } ?? colorScheme
        case .followSystem: return colorScheme
        case .light: return .light
        case .dark: return .dark
        }
    }
    private var palette: WidgetPalette { WidgetPalette(accent: entry.accent, scheme: surfaceScheme) }
    private var compact: Bool { family == .systemSmall }
    private var expanded: Bool { family == .systemLarge || family == .systemExtraLarge }
    private var providerTitle: String { entry.provider.map(widgetProviderName) ?? l.text("All CLIs", "全部 CLI") }

    var body: some View {
        let data = WidgetDataView(entry: entry)
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            header
            switch layout {
            case .totals: totals(data)
            case .activity: activity(data)
            case .overview: overview(data)
            case .models: models(data)
            case .quota: quotas(data)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(renderingMode == .fullColor ? palette.foreground : Color.primary)
        .containerBackground(for: .widget) {
            if usesGlass {
                let tint = palette.dark ? Color.black.opacity(0.34) : Color.white.opacity(0.48)
                Color.clear.glassEffect(.regular.tint(tint), in: .rect(cornerRadius: 20))
            } else {
                palette.background
            }
        }
        .environment(\.colorScheme, surfaceScheme)
        .widgetURL(layout.deepLink(provider: entry.provider, host: entry.host))
    }

    private var header: some View {
        let parts: (String, String) = switch layout {
        case .totals: (l.text("Token totals", "Token 总量"), "waveform.path")
        case .activity: (l.text("Activity calendar", "活动日历"), "calendar")
        case .overview: (l.text("Usage overview", "用量概览"), "chart.bar.xaxis")
        case .models: (l.text("Top models", "模型排行"), "chart.bar.doc.horizontal")
        case .quota: (l.text("Plan quota", "套餐配额"), "gauge.with.dots.needle.50percent")
        }
        let scope = entry.host.id == WidgetHostEntity.local.id ? nil : entry.host.title(l)
        return HStack(spacing: 5) {
            Image(systemName: parts.1)
                .foregroundStyle(palette.accent)
                .widgetAccentable()
                .accessibilityHidden(true)
            Text(parts.0).fontWeight(.semibold).lineLimit(1).layoutPriority(1)
            if !compact || scope != nil {
                Spacer(minLength: 2)
                let details = [compact ? nil : providerTitle, scope].compactMap { $0 }.joined(separator: " · ")
                Text(details).foregroundStyle(palette.secondary).lineLimit(1)
            }
        }
        .font(.system(size: compact ? 12 : 13, weight: .medium))
        .accessibilityAddTraits(.isHeader)
    }

    private func totals(_ data: WidgetDataView) -> some View {
        let today = data.summary(for: .today)
        let selection = data.summary(for: entry.period)
        let trend = data.points(for: entry.period == .today ? .week : entry.period)
        return VStack(alignment: .leading, spacing: 3) {
            if entry.period == .today {
                metric(l.text("Today", "今天"), today, emphasized: true)
            } else if compact {
                metric(l.text("Today", "今天"), today, emphasized: true)
                metric(entry.period.title(l), selection)
            } else {
                HStack(alignment: .top, spacing: 14) {
                    metric(l.text("Today", "今天"), today, emphasized: true)
                    metric(entry.period.title(l), selection, emphasized: true)
                }
            }
            if trend.contains(where: { $0.total != nil }) {
                WidgetTrend(points: trend, style: .line, palette: palette)
                    .frame(minHeight: 20, maxHeight: expanded ? 87 : 49)
                    .accessibilityLabel(l.text("Daily token trend", "每日 Token 趋势"))
            } else {
                Spacer(minLength: 0)
                Text(l.text("No measured trend", "暂无已测量的趋势"))
                    .font(.caption2).foregroundStyle(palette.secondary)
            }
        }
    }

    private func activity(_ data: WidgetDataView) -> some View {
        let points = data.points(for: entry.period)
        let count = points.filter { $0.events > 0 }.count
        let summary = data.summary(for: entry.period)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(tokenLabel(summary.total, partial: summary.totalIsPartial))
                    .font(.system(size: expanded ? 28 : 20, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text(l.text("tokens", "Token")).font(.caption).foregroundStyle(palette.secondary)
                Spacer(minLength: 4)
                Text(l.text("\(count) active days", "\(count) 个活跃日"))
                    .font(.caption).foregroundStyle(palette.secondary).lineLimit(1)
            }
            WidgetCalendar(points: points, palette: palette, language: l)
                .frame(minHeight: 70)
                .accessibilityLabel(l.text("Daily activity calendar, \(count) active days", "每日活动日历，\(count) 个活跃日"))
            if expanded {
                HStack {
                    Text(entry.period.title(l))
                    Spacer()
                    Text(l.text("Less", "少"))
                    ForEach([0.14, 0.35, 0.58, 0.85], id: \.self) { opacity in
                        RoundedRectangle(cornerRadius: 2).fill(palette.accent.opacity(opacity)).frame(width: 9, height: 9)
                    }
                    Text(l.text("More", "多"))
                }
                .font(.caption2).foregroundStyle(palette.secondary)
                .accessibilityHidden(true)
            }
        }
    }

    private func overview(_ data: WidgetDataView) -> some View {
        let plotPeriod: WidgetPeriod = entry.period == .today ? .week : entry.period
        let points = data.points(for: plotPeriod)
        let top = data.ranks(for: entry.period, language: l)
        return VStack(alignment: .leading, spacing: expanded ? 10 : 6) {
            HStack(spacing: 8) {
                metric(l.text("Today", "今天"), data.summary(for: .today), emphasized: expanded)
                metric(l.text("7 days", "7 天"), data.summary(for: .week), emphasized: expanded)
                metric(l.text("30 days", "30 天"), data.summary(for: .month), emphasized: expanded)
            }
            if points.contains(where: { $0.total != nil }) {
                WidgetTrend(points: points, style: .bars, palette: palette)
                    .frame(minHeight: expanded ? 37 : 22, maxHeight: expanded ? 118 : 43)
                    .accessibilityLabel(l.text("Daily token bars", "每日 Token 柱状图"))
            }
            if expanded {
                Group {
                    Text(l.text("Model mix", "模型分布")).font(.caption.weight(.semibold))
                    rankingRows(top, count: 4)
                }
            } else if let first = top.first {
                rankLine(first, index: 0, maximum: first.total)
            }
            if top.isEmpty && !points.contains(where: { $0.total != nil }) { emptyUsage }
        }
    }

    private func models(_ data: WidgetDataView) -> some View {
        let ranks = data.ranks(for: entry.period, language: l)
        return VStack(alignment: .leading, spacing: compact ? 5 : 7) {
            Text(entry.period.title(l)).font(.caption2).foregroundStyle(palette.secondary)
            if ranks.isEmpty { emptyUsage }
            else { rankingRows(ranks, count: compact ? 3 : 4) }
        }
    }

    private func rankingRows(_ top: [WidgetRankedModel], count: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(top.prefix(count).enumerated()), id: \.element.id) { index, model in
                rankLine(model, index: index, maximum: top.first?.total ?? 0)
            }
        }
    }

    private func rankLine(_ model: WidgetRankedModel, index: Int, maximum: Int64) -> some View {
        let label = tokenLabel(model.total, partial: model.isPartial)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(verbatim: model.name).lineLimit(1)
                Spacer(minLength: 2)
                Text(label).monospacedDigit().foregroundStyle(palette.secondary).fixedSize()
            }
            allowanceBar(value: Double(model.total) / Double(max(1, maximum)), color: palette.rankColor(index))
                .frame(height: 3)
        }
        .font(.system(size: compact ? 10 : 11, weight: .medium))
        .accessibilityElement(children: .combine)
    }

    private func quotas(_ data: WidgetDataView) -> some View {
        let accounts = data.accounts.map { account in
            // A window can expire between app snapshots. Keep active windows in their saved preference order.
            let windows = account.windows.sorted {
                ($0.resetsAt ?? .distantFuture) > entry.date && ($1.resetsAt ?? .distantFuture) <= entry.date
            }
            return (account: account, windows: windows)
        }
        let periods = accounts.map { $0.windows.count }.max() ?? 0
        let windows = (0..<periods).flatMap { index in
            accounts.compactMap { account, windows -> (account: UsageWidgetAccount, window: UsageWidgetWindow)? in
                guard windows.indices.contains(index) else { return nil }
                return (account, windows[index])
            }
        }
        return VStack(alignment: .leading, spacing: expanded ? 8 : 5) {
            if windows.isEmpty {
                Text(l.text("No reported quotas", "暂无可用配额"))
                    .font(.caption).foregroundStyle(palette.secondary)
                Text(l.text("Check your accounts in All Token Usage.", "请在 All Token Usage 中检查账户。"))
                    .font(.caption2).foregroundStyle(palette.secondary)
            } else {
                ForEach(Array(windows.prefix(expanded ? 7 : compact ? 2 : 3).enumerated()), id: \.offset) { index, item in
                    quotaRow(account: item.account, window: item.window, color: palette.rankColor(index))
                }
            }
        }
    }

    private func quotaRow(account: UsageWidgetAccount, window: UsageWidgetWindow, color: Color) -> some View {
        let value = window.remainingPercent / 100
        let percent = value.formatted(.percent.precision(.fractionLength(0...1)).locale(l.locale))
        let label = quotaName(window.name)
        let owner = account.accountName ?? (entry.provider == nil ? widgetProviderName(account.provider) : nil)
        let host = entry.host.id == "all" ? account.origin : nil
        let title = [owner, label].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(verbatim: title).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 1)
                Text(l.text("\(percent) left", "剩余 \(percent)"))
                    .monospacedDigit().fixedSize().foregroundStyle(palette.secondary)
            }
            allowanceBar(value: value, color: color).frame(height: 4)
            if host != nil || expanded || !compact || window.resetsAt != nil {
                HStack(spacing: 3) {
                    if let host {
                        Text(host).lineLimit(1)
                    }
                    if let amount = window.remainingAmount, !compact {
                        Text(quotaAmount(amount, unit: window.unit)).lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    if let reset = window.resetsAt {
                        if reset <= entry.date {
                            Text(l.text("Reset due", "等待重置"))
                        } else {
                            let relative = quotaResetDuration(reset)
                            Text(l.text("Resets \(relative)", "\(relative)重置"))
                        }
                    }
                }
                .font(.system(size: 9)).foregroundStyle(palette.secondary)
            }
        }
        .font(.system(size: compact ? 10 : 11, weight: .medium))
        .privacySensitive()
        .accessibilityElement(children: .combine)
    }

    private func quotaResetDuration(_ time: Date) -> String {
        time.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated).locale(l.locale))
    }

    private func quotaName(_ value: String) -> String {
        guard l.chinese else { return value }
        return value.replacingOccurrences(of: "Five-hour limit", with: "5 小时配额")
            .replacingOccurrences(of: "Weekly limit", with: "每周配额")
            .replacingOccurrences(of: "Monthly membership credits", with: "每月会员积分")
            .replacingOccurrences(of: "Monthly limit", with: "每月配额")
            .replacingOccurrences(of: "Cursor Models", with: "Cursor 模型")
            .replacingOccurrences(of: "Other Models", with: "其他模型")
            .replacingOccurrences(of: "Plan", with: "套餐")
    }

    private func quotaAmount(_ amount: Double, unit: String?) -> String {
        if unit?.lowercased() == "usd" { return amount.formatted(.currency(code: "USD").locale(l.locale)) }
        let number = amount.formatted(.number.notation(.compactName).locale(l.locale))
        let label = switch unit?.lowercased() {
        case "credit", "credits": l.text("credits", "积分")
        case "request", "requests": l.text("requests", "次请求")
        case "token", "tokens": l.text("tokens", "Token")
        default: unit ?? ""
        }
        return label.isEmpty ? number : number + " " + label
    }

    private func metric(_ title: String, _ summary: WidgetPeriodSummary, emphasized: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: compact ? 9 : 10, weight: .medium)).foregroundStyle(palette.secondary)
            Text(tokenLabel(summary.total, partial: summary.totalIsPartial))
                .font(.system(size: emphasized ? (compact ? 21 : 25) : 15, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.68)
                .accessibilityLabel(l.text("Tokens", "Token") + " " + tokenLabel(summary.total, partial: summary.totalIsPartial))
            Text(costLabel(summary.cost, partial: summary.costIsPartial))
                .font(.system(size: compact ? 9 : 10, weight: .medium))
                .lineLimit(1).minimumScaleFactor(0.72)
                .foregroundStyle(palette.secondary)
                .accessibilityLabel(l.text("Estimated USD cost", "估算美元成本") + " " + costLabel(summary.cost, partial: summary.costIsPartial))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
        .accessibilityElement(children: .combine)
    }

    private func tokenLabel(_ total: Int64?, partial: Bool) -> String {
        guard let total else { return "—" }
        return total.formatted(.number.notation(.compactName).locale(l.locale)) + (partial ? "+" : "")
    }

    private func costLabel(_ cost: Double?, partial: Bool) -> String {
        guard let cost else { return "—" }
        return cost.formatted(.currency(code: "USD").locale(l.locale)) + (partial ? "+" : "")
    }

    private var emptyUsage: some View {
        Text(l.text("No measured usage", "暂无已测量的用量")).font(.caption).foregroundStyle(palette.secondary)
    }

    private func allowanceBar(value: Double, color: Color) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(palette.track)
                Capsule().fill(color).frame(width: proxy.size.width * min(1, max(0, value)))
            }
        }
        .accessibilityHidden(true)
    }
}
