import Foundation

public struct MenuTokenAnalytics: Sendable {
    public enum SummaryRange: String, CaseIterable, Identifiable, Sendable {
        case day, last24h, week, month
        public var id: String { rawValue }
    }

    public struct Point: Identifiable, Equatable, Sendable {
        public let date: Date
        public let tokens: Int64?
        public let partial: Bool
        public let hasEvents: Bool

        public var id: Date { date }
    }

    public struct Model: Identifiable, Sendable {
        public let name: String?
        public let tokens: Int64
        public let partial: Bool
        public let share: Double?
        public var id: String { name ?? "" }
    }

    public let today: Date
    public let calendar: Calendar
    public let cards: [SummaryRange: UsageSummary]
    public let activity: [Point]
    public let trends: [MenuTokenTrendRange: [Point]]
    public let models: [MenuTokenTrendRange: [Model]]

    public init(snapshot: UsageSnapshot, now: Date, calendar: Calendar = .current, origin: UsageOrigin = .all) {
        self.calendar = calendar
        let day = calendar.startOfDay(for: now)
        today = day
        let week = UsageTimeGrouping.recentDayStart(dayCount: 7, through: day, calendar: calendar)
        let month = UsageTimeGrouping.recentDayStart(dayCount: 30, through: day, calendar: calendar)
        let calendarStart = UsageTimeGrouping.activityCalendarStart(
            months: snapshot.settings.menuActivityCalendarMonths, through: day, calendar: calendar
        )
        let nextDay = calendar.date(byAdding: .day, value: 1, to: day) ?? now
        let rolling = UsageTimeGrouping(rollingDayEnding: now, calendar: calendar)
        var rollingHours: [Date: MeasuredCount] = [:]
        var rollingRecords: [UsageRecord] = []
        var daily: [Date: MeasuredCount] = [:]
        var byRange: [MenuTokenTrendRange: [String?: MeasuredCount]] = [:]
        var dailyRecords: [UsageRecord] = []
        var weeklyRecords: [UsageRecord] = []
        var monthlyRecords: [UsageRecord] = []

        let exclusions = UsageSourceExclusions(snapshot: snapshot, settings: snapshot.settings)
        for row in snapshot.records where origin.includes(row) && exclusions.includes(row) {
            guard let time = row.timestamp, time <= now else { continue }
            let tokens = row.tokens.resolvedTotal
            let localDay = calendar.startOfDay(for: time)
            daily[localDay, default: MeasuredCount()].append(tokens)
            if let hour = rolling.interval(containing: time, granularity: .hour) {
                rollingHours[hour.start, default: MeasuredCount()].append(tokens)
                rollingRecords.append(row)
                byRange[.last24h, default: [:]][row.model, default: MeasuredCount()].append(tokens)
            }
            if time >= month {
                monthlyRecords.append(row)
                byRange[.month, default: [:]][row.model, default: MeasuredCount()].append(tokens)
            }
            if time >= week {
                weeklyRecords.append(row)
                byRange[.week, default: [:]][row.model, default: MeasuredCount()].append(tokens)
            }
            if time >= day { dailyRecords.append(row) }
        }

        cards = [
            .last24h: UsageSummary(rollingRecords, pricing: snapshot.pricing),
            .day: UsageSummary(dailyRecords, pricing: snapshot.pricing),
            .week: UsageSummary(weeklyRecords, pricing: snapshot.pricing),
            .month: UsageSummary(monthlyRecords, pricing: snapshot.pricing),
        ]
        models = byRange.mapValues(Self.rank)
        activity = Self.days(from: calendarStart, until: nextDay, calendar: calendar, counts: daily)
        trends = [
            .last24h: rolling.hoursOfSingleDay.map { Self.point($0.start, count: rollingHours[$0.start]) },
            .week: Self.days(from: week, until: nextDay, calendar: calendar, counts: daily),
            .month: Self.days(from: month, until: nextDay, calendar: calendar, counts: daily),
        ]
    }

    private static func amount(_ count: MeasuredCount) -> Int64? {
        count.knownEvents > 0 && !count.overflowed ? count.sum : nil
    }

    private static func rank(_ counters: [String?: MeasuredCount]) -> [Model] {
        var total: Int64? = 0
        for count in counters.values where count.knownEvents > 0 {
            total = adding(total, amount(count))
        }
        return counters.compactMap { model, count -> Model? in
            guard let tokens = amount(count), tokens > 0 else { return nil }
            return Model(name: model, tokens: tokens, partial: count.missingEvents > 0,
                         share: total.flatMap { $0 > 0 ? Double(tokens) / Double($0) : nil })
        }.sorted {
            if $0.tokens == $1.tokens { return ($0.name ?? "").localizedStandardCompare($1.name ?? "") == .orderedAscending }
            return $0.tokens > $1.tokens
        }
    }

    private static func days(
        from start: Date, until end: Date, calendar: Calendar, counts: [Date: MeasuredCount]
    ) -> [Point] {
        var result: [Point] = []
        var date = start
        while date < end {
            result.append(point(date, count: counts[date]))
            guard let next = calendar.date(byAdding: .day, value: 1, to: date), next > date else { break }
            date = next
        }
        return result
    }

    private static func point(_ date: Date, count: MeasuredCount?) -> Point {
        Point(date: date, tokens: count.flatMap(amount), partial: (count?.missingEvents ?? 0) > 0,
              hasEvents: count != nil)
    }
}
