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
        !reduceTransparency &&
            (entry.material == .glass || entry.material == .clearGlass || (entry.material == .app && entry.data?.glass == true))
    }
    private var clearGlass: Bool { entry.material == .clearGlass || (entry.material == .app && entry.data?.clearGlass == true) }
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
            case .quota:
                WidgetQuotaView(accounts: data.accounts, entry: entry, language: l, palette: palette, narrow: compact, large: expanded)
            case .speed: outputSpeed
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(renderingMode == .fullColor ? palette.foreground : Color.primary)
        .containerBackground(for: .widget) {
            if usesGlass && renderingMode == .fullColor {
                let tint = palette.dark ? Color.black.opacity(0.34) : Color.white.opacity(0.48)
                Rectangle().fill(clearGlass ? .ultraThinMaterial : .thinMaterial)
                    .overlay { tint.opacity(clearGlass ? 0.22 : 0.75) }
                    .glassEffect(clearGlass ? .clear : .regular.tint(tint), in: .rect(cornerRadius: 20))
            } else if usesGlass {
                palette.background.opacity(clearGlass ? 0.22 : 0.58)
            } else {
                palette.background
            }
        }
        .environment(\.colorScheme, surfaceScheme)
        .widgetURL(layout.deepLink(provider: entry.provider, host: entry.host, period: entry.period))
    }

    private var header: some View {
        let parts: (String, String) = switch layout {
        case .totals: (l.text("Token totals", "Token 总量"), "waveform.path")
        case .activity: (l.text("Activity calendar", "活动日历"), "calendar")
        case .overview: (l.text("Usage overview", "用量概览"), "chart.bar.xaxis")
        case .models: (l.text("Top models", "模型排行"), "chart.bar.doc.horizontal")
        case .quota: (l.text("Plan quota", "套餐配额"), "gauge.with.dots.needle.50percent")
        case .speed: (l.text("Output token speed", "输出 Token 速度"), "speedometer")
        }
        let scope = entry.host.title(l)
        return HStack(spacing: 5) {
            Image(systemName: parts.1)
                .foregroundStyle(palette.accent)
                .widgetAccentable()
                .accessibilityHidden(true)
            Text(parts.0).fontWeight(.semibold).lineLimit(1).layoutPriority(1)
            if layout == .quota {
                Spacer(minLength: 2)
                if !compact {
                    Text(scope).foregroundStyle(palette.secondary).lineLimit(1).truncationMode(.middle)
                }
                Text(l.text("Used", "已用")).foregroundStyle(palette.secondary).fixedSize()
            } else {
                Spacer(minLength: 2)
                let details = compact || entry.provider == nil ? scope : providerTitle + " · " + scope
                Text(details).foregroundStyle(palette.secondary).lineLimit(1)
            }
        }
        .font(.system(size: compact ? 12 : 13, weight: .medium))
        .accessibilityAddTraits(.isHeader)
    }

    private var outputSpeed: some View {
        let value = entry.isPlaceholder ? 42.8 : entry.speed?.rate(provider: entry.provider, host: entry.host.id, at: entry.date)
        return VStack(alignment: .leading, spacing: 3) {
            Spacer(minLength: 0)
            if let value {
                Text(value.formatted(.number.precision(.fractionLength(1)).locale(l.locale)))
                    .font(.system(size: compact ? 29 : 34, weight: .semibold, design: .rounded))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                Text(l.text("tokens/s", "Token/秒")).font(.caption).foregroundStyle(palette.secondary)
            } else {
                Text(l.text("No recent output", "暂无近期输出"))
                    .font(.subheadline.weight(.medium)).foregroundStyle(palette.secondary)
            }
            Spacer(minLength: 0)
            if value != nil, let speed = entry.speed {
                HStack(spacing: 4) {
                    Text(l.text("Sampled at", "采样时间"))
                    Text(speed.sampledAt, style: .time).monospacedDigit()
                }
                .font(.caption2).foregroundStyle(palette.secondary)
            }
        }
    }

    private func totals(_ data: WidgetDataView) -> some View {
        let today = data.summary(for: .today)
        let selection = data.summary(for: entry.period)
        let trend = data.points(for: entry.period)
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
                    .accessibilityLabel(entry.period.hourly ? l.text("Hourly token trend", "每小时 Token 趋势") : l.text("Daily token trend", "每日 Token 趋势"))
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
        let hourly = entry.period.hourly
        let active = hourly ? l.text("\(count) active hours", "\(count) 个活跃小时") : l.text("\(count) active days", "\(count) 个活跃日")
        let summary = data.summary(for: entry.period)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(tokenLabel(summary.total, partial: summary.totalIsPartial))
                    .font(.system(size: expanded ? 28 : 20, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text(l.text("tokens", "Token")).font(.caption).foregroundStyle(palette.secondary)
                Spacer(minLength: 4)
                Text(active)
                    .font(.caption).foregroundStyle(palette.secondary).lineLimit(1)
            }
            WidgetCalendar(points: points, palette: palette, language: l, hourly: hourly)
                .frame(minHeight: 70)
                .accessibilityLabel(active)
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
        let primary: WidgetPeriod = entry.period == .last24h ? .last24h : .today
        let points = data.points(for: entry.period)
        let top = data.ranks(for: entry.period, language: l)
        return VStack(alignment: .leading, spacing: expanded ? 10 : 6) {
            HStack(spacing: 8) {
                metric(primary.title(l), data.summary(for: primary), emphasized: expanded)
                metric(l.text("7 days", "7 天"), data.summary(for: .week), emphasized: expanded)
                metric(l.text("30 days", "30 天"), data.summary(for: .month), emphasized: expanded)
            }
            if points.contains(where: { $0.total != nil }) {
                WidgetTrend(points: points, style: .bars, palette: palette)
                    .frame(minHeight: expanded ? 37 : 22, maxHeight: expanded ? 118 : 43)
                    .accessibilityLabel(entry.period.hourly ? l.text("Hourly token bars", "每小时 Token 柱状图") : l.text("Daily token bars", "每日 Token 柱状图"))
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
        return TokenCountDisplay.compact(total) + (partial ? "+" : "")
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
