import SwiftUI

struct WidgetPeriodSummary {
    let total: Int64?
    let totalIsPartial: Bool
    let cost: Double?
    let costIsPartial: Bool

    init(_ values: [UsageWidgetDay]) {
        self.init(values, total: \.total, cost: \.cost, events: \.events, measured: \.totalEvents, priced: \.pricedEvents)
    }

    init(_ values: [UsageWidgetModelDay]) {
        self.init(values, total: \.total, cost: \.cost, events: \.events, measured: \.totalEvents, priced: \.pricedEvents)
    }

    private init<Row>(_ rows: [Row], total: KeyPath<Row, Int64?>, cost: KeyPath<Row, Double?>,
                      events: KeyPath<Row, Int>, measured: KeyPath<Row, Int>, priced: KeyPath<Row, Int>) {
        self.total = widgetTokenSum(rows.compactMap { $0[keyPath: total] })
        totalIsPartial = rows.contains { $0[keyPath: measured] < $0[keyPath: events] }
        let amounts = rows.compactMap { $0[keyPath: cost] }
        self.cost = amounts.isEmpty ? nil : amounts.reduce(0, +)
        costIsPartial = rows.contains { $0[keyPath: priced] < $0[keyPath: events] }
    }
}

struct WidgetDayPoint {
    let date: Date
    let total: Int64?
    let events: Int
}

struct WidgetRankedModel: Identifiable {
    let name: String
    let total: Int64
    let isPartial: Bool
    var id: String { name }
}

struct WidgetDataView {
    let entry: UsageWidgetEntry
    let calendar = Calendar.current
    let data: UsageWidgetSnapshot?
    let hourly: [UsageWidgetModelDay]

    init(entry: UsageWidgetEntry) {
        self.entry = entry
        let snapshot = entry.isPlaceholder ? WidgetFixture.sample(ending: entry.date) : entry.data
        data = snapshot
        if let interval = entry.period.hourlyInterval(ending: entry.date) {
            hourly = snapshot?.hourlyModels(in: interval,
                                            host: entry.host.id, provider: entry.provider) ?? []
        } else {
            hourly = []
        }
    }

    var accounts: [UsageWidgetAccount] {
        data?.quotaAccounts(for: entry.host.id).filter { entry.provider == nil || $0.provider == entry.provider } ?? []
    }

    func summary(for period: WidgetPeriod) -> WidgetPeriodSummary {
        if period == .last24h { return WidgetPeriodSummary(hourly) }
        return WidgetPeriodSummary(days(in: period.range(ending: entry.date, calendar: calendar)))
    }

    func points(for period: WidgetPeriod) -> [WidgetDayPoint] {
        let range = period.range(ending: entry.date, calendar: calendar)
        if let interval = period.hourlyInterval(ending: entry.date, calendar: calendar) {
            let buckets = Dictionary(grouping: hourly, by: \.day)
            return (0..<Int(ceil(interval.duration / 3600))).map { hour in
                let date = interval.start.addingTimeInterval(Double(hour) * 3600)
                let values = buckets[date] ?? []
                return WidgetDayPoint(date: date, total: widgetTokenSum(values.compactMap(\.total)),
                                      events: values.reduce(0) { $0 + $1.events })
            }
        }
        let grouped = Dictionary(grouping: days(in: range)) { calendar.startOfDay(for: $0.day) }
        var date = range.lowerBound
        var result: [WidgetDayPoint] = []
        while date <= range.upperBound {
            let values = grouped[date] ?? []
            result.append(WidgetDayPoint(date: date, total: widgetTokenSum(values.compactMap(\.total)),
                                         events: values.reduce(0) { $0 + $1.events }))
            guard let next = calendar.date(byAdding: .day, value: 1, to: date), next > date else { break }
            date = next
        }
        return result
    }

    func ranks(for period: WidgetPeriod, language: WidgetLanguage) -> [WidgetRankedModel] {
        let range = period.range(ending: entry.date, calendar: calendar)
        let values = period == .last24h ? hourly : data?.models.filter {
            range.contains(calendar.startOfDay(for: $0.day)) && (entry.provider == nil || $0.provider == entry.provider)
                && UsageWidgetSnapshot.includes($0.origin, in: entry.host.id)
        } ?? []
        let unknown = language.text("Unknown model", "未知模型")
        return Dictionary(grouping: values) { $0.model ?? unknown }.compactMap { name, rows in
            guard let total = widgetTokenSum(rows.compactMap(\.total)) else { return nil }
            return WidgetRankedModel(name: name, total: total, isPartial: rows.contains { $0.totalEvents < $0.events })
        }.sorted {
            if $0.total == $1.total { return $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return $0.total > $1.total
        }
    }

    private func days(in range: ClosedRange<Date>) -> [UsageWidgetDay] {
        data?.days.filter {
            range.contains(calendar.startOfDay(for: $0.day)) && (entry.provider == nil || $0.provider == entry.provider)
                && UsageWidgetSnapshot.includes($0.origin, in: entry.host.id)
        } ?? []
    }
}

private func widgetTokenSum(_ values: [Int64]) -> Int64? {
    guard !values.isEmpty else { return nil }
    var total: Int64 = 0
    for value in values {
        let result = total.addingReportingOverflow(value)
        guard !result.overflow else { return nil }
        total = result.partialValue
    }
    return total
}

enum WidgetFixture {
    static func sample(ending date: Date) -> UsageWidgetSnapshot {
        let calendar = Calendar.current
        let groups = (0..<183).compactMap { offset -> (UsageWidgetDay, UsageWidgetModelDay)? in
            guard offset % 8 != 5, let day = calendar.date(byAdding: .day, value: -offset, to: date) else { return nil }
            let provider = offset % 3 == 0 ? "claude" : "codex"
            let model = ["GPT-5.5", "GPT-5.4", "Claude Sonnet 4.6"][offset % 3]
            let total = Int64(180_000 + (offset * 147_287) % 920_000)
            let cost = Double(total) / 450_000
            let row = UsageWidgetDay(day: calendar.startOfDay(for: day), provider: provider, total: total,
                                     input: nil, output: nil, events: 3, conversationCount: 2, totalEvents: 3,
                                     cost: cost, pricedEvents: 3)
            let detail = UsageWidgetModelDay(day: row.day, provider: provider, model: model, total: total,
                                             events: 3, totalEvents: 3, cost: cost, pricedEvents: 3)
            return (row, detail)
        }
        let quotas = [("codex", "Five-hour limit", 26.0, 10_800.0), ("claude", "Weekly limit", 31.0, 259_200.0),
                      ("cursor", "Plan", 67.0, 86_400.0)].map { provider, window, used, interval in
            let quota = UsageWidgetWindow(name: window, usedPercent: used, resetsAt: date.addingTimeInterval(interval),
                                          remainingAmount: nil, limitAmount: nil, unit: nil)
            return UsageWidgetAccount(provider: provider, planName: nil, windows: [quota], checkedAt: date)
        }
        let recent = groups.prefix(3).enumerated().map { index, pair in
            WidgetSampleSeries(provider: pair.1.provider, origin: nil, model: pair.1.model, samples: (0..<3).map { offset in
                WidgetUsageSample(date: date.addingTimeInterval(-Double(1 + index * 7 + offset) * 3600),
                                  tokens: pair.1.total.map { $0 / 3 }, cost: pair.1.cost.map { $0 / 3 })
            })
        }
        return UsageWidgetSnapshot(generatedAt: date, days: groups.map(\.0), models: groups.map(\.1), accounts: quotas,
                                   recentUsage: recent)
    }
}

struct WidgetPalette {
    let dark: Bool
    let accent: Color

    init(accent: WidgetAccent, scheme: ColorScheme) {
        dark = scheme == .dark
        self.accent = switch accent {
        case .blue: dark ? Color(red: 77 / 255, green: 170 / 255, blue: 252 / 255) : Color(red: 0.15, green: 0.39, blue: 0.82)
        case .mint: dark ? Color(red: 0.31, green: 0.86, blue: 0.73) : Color(red: 0.05, green: 0.53, blue: 0.44)
        case .orange: dark ? Color(red: 1, green: 0.64, blue: 0.34) : Color(red: 0.74, green: 0.32, blue: 0.09)
        case .purple: dark ? Color(red: 0.77, green: 0.63, blue: 1) : Color(red: 0.45, green: 0.27, blue: 0.75)
        case .pink: dark ? Color(red: 1, green: 0.56, blue: 0.75) : Color(red: 0.72, green: 0.25, blue: 0.49)
        }
    }

    var foreground: Color { dark ? Color(white: 204 / 255) : Color(red: 0.13, green: 0.16, blue: 0.23) }
    var secondary: Color { dark ? Color(white: 157 / 255) : Color(red: 0.32, green: 0.37, blue: 0.46) }
    var track: Color { dark ? .white.opacity(0.10) : .black.opacity(0.08) }
    var background: LinearGradient {
        let start = dark ? Color(white: 31 / 255) : Color(red: 0.96, green: 0.98, blue: 1)
        let end = dark ? Color(white: 24 / 255) : .white
        return LinearGradient(colors: [start, end], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    func rankColor(_ index: Int) -> Color {
        let others: [Color] = dark ? [.cyan, .purple, .orange, .mint, .pink] : [.teal, .purple, .orange, .green, .pink]
        return index == 0 ? accent : others[(index - 1) % others.count]
    }
}
