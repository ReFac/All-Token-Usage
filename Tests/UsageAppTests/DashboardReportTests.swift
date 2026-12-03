import Foundation
import Testing
import UsageCore
@testable import UsageApp

@Test func overviewCardsUseAvailableWidthAndRestoreTheirSavedSpans() {
    let layout = DashboardSectionLayout(columns: .automatic, spacing: 16)
    let spans: [DashboardSectionSpan] = [.full, .half, .automaticHalf, .half, .full, .automaticHalf, .full, .half]
    let heights: [CGFloat] = [100, 160, 60, 50, 40, 50, 60, 70]
    let wide = layout.frames(at: 900, spans: spans) { index, _ in heights[index] }
    #expect(wide.map(\.width) == [900, 442, 442, 442, 900, 900, 900, 442])
    #expect(wide[1].minY == wide[2].minY)
    #expect(wide[3].minX == wide[2].minX)
    #expect(wide[3].minY == wide[2].maxY + 16)
    #expect(wide[4].minY == wide[1].maxY + 16)
    for columns in [DashboardLayoutColumns.automatic, .double, .single] {
        let narrow = DashboardSectionLayout(columns: columns, spacing: 16).frames(at: 650, spans: spans) { index, _ in heights[index] }
        #expect(narrow.allSatisfy { $0.width == 650 && $0.minX == 0 })
        #expect(zip(narrow, narrow.dropFirst()).allSatisfy { pair in pair.0.maxY + 16 == pair.1.minY })
    }
    #expect(layout.frames(at: 900, spans: spans) { index, _ in heights[index] } == wide)
}

@Test func overviewPaginationClampsToTenItemsAndKeepsUnknownAmountsLast() {
    let first = DashboardPagination(count: 27, selected: 0)
    let last = DashboardPagination(count: 27, selected: 8)
    #expect(first.range == 0..<10)
    #expect(last.range == 20..<27)
    #expect(last.pages == 3 && last.index == 2)
    #expect(DashboardPagination(count: 0, selected: 1).range.isEmpty)
    #expect(displayedOrder(nil as Int?, 0, descending: false) == .orderedDescending)
    #expect(displayedOrder(3, 1, descending: true) == .orderedAscending)
}

@Test func settingsSearchFindsLiveOutputAndSeparatesCalendarSurfaces() {
    #expect(SettingsLocation.liveSpeed.matches("输出 Token 速度"))
    #expect(SettingsLocation.liveSpeed.matches("output token speed"))
    #expect(SettingsLocation.menuTokens.matches("菜单栏 活动日历"))
    #expect(!SettingsLocation.activity.matches("菜单栏 活动日历"))
}

@MainActor
@Test func sidebarHandleUsesSelectedSizeAndDisplayEdge() throws {
    var settings = SidebarPreferences()
    settings.autoHides = true
    let display = CGRect(x: -1_440, y: 40, width: 1_440, height: 900)
    #expect(SidebarLayout.frame(in: display, settings: settings, expanded: false, quotaCount: 0).size
            == CGSize(width: 7, height: 82))
    for (size, width, height) in [(SidebarHandleSize.small, 7, 82), (.medium, 10, 118), (.large, 14, 154)] {
        settings.handleSize = size
        settings.edge = .left
        let left = SidebarLayout.frame(in: display, settings: settings, expanded: false, quotaCount: 0)
        #expect(left.size == CGSize(width: width, height: height))
        #expect(left.minX == display.minX && left.midY == display.midY)
        settings.edge = .right
        let right = SidebarLayout.frame(in: display, settings: settings, expanded: false, quotaCount: 0)
        #expect(right.size == left.size && right.maxX == display.maxX)
    }
    let expanded = SidebarLayout.frame(in: display, settings: settings, expanded: true, quotaCount: 2)
    #expect(expanded.width == SidebarLayout.width && expanded.maxX == display.maxX)
    #expect(SidebarWindowController.selectedDisplayIDs(["primary", "external"], selection: "all") == ["primary", "external"])
    #expect(SidebarWindowController.selectedDisplayIDs(["primary", "external"], selection: "external") == ["external"])
    #expect(SidebarWindowController.selectedDisplayIDs(["primary"], selection: "external") == ["primary"])

    settings.display = "all"
    let saved = try JSONDecoder().decode(SidebarPreferences.self, from: JSONEncoder().encode(settings))
    #expect(saved.handleSize == .large && saved.edge == .right && saved.display == "all")
}

@Test func statusQuotaLabelUsesCommandAndPercentageWithoutPeriod() {
    let quota = QuotaWindow(name: "Five-hour limit", usedPercent: 37.2, resetsAt: nil)
    let english = QuotaPresentation(language: .english)
    let chinese = QuotaPresentation(language: .simplifiedChinese)
    #expect(english.statusLabel(.codex, window: quota) == "Codex 37.2%")
    #expect(chinese.statusLabel(.antigravity, window: quota) == "agy 37.2%")
}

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

@Test func rollingOverviewMatchesActivityAndChartAcrossLocalMidnight() throws {
    let end = try #require(ISO8601DateFormatter().date(from: "2026-11-01T19:12:30Z"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let start = end.addingTimeInterval(-86400)
    var data = UsageSnapshot()
    data.records = [-1, 0, 3600, 86_399, 86_400].map { offset in
        UsageRecord(provider: .codex, conversationID: "root", eventID: String(offset), model: "fixture",
                    timestamp: start.addingTimeInterval(Double(offset)), tokens: TokenCounts(input: 1, output: 2))
    }
    let scope = DashboardScope(provider: nil, origin: .all, window: .last24h, from: start, until: end,
                               day: calendar.startOfDay(for: end), calendar: calendar,
                               excluded: UsageSourceExclusions(snapshot: data, settings: data.settings))
    let report = try DashboardOverviewReport(scope: .init(selection: scope, sections: [.dailyUsage, .dailyActivity, .usageSummary],
                                                         months: 5, language: .english), snapshot: data)
    let chart = try #require(report.chart)
    #expect(chart.grouping.hoursOfSingleDay.count == 24)
    #expect(Set(report.activity.keys) == Set(chart.hourly.map(\.interval.start)))
    #expect(report.summary.total.sum == 9)
    #expect(chart.hourly.count == 3 && chart.hourly.allSatisfy { $0.amounts[.output] == 2 })
}

@MainActor
@Test func hourlyWidgetLinkOpensItsScope() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = UsageAppModel(paths: AppPaths(home: directory, dataDirectory: directory))
    let url = try #require(URL(string: "clis-token-usage://dashboard?host=remote:builder&period=last24h"))
    #expect(model.openWidgetURL(url))
    #expect(model.widgetDestination?.period == .last24h)
    #expect(model.widgetDestination?.origin == .remote("builder"))
}
