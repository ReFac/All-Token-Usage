import Foundation

public struct UsageTimeGrouping: Sendable {
    public enum Granularity: Sendable { case hour, day }

    public let domain: DateInterval
    private let calendar: Calendar

    public static func activityCalendarStart(months: Int, through end: Date, calendar: Calendar = .current) -> Date {
        let lastDay = calendar.startOfDay(for: end)
        guard let earlier = calendar.date(byAdding: .month, value: -months, to: lastDay) else { return lastDay }
        return calendar.date(byAdding: .day, value: 1, to: earlier) ?? earlier
    }

    public static func recentDayStart(dayCount: Int, through end: Date, calendar: Calendar = .current) -> Date {
        let lastDay = calendar.startOfDay(for: end)
        return calendar.date(byAdding: .day, value: 1 - dayCount, to: lastDay) ?? lastDay
    }

    public init(timestamps: [Date], start: Date? = nil, end: Date, calendar: Calendar = .current) {
        self.calendar = calendar
        let finalDay = calendar.dateInterval(of: .day, for: end)
        let upperBound = finalDay?.end ?? end.addingTimeInterval(24 * 3600)
        let earliest = start ?? timestamps.lazy.filter { $0 < upperBound }.min() ?? end
        domain = DateInterval(start: calendar.startOfDay(for: min(earliest, end)), end: upperBound)
    }

    public func interval(containing date: Date, granularity: Granularity) -> DateInterval? {
        guard date >= domain.start, date < domain.end else { return nil }
        guard let result = calendar.dateInterval(of: granularity == .hour ? .hour : .day, for: date) else { return nil }
        guard granularity == .hour else { return result }
        let zone = calendar.timeZone
        // A transition within a clock hour, such as Lord Howe's 30-minute shift,
        // can make Foundation return an hour that overlaps its predecessor.
        guard zone.secondsFromGMT(for: result.start) != zone.secondsFromGMT(for: result.end.addingTimeInterval(-1)),
              let change = zone.nextDaylightSavingTimeTransition(after: result.start),
              result.start < change, change < result.end else { return result }
        return date < change ? DateInterval(start: result.start, end: change) : DateInterval(start: change, end: result.end)
    }

    public func activity(in records: [UsageRecord], granularity: Granularity) -> [Date: MeasuredCount] {
        records.reduce(into: [:]) { totals, record in
            guard let timestamp = record.timestamp,
                  let bucket = interval(containing: timestamp, granularity: granularity) else { return }
            totals[bucket.start, default: MeasuredCount()].append(record.tokens.resolvedTotal)
        }
    }

    public var hoursOfSingleDay: [DateInterval] {
        guard domain.end == calendar.dateInterval(of: .day, for: domain.start)?.end else { return [] }
        var cursor = domain.start
        var hours: [DateInterval] = []
        while let hour = interval(containing: cursor, granularity: .hour), hour.end > cursor {
            hours.append(hour)
            cursor = hour.end
        }
        return hours
    }
}
