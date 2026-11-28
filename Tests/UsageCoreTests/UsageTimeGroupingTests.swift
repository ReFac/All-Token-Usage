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
