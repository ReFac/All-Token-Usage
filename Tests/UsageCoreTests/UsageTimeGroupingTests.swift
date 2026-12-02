import Foundation
import Testing
@testable import UsageCore

@Test func aSingleMeasuredHourUsesOneOfTwentyFourCalendarBuckets() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let observed = try #require(ISO8601DateFormatter().date(from: "2026-11-28T18:42:00Z"))
    let grouping = UsageTimeGrouping(timestamps: [observed], end: observed, calendar: calendar)
    let hour = try #require(grouping.interval(containing: observed, granularity: .hour))
    #expect(grouping.hoursOfSingleDay.count == 24)
    #expect(grouping.hoursOfSingleDay[18] == hour)
    #expect(hour.duration == 3600)
    #expect(hour.duration / grouping.domain.duration == 1.0 / 24)
    #expect(grouping.interval(containing: grouping.domain.end, granularity: .hour) == nil)
    #expect(grouping.interval(containing: observed, granularity: .day) == grouping.domain)
}

@Test func calendarBucketsHandleBothDaylightSavingTransitions() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let formatter = ISO8601DateFormatter()
    let springDay = try #require(formatter.date(from: "2026-03-08T19:00:00Z"))
    let fallDay = try #require(formatter.date(from: "2026-11-01T19:00:00Z"))
    let spring = UsageTimeGrouping(timestamps: [], end: springDay, calendar: calendar)
    let fall = UsageTimeGrouping(timestamps: [], end: fallDay, calendar: calendar)
    #expect(spring.hoursOfSingleDay.count == 23)
    #expect(fall.hoursOfSingleDay.count == 25)
    #expect(!spring.hoursOfSingleDay.contains { calendar.component(.hour, from: $0.start) == 2 })
    let repeated = fall.hoursOfSingleDay.filter { calendar.component(.hour, from: $0.start) == 1 }
    #expect(repeated.count == 2)
    #expect(repeated.first?.end == repeated.last?.start)
    #expect(repeated.first?.start != repeated.last?.start)
}

@Test func fixedChartDateRangeStaysTheSameWhenTokenSeriesAreHidden() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let formatter = ISO8601DateFormatter()
    let start = try #require(formatter.date(from: "2026-11-22T12:05:00Z"))
    let end = try #require(formatter.date(from: "2026-11-28T18:42:00Z"))
    let unfiltered = UsageTimeGrouping(timestamps: [start, end], start: start, end: end, calendar: calendar)
    let hidden = UsageTimeGrouping(timestamps: [], start: start, end: end, calendar: calendar)
    #expect(unfiltered.domain == hidden.domain)
    #expect(unfiltered.hoursOfSingleDay.isEmpty)
}

@Test func recentThirtyDayChartExcludesEarlierRecordsAcrossDaylightSavingChange() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let formatter = ISO8601DateFormatter()
    let now = try #require(formatter.date(from: "2026-11-29T18:00:00Z"))
    let expectedStart = try #require(formatter.date(from: "2026-10-31T07:00:00Z"))
    let start = UsageTimeGrouping.recentDayStart(dayCount: 30, through: now, calendar: calendar)
    let grouping = UsageTimeGrouping(timestamps: [], start: start, end: now, calendar: calendar)
    #expect(start == expectedStart)
    #expect(calendar.dateComponents([.day], from: grouping.domain.start, to: grouping.domain.end).day == 30)
    #expect(grouping.interval(containing: start.addingTimeInterval(-1), granularity: .day) == nil)
    #expect(grouping.interval(containing: start, granularity: .day)?.start == start)
    #expect(grouping.interval(containing: now, granularity: .day)?.end == grouping.domain.end)
}

@Test func halfHourDaylightSavingTransitionsDoNotOverlapBuckets() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "Australia/Lord_Howe"))
    let formatter = ISO8601DateFormatter()
    for day in ["2026-04-05T01:00:00Z", "2026-10-04T01:00:00Z"] {
        let date = try #require(formatter.date(from: day))
        let grouping = UsageTimeGrouping(timestamps: [], end: date, calendar: calendar)
        let hours = grouping.hoursOfSingleDay
        #expect(hours.contains { $0.duration == 1800 })
        #expect(hours.reduce(0) { $0 + $1.duration } == grouping.domain.duration)
        #expect(zip(hours, hours.dropFirst()).allSatisfy { $0.end == $1.start })
    }
}

@Test func activityCellsUseExactLocalHourAndDayTotals() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: 8 * 3600))
    let clock = ISO8601DateFormatter()
    let day = try #require(clock.date(from: "2026-11-29T00:00:00+08:00"))
    let start = day.addingTimeInterval(-60)
    let rows = [
        UsageRecord(provider: .codex, conversationID: "local", eventID: "outside", model: nil, timestamp: start,
                    tokens: TokenCounts(total: 300)),
        UsageRecord(provider: .codex, conversationID: "local", eventID: "midnight", model: nil, timestamp: day,
                    tokens: TokenCounts(total: 50)),
        UsageRecord(provider: .cursor, conversationID: "local", eventID: "partial", model: nil,
                    timestamp: day.addingTimeInterval(59), tokens: TokenCounts(input: 11)),
        UsageRecord(provider: .codex, conversationID: "local", eventID: "next-hour", model: nil,
                    timestamp: day.addingTimeInterval(3600), tokens: TokenCounts(total: 72)),
    ]
    let grouping = UsageTimeGrouping(timestamps: [], start: day, end: day, calendar: calendar)
    let hours = grouping.activity(in: rows, granularity: .hour)
    let days = grouping.activity(in: rows, granularity: .day)
    #expect(hours.count == 2)
    #expect(hours[grouping.hoursOfSingleDay[0].start]?.sum == 50)
    #expect(hours[grouping.hoursOfSingleDay[0].start]?.missingEvents == 1)
    #expect(hours[grouping.hoursOfSingleDay[1].start]?.sum == 72)
    #expect(hours[grouping.hoursOfSingleDay[2].start] == nil)
    #expect(days.count == 1)
    #expect(days[day]?.sum == 122)
}

@Test func last24HoursUsesElapsedTimeAcrossMidnightAndClockChanges() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let formatter = ISO8601DateFormatter()
    for stamp in ["2026-03-08T19:32:14Z", "2026-11-01T19:32:14Z"] {
        let end = try #require(formatter.date(from: stamp))
        let rolling = UsageTimeGrouping(rollingDayEnding: end, calendar: calendar)
        let first = end.addingTimeInterval(-86400)
        #expect(rolling.hoursOfSingleDay.count == 24 && rolling.domain.start == first)
        #expect(rolling.hoursOfSingleDay.allSatisfy { $0.duration == 3600 })
        #expect(rolling.interval(containing: first.addingTimeInterval(-0.001), granularity: .hour) == nil)
        #expect(rolling.interval(containing: first, granularity: .hour)?.start == first)
        #expect(rolling.interval(containing: end, granularity: .hour) == nil)
        #expect(rolling.interval(containing: end.addingTimeInterval(-0.001), granularity: .hour)?.end == end)
    }
}
