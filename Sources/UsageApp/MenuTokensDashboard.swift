import SwiftUI
import UsageCore
import WidgetData

struct MenuTokensDashboard: View {
    @Bindable var model: UsageAppModel
    let now: Date
    let origin: UsageOrigin

    @Environment(\.appPalette) private var palette
    @State private var build: (key: BuildKey, analytics: MenuTokenAnalytics)?

    private var l: AppLanguage { model.language }
    private var settings: MenuBarPreferences { model.settings.menuBar }

    private struct BuildKey: Equatable {
        let revision: Int
        let minute: Date
        let origin: UsageOrigin
        let activityMonths: Int
        let excluded: [Provider]
        let enabled: Bool
    }

    var body: some View {
        let shown = settings.tokenSections
        let excluded = Provider.allCases.filter { model.settings.sourcePreference(for: $0).mode == .removed }
        let calendar = Calendar.current
        let enabled = shown.cards || shown.heatmap || shown.trend || shown.models
        let key = BuildKey(revision: model.tokenMenuRevision, minute: calendar.dateInterval(of: .minute, for: now)?.start ?? now,
                           origin: origin, activityMonths: model.settings.menuActivityCalendarMonths,
                           excluded: excluded, enabled: enabled)
        Group {
            if !enabled {
                Text(l.text("Choose token sections in Menu bar settings.", "请在菜单栏设置中选择要显示的用量模块。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(13)
            } else if let build, build.key.origin == origin, build.key.activityMonths == key.activityMonths {
                let analytics = build.analytics
                let count = min(4, analytics.models[settings.tokenTrendRange]?.count ?? 0)
                let height = 18 + (shown.cards ? 65 : 0) + (shown.heatmap ? 132 : 0)
                    + (shown.trend ? 127 : 0) + (shown.models ? 40 + 25 * count : 0)
                if height > 436 {
                    ScrollView { sections(shown, data: analytics) }.frame(height: 436)
                } else {
                    sections(shown, data: analytics)
                }
            } else {
                Color.clear.frame(height: 28).accessibilityHidden(true)
            }
        }
        .task(id: key) {
            guard build?.key != key, enabled else { return }
            let snapshot = activeSnapshot()
            let work = Task.detached(priority: .utility) {
                MenuTokenAnalytics(snapshot: snapshot, now: now, calendar: calendar, origin: key.origin)
            }
            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            guard !Task.isCancelled else { return }
            build = (key, result)
        }
    }

    private func activeSnapshot() -> UsageSnapshot {
        var snapshot = model.snapshot
        snapshot.settings = model.settings
        return snapshot
    }

    private func sections(_ shown: MenuTokenSections, data: MenuTokenAnalytics) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if shown.cards { cards(data) }
            if shown.heatmap {
                section(l.text("Activity calendar", "活动日历")) {
                    MenuTokenHeatmap(days: data.activity, calendar: data.calendar, language: l,
                                     selectedDay: $model.interface.menuActivityDay)
                }
            }
            if shown.trend { trend(data) }
            if shown.models { modelRows(data) }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
    }

    private func cards(_ data: MenuTokenAnalytics) -> some View {
        HStack(spacing: 6) {
            ForEach([MenuTokenTrendRange.day, .last24h, .week, .month]) { range in
                let summary = data.cards[range]
                let total = summary.map { tokenLabel($0.total) } ?? "—"
                VStack(alignment: .leading, spacing: 3) {
                    Text(range.cardTitle(l)).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                    Text(total).font(.system(size: 16, weight: .semibold, design: .rounded)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .accessibilityLabel(summary.map { tokenLabel($0.total, compact: false) } ?? total)
                    if let cost = summary?.cost, cost.pricedEvents > 0 {
                        let dollars = cost.estimatedUSD.formatted(.currency(code: "USD").precision(.fractionLength(2...4)).locale(l.locale))
                        Text("≈" + dollars + (cost.unpricedEvents > 0 ? "+" : ""))
                            .font(.system(size: 9)).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .accessibilityLabel(l.text("Estimated cost", "估算成本") + " " + dollars)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 43, alignment: .topLeading)
                .padding(7)
                .background(palette.panel, in: RoundedRectangle(cornerRadius: 7))
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func trend(_ data: MenuTokenAnalytics) -> some View {
        let range = settings.tokenTrendRange
        let points = data.trends[range] ?? []
        return VStack(alignment: .leading, spacing: 4) {
            Text(l.text("Token trend", "Token 趋势")).font(.caption.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Picker(l.text("Trend period", "趋势时间范围"), selection: Binding(
                get: { settings.tokenTrendRange },
                set: { value in model.modifySettings { $0.menuBar.tokenTrendRange = value } }
            )) {
                ForEach(MenuTokenTrendRange.allCases) { value in Text(value.title(l)).tag(value) }
            }
            .pickerStyle(.segmented).controlSize(.small).labelsHidden()

            if points.contains(where: { $0.tokens != nil }) {
                MenuTokenTrend(points: points, cutoff: now)
                    .frame(height: 61)
                    .accessibilityLabel(l.text("Token trend over \(range.title(l))", "\(range.title(l)) Token 趋势"))
                if let first = points.first?.date, let last = points.last?.date {
                    HStack {
                        Text(axisLabel(first, range: range))
                        Spacer()
                        Text(axisLabel(last, range: range))
                    }
                    .font(.system(size: 9)).foregroundStyle(.secondary).accessibilityHidden(true)
                }
            } else {
                Text(l.text("No measured usage for this period", "此时间范围暂无已计量用量"))
                    .font(.caption2).foregroundStyle(.secondary).padding(.vertical, 8)
            }
        }
        .padding(8)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 7))
    }

    private func axisLabel(_ time: Date, range: MenuTokenTrendRange) -> String {
        let style: Date.FormatStyle = (range == .day || range == .last24h) ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day()
        return time.formatted(style.locale(l.locale))
    }

    private func modelRows(_ data: MenuTokenAnalytics) -> some View {
        let models = Array((data.models[settings.tokenTrendRange] ?? []).prefix(4))
        return section(l.text("Top models", "用量最多的模型")) {
            if models.isEmpty {
                Text(l.text("No measured model usage for this period", "此时间范围暂无已计量模型用量"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            ForEach(models) { model in
                let total = TokenCountDisplay.compact(model.tokens) + (model.partial ? "+" : "")
                HStack(spacing: 6) {
                    Text(model.name ?? l.text("Unknown model", "未知模型"))
                        .lineLimit(1).layoutPriority(1)
                    Spacer(minLength: 4)
                    Text(total).monospacedDigit()
                        .accessibilityLabel(model.tokens.formatted(.number.locale(l.locale)))
                    if let share = model.share {
                        Text(share.formatted(.percent.precision(.fractionLength(0...1)).locale(l.locale)))
                            .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: 39, alignment: .trailing)
                    }
                }
                .font(.caption)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.weight(.semibold)).accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 7))
    }

    private func tokenLabel(_ count: MeasuredCount, compact: Bool = true) -> String {
        guard count.knownEvents > 0, !count.overflowed else { return "—" }
        let total = compact ? TokenCountDisplay.compact(count.sum) : count.sum.formatted(.number.locale(l.locale))
        return total + (count.missingEvents > 0 ? "+" : "")
    }
}

extension MenuTokenTrendRange {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .day: l.text("Today", "今天")
        case .last24h: l.text("24h", "24 小时")
        case .week: l.text("Week", "周")
        case .month: l.text("Month", "月")
        case .total: l.text("Total", "全部")
        }
    }

    func cardTitle(_ l: AppLanguage) -> String {
        switch self {
        case .day: l.text("Today", "今天")
        case .last24h: l.text("24h", "24 小时")
        case .week: l.text("Last 7 days", "最近 7 天")
        case .month: l.text("Last 30 days", "最近 30 天")
        case .total: title(l)
        }
    }
}

private struct MenuTokenHeatmap: View {
    let days: [MenuTokenAnalytics.Point]
    let calendar: Calendar
    let language: AppLanguage
    @Binding var selectedDay: Date?

    @State private var hovered: Int?

    private var selectedIndex: Int? {
        guard let selectedDay, let first = days.first,
              let index = calendar.dateComponents([.day], from: first.date, to: selectedDay).day,
              days.indices.contains(index), days[index].date == selectedDay else { return nil }
        return index
    }

    var body: some View {
        let index = hovered ?? selectedIndex ?? max(0, days.count - 1)
        let day = days.indices.contains(index) ? days[index] : nil
        VStack(alignment: .leading, spacing: 3) {
            GeometryReader { proxy in
                let grid = DayGrid(size: proxy.size, days: days, calendar: calendar)
                Tiles(days: days, calendar: calendar, language: language, grid: grid)
                    .equatable()
                    .overlay {
                        if day != nil {
                            Path(roundedRect: grid.rect(for: index), cornerRadius: 1.7)
                                .stroke(Color.primary.opacity(0.55), lineWidth: 0.8)
                                .allowsHitTesting(false)
                        }
                    }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        let next = grid.index(at: location)
                        if hovered != next { hovered = next }
                    case .ended: hovered = nil
                    }
                }
                .onTapGesture(coordinateSpace: .local) { location in
                    select(grid.index(at: location).map { days[$0].date })
                }
            }
            .frame(height: 83)
            if let day {
                HStack {
                    Text(dateLabel(day.date))
                    Spacer()
                    Text(amountLabel(day)).monospacedDigit()
                }
                .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .onChange(of: days.first?.date) { hovered = nil }
        .onKeyPress(.leftArrow) { move(by: -1); return .handled }
        .onKeyPress(.rightArrow) { move(by: 1); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(language.text("Activity calendar", "活动日历")
                            + (day.map { ", " + dateLabel($0.date) + ", " + amountLabel($0) } ?? ""))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: move(by: 1)
            case .decrement: move(by: -1)
            @unknown default: break
            }
        }
    }

    private func dateLabel(_ date: Date) -> String {
        date.formatted(.dateTime.year().month(.abbreviated).day().weekday(.abbreviated).locale(language.locale))
    }

    private func amountLabel(_ day: MenuTokenAnalytics.Point) -> String {
        if let tokens = day.tokens {
            let count = tokens.formatted(.number.locale(language.locale)) + (day.partial ? "+" : "")
            return language.text("\(count) tokens", "\(count) Token")
        }
        return day.hasEvents ? language.text("No measured token count", "暂无已计量 Token")
            : language.text("0 tokens recorded", "记录到 0 Token")
    }

    private func move(by offset: Int) {
        guard !days.isEmpty else { return }
        hovered = nil
        let index = min(days.count - 1, max(0, (selectedIndex ?? days.count - 1) + offset))
        select(days[index].date)
    }

    private func select(_ date: Date?) {
        if selectedDay != date { selectedDay = date }
    }

    private struct Tiles: View, Equatable {
        let days: [MenuTokenAnalytics.Point]
        let calendar: Calendar
        let language: AppLanguage
        let grid: DayGrid

        @Environment(\.appPalette) private var palette

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.grid == rhs.grid && lhs.language == rhs.language && lhs.calendar == rhs.calendar && lhs.days == rhs.days
        }

        var body: some View {
            Canvas { context, size in
                let maximum = Double(max(1, days.lazy.compactMap(\.tokens).max() ?? 1))
                var paths = [Path](repeating: Path(), count: 10)
                var lastMonth: Int?
                var nextLabel = 0.0
                for (offset, point) in days.enumerated() {
                    let rect = grid.rect(for: offset)
                    let month = calendar.component(.month, from: point.date)
                    if lastMonth != month {
                        lastMonth = month
                        let name = point.date.formatted(.dateTime.month(.abbreviated).locale(language.locale))
                        let caption = context.resolve(Text(name).font(.system(size: 8)).foregroundStyle(.secondary))
                        let width = caption.measure(in: size).width
                        let x = min(rect.minX, max(0, size.width - width))
                        if x >= nextLabel {
                            context.draw(caption, at: CGPoint(x: x, y: 0), anchor: .topLeading)
                            nextLabel = x + width + 3
                        }
                    }
                    let fraction = Double(max(0, point.tokens ?? 0)) / maximum
                    let level = point.hasEvents ? 1 + Int((8 * pow(fraction, 0.46)).rounded()) : 0
                    paths[level].addRoundedRect(in: rect, cornerSize: CGSize(width: 1.7, height: 1.7))
                }
                for (level, path) in paths.enumerated() where !path.isEmpty {
                    let color = level == 0 ? palette.border.opacity(0.6) : palette.accent.opacity(0.23 + 0.77 * Double(level - 1) / 8)
                    context.fill(path, with: .color(color))
                }
            }
        }
    }

    private struct DayGrid: Equatable {
        let geometry: ActivityCalendarGeometry
        let weekdayOffset: Int
        let count: Int
        private let gap: CGFloat = 2
        private let top: CGFloat = 12

        init(size: CGSize, days: [MenuTokenAnalytics.Point], calendar: Calendar) {
            let weekday = days.first.map { calendar.component(.weekday, from: $0.date) } ?? calendar.firstWeekday
            weekdayOffset = (weekday - calendar.firstWeekday + 7) % 7
            count = days.count
            geometry = ActivityCalendarGeometry(width: size.width, weeks: (count + weekdayOffset + 6) / 7,
                                                headerHeight: top, rowHeight: max(1, (size.height - top - 6 * gap) / 7),
                                                rowGap: gap, maximumColumnGap: gap)
        }

        func rect(for index: Int) -> CGRect {
            geometry.frame(at: index + weekdayOffset)
        }

        func index(at point: CGPoint) -> Int? {
            guard let offset = geometry.index(at: point) else { return nil }
            let index = offset - weekdayOffset
            return (0..<count).contains(index) ? index : nil
        }
    }
}

private struct MenuTokenTrend: View {
    let points: [MenuTokenAnalytics.Point]
    let cutoff: Date

    @Environment(\.appPalette) private var palette

    var body: some View {
        Canvas { context, size in
            guard size.width > 8, size.height > 8,
                  let first = points.first, let last = points.last else { return }
            let horizontal = max(1, last.date.timeIntervalSince(first.date))
            let maximum = Double(max(1, points.compactMap(\.tokens).max() ?? 1))
            let bottom = size.height - 3
            let visible = points.compactMap { point -> CGPoint? in
                guard point.date <= cutoff, point.tokens != nil || !point.hasEvents else { return nil }
                let time = point.date.timeIntervalSince(first.date) / horizontal
                let height = Double(point.tokens ?? 0) / maximum
                return CGPoint(x: 3 + time * (size.width - 6), y: bottom - height * (bottom - 3))
            }
            guard let start = visible.first, let end = visible.last else { return }
            var curve = Path()
            curve.move(to: start)
            for (from, to) in zip(visible, visible.dropFirst()) {
                let middle = (from.x + to.x) / 2
                curve.addCurve(to: to, control1: CGPoint(x: middle, y: from.y),
                               control2: CGPoint(x: middle, y: to.y))
            }
            if visible.count > 1 {
                var area = curve
                area.addLine(to: CGPoint(x: end.x, y: bottom))
                area.addLine(to: CGPoint(x: start.x, y: bottom))
                area.closeSubpath()
                context.fill(area, with: .linearGradient(
                    Gradient(colors: [palette.accent.opacity(0.30), palette.accent.opacity(0.02)]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: bottom)
                ))
                context.stroke(curve, with: .color(palette.accent), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            }
            context.fill(Path(ellipseIn: CGRect(x: end.x - 2, y: end.y - 2, width: 4, height: 4)),
                         with: .color(palette.accent))
        }
    }
}
