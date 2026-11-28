import Foundation
import Testing
@testable import UsageCore

@Test func menuTokenTotalsUseLocalCalendarDaysAndPreserveIncompleteCounts() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
    let formatter = ISO8601DateFormatter()
    let now = try #require(formatter.date(from: "2026-11-29T01:00:00Z"))
    let todayUsage = try #require(formatter.date(from: "2026-11-28T16:03:00Z"))
    let yesterdayUsage = try #require(formatter.date(from: "2026-11-28T15:03:00Z"))
    var snapshot = UsageSnapshot()
    snapshot.records = [
        UsageRecord(provider: .codex, conversationID: "first", eventID: "one", model: "test-a", timestamp: todayUsage,
                    tokens: TokenCounts(input: 100, output: 10), reportedCostUSD: 0),
        UsageRecord(provider: .codex, conversationID: "first", eventID: "two", model: "test-a", timestamp: todayUsage,
                    tokens: TokenCounts(input: 10)),
        UsageRecord(provider: .claude, conversationID: "second", eventID: "three", model: "test-b", timestamp: yesterdayUsage,
                    tokens: TokenCounts(input: 40, output: 50), reportedCostUSD: 1),
        UsageRecord(provider: .grok, conversationID: "removed", eventID: "four", model: "test-c", timestamp: todayUsage,
                    tokens: TokenCounts(total: 1_000)),
    ]
    try snapshot.settings.setSource(.grok, mode: .removed)

    let details = MenuTokenAnalytics(snapshot: snapshot, now: now, calendar: calendar)
    let today = try #require(details.cards[.day])
    let week = try #require(details.cards[.week])
    #expect(today.total.sum == 110)
    #expect(today.total.missingEvents == 1)
    #expect(today.cost.pricedEvents == 1)
    #expect(today.cost.estimatedUSD == 0)
    #expect(week.total.sum == 200)
    #expect(week.cost.estimatedUSD == 1)
    #expect(details.activity.count == 182)
    #expect(details.activity.last?.tokens == 110)
    #expect(details.activity.dropLast().last?.tokens == 90)
    #expect(details.trends[.day]?.count == 24)
    #expect(details.trends[.day]?.first?.tokens == 110)
    #expect(details.models[.week]?.map(\.name) == ["test-a", "test-b"])
    #expect(details.models[.week]?.first?.share == 0.55)
}

@Test func menuTokenTotalTrendBoundsBucketCountWithoutLosingUsage() throws {
    let calendar = Calendar(identifier: .gregorian)
    let today = calendar.startOfDay(for: Date())
    let first = try #require(calendar.date(byAdding: .day, value: -399, to: today))
    var snapshot = UsageSnapshot()
    snapshot.records = [
        UsageRecord(provider: .codex, conversationID: "c", eventID: "old", model: "test", timestamp: first,
                    tokens: TokenCounts(total: 630)),
        UsageRecord(provider: .codex, conversationID: "c", eventID: "new", model: "test", timestamp: today,
                    tokens: TokenCounts(total: 124)),
    ]
    let analytics = MenuTokenAnalytics(snapshot: snapshot, now: today, calendar: calendar)
    let trend = try #require(analytics.trends[.total])
    #expect(trend.count <= 60)
    #expect(trend.compactMap(\.tokens).reduce(0, +) == 754)
}

@Test func menuOrderAndTokenSectionsStayIndependentOfDashboardPreferences() throws {
    var settings = AppSettings()
    settings.providerOrder = [.codex, .cursor, .claude]
    #expect(settings.orderedMenuBarProviders == Provider.allCases)
    #expect(!settings.menuBar.showsMultipleAccountLabels)
    settings.menuBar.customOrder = [.gemini, .codex, .cursor]
    settings.moveMenuBarProvider(.claude, toward: .codex)
    settings.menuBar.preferredTab = .tokens
    settings.menuBar.tokenSections.models = false
    settings.menuBar.tokenTrendRange = .total
    settings.menuBar.showsMultipleAccountLabels = true

    let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    #expect(decoded.orderedProviders.prefix(3) == [.codex, .cursor, .claude])
    #expect(decoded.orderedMenuBarProviders.prefix(4) == [.gemini, .claude, .codex, .cursor])
    #expect(decoded.menuBar.preferredTab == .tokens)
    #expect(!decoded.menuBar.tokenSections.models)
    #expect(decoded.menuBar.tokenTrendRange == .total)
    #expect(decoded.menuBar.showsMultipleAccountLabels)
}
