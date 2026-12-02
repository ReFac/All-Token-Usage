import Foundation
import Testing
import UsageCore
@testable import UsageApp

@MainActor
@Test func dashboardStartsWithSavedLanguageAndWorkspaces() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let paths = AppPaths(home: directory, dataDirectory: directory)
    _ = try AppSettingsStore(paths: paths).update { $0.language = .simplifiedChinese }
    var filters = DashboardFilters()
    filters.window = .week
    filters.origin = .remote("server")
    let project = HistoryProjectKey(path: "/work/app", origin: "server")
    let workspace = DashboardWorkspace(name: "Development", filters: filters, provider: .codex, project: project)
    var desktop = DesktopSelection()
    desktop.page = .outputSpeed
    desktop.workspaces = [workspace]
    desktop.activeWorkspaceID = workspace.id
    desktop.workspaceProject = project
    try desktop.save(at: paths)

    let model = UsageAppModel(paths: paths)
    #expect(model.language == .simplifiedChinese)
    #expect(model.page == .outputSpeed)
    #expect(model.interface.workspaces == [workspace])
    #expect(model.interface.activeWorkspaceID == workspace.id)
    #expect(model.interface.workspaceProject == project)
}

@Test func overviewAndHistoryUseTheSameHostAndConversationFamily() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let day = Date(timeIntervalSince1970: 1_795_910_400)
    var data = UsageSnapshot()
    data.records = [
        UsageRecord(provider: .codex, conversationID: "child", eventID: "1", model: "first", timestamp: day,
                    tokens: TokenCounts(input: 90, output: 10, cachedInput: 45, cacheWrite: 5, reasoning: 2),
                    origin: "server", parentConversationID: "parent", reportedCostUSD: 1),
        UsageRecord(provider: .codex, conversationID: "parent", eventID: "2", model: "second", timestamp: day.addingTimeInterval(20),
                    tokens: TokenCounts(input: 10, output: 4), project: "folder", origin: "server"),
        UsageRecord(provider: .codex, conversationID: "local", eventID: "3", model: "first", timestamp: day,
                    tokens: TokenCounts(total: 200)),
        UsageRecord(provider: .codex, conversationID: "empty", eventID: "4", model: nil, timestamp: day,
                    tokens: TokenCounts(total: 0), origin: "server"),
    ]
    data.conversationInventory = [
        ConversationInventoryEntry(provider: .codex, conversationID: "parent", title: "Family", project: "folder",
                                   timestamp: day, source: "cli", origin: "server"),
    ]
    let scope = DashboardScope(provider: nil, origin: .remote("server"), window: .all, from: nil, until: nil,
                               day: calendar.startOfDay(for: day), calendar: calendar,
                               excluded: UsageSourceExclusions(snapshot: data, settings: data.settings))
    let overview = try DashboardOverviewReport(scope: .init(selection: scope, sections: [
        .usageSummary, .activitySummary, .dailyUsage, .recentConversations, .providers, .byProject, .modelCosts, .tokenDistribution,
    ], months: 5, language: .english), snapshot: data)
    let history = HistoryReport(scope: scope, snapshot: data)
    var selectedWorkspace = scope
    selectedWorkspace.project = HistoryProjectKey(path: "folder", origin: "server")
    #expect(Set(selectedWorkspace.records(in: data).map(\.conversationID)) == ["parent", "child"])
    #expect(overview.summary.total.sum == 114)
    #expect(overview.summary.cost.estimatedUSD == 1)
    #expect(overview.eventCount == 3)
    #expect(overview.conversationCount == 1)
    #expect(overview.providers[.codex]?.summary.total.sum == 114)
    #expect(overview.activityRecords.isEmpty)
    #expect(overview.recent.first?.title == "Family")
    #expect(overview.recent.first?.modelNames == ["first", "second"])
    #expect(overview.recent.first?.usage.total.sum == 114)
    #expect(overview.distribution == [.input: 50, .output: 12, .reasoning: 2, .cache: 50])
    let item = try #require(history.projects.first?.conversations.first)
    #expect(item.id == overview.recent.first?.id)
    #expect(history.models[item.id] == ["first", "second"])
    let detail = UsageDetailReport(item.records, pricing: data.pricing, withMembers: true)
    #expect(detail.models.count == 2)
    #expect(detail.members.values.map(\.summary.total.sum).sorted() == [14, 100])
}

@Test func chartBucketsPreserveRepeatedHoursAndHalfOpenDayBoundaries() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let formatter = ISO8601DateFormatter()
    let first = try #require(formatter.date(from: "2026-11-01T08:00:00Z"))
    let second = first.addingTimeInterval(3600)
    let nextDay = try #require(formatter.date(from: "2026-11-02T08:00:00Z"))
    let rows = [second, first, nextDay, second.addingTimeInterval(10)].enumerated().map { index, stamp in
        UsageRecord(provider: .codex, conversationID: "session", eventID: String(index), model: nil, timestamp: stamp,
                    tokens: TokenCounts(input: 5, output: 4, cachedInput: 2, reasoning: 1))
    }
    let buckets = try UsageChartBuckets(records: rows, start: first, end: second, calendar: calendar)
    #expect(buckets.hourly.map(\.interval.start) == [first, second])
    #expect(buckets.hourly.map { $0.amounts[.input] } == [3, 6])
    #expect(buckets.daily.count == 1)
    #expect(buckets.daily.first?.amounts == [.input: 9, .output: 9, .cache: 6, .reasoning: 3])
}

@MainActor
@Test func cliWriteInterruptsDashboardSleep() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let hooks = directory.appending(path: "HookNotifications")
    try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
    let wakeups = UsagePollWakeups(at: directory)
    defer { wakeups.stop() }
    for stamp in [directory.appending(path: "settings.json"), hooks.appending(path: "codex.stamp")] {
        let clock = ContinuousClock()
        let start = clock.now
        let write = Task.detached {
            try await Task.sleep(for: .milliseconds(100))
            try Data("{}".utf8).write(to: stamp, options: .atomic)
        }
        await wakeups.wait(until: Date().addingTimeInterval(5))
        try await write.value
        #expect(start.duration(to: clock.now) < .seconds(4))
    }
}
