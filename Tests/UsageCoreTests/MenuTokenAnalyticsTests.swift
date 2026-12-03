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
    #expect(details.activity.count == 153)
    #expect(details.activity.first?.date == formatter.date(from: "2026-06-29T16:00:00Z"))
    #expect(details.activity.last?.tokens == 110)
    #expect(details.activity.dropLast().last?.tokens == 90)
    #expect(details.trends[.last24h]?.count == 24)
    #expect(details.trends[.last24h]?.compactMap(\.tokens) == [90, 110])
    #expect(details.models[.week]?.map(\.name) == ["test-a", "test-b"])
    #expect(details.models[.week]?.first?.share == 0.55)
}

@Test func menuTokenTrendOffersOnlyThreeRecentRanges() throws {
    #expect(MenuTokenTrendRange.allCases == [.last24h, .week, .month])
    let calendar = Calendar(identifier: .gregorian)
    let today = calendar.startOfDay(for: Date())
    let first = try #require(calendar.date(byAdding: .day, value: -30, to: today))
    var snapshot = UsageSnapshot()
    snapshot.records = [
        UsageRecord(provider: .codex, conversationID: "c", eventID: "old", model: "test", timestamp: first,
                    tokens: TokenCounts(total: 630)),
        UsageRecord(provider: .codex, conversationID: "c", eventID: "new", model: "test", timestamp: today,
                    tokens: TokenCounts(total: 124)),
    ]
    let analytics = MenuTokenAnalytics(snapshot: snapshot, now: today.addingTimeInterval(1), calendar: calendar)
    #expect(analytics.trends.mapValues(\.count) == [.last24h: 24, .week: 7, .month: 30])
    #expect(analytics.trends.values.allSatisfy { $0.compactMap(\.tokens) == [124] })
    #expect(analytics.models.values.allSatisfy { $0.first?.tokens == 124 })
}

@Test func menuTokenHostFiltersCardsCalendarTrendAndModels() throws {
    let calendar = Calendar(identifier: .gregorian)
    let now = Date()
    let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: now))
    var snapshot = UsageSnapshot()
    snapshot.records = [
        UsageRecord(provider: .codex, conversationID: "local", eventID: "one", model: "local-model",
                    timestamp: now, tokens: TokenCounts(total: 20), reportedCostUSD: 1),
        UsageRecord(provider: .claude, conversationID: "remote", eventID: "two", model: "ssh-model",
                    timestamp: now.addingTimeInterval(-0.001), tokens: TokenCounts(total: 50), origin: "local", reportedCostUSD: 2),
        UsageRecord(provider: .codex, conversationID: "other", eventID: "three", model: "other-model",
                    timestamp: yesterday, tokens: TokenCounts(total: 75), origin: "other", reportedCostUSD: 3),
    ]

    let local = MenuTokenAnalytics(snapshot: snapshot, now: now, calendar: calendar, origin: .local)
    #expect(local.cards[.week]?.total.sum == 20)
    let all = MenuTokenAnalytics(snapshot: snapshot, now: now, calendar: calendar)
    #expect(all.cards[.week]?.total.sum == 145)

    let savedOrigin = UsageOrigin.remote("local")
    snapshot.settings.menuBar.tokenUsageHost = savedOrigin
    let settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(snapshot.settings))
    #expect(settings.menuBar.tokenUsageHost == savedOrigin)
    let remote = MenuTokenAnalytics(snapshot: snapshot, now: now, calendar: calendar, origin: settings.menuBar.tokenUsageHost)
    for range in MenuTokenAnalytics.SummaryRange.allCases {
        #expect(remote.cards[range]?.total.sum == 50)
        #expect(remote.cards[range]?.cost.estimatedUSD == 2)
    }
    #expect(remote.activity.compactMap(\.tokens) == [50])
    #expect(remote.trends.values.allSatisfy { $0.compactMap(\.tokens) == [50] })
    #expect(remote.models.values.allSatisfy { $0.map(\.name) == ["ssh-model"] && $0.first?.share == 1 })

    let empty = MenuTokenAnalytics(snapshot: snapshot, now: now, calendar: calendar, origin: .remote("empty-build"))
    #expect(empty.cards.values.allSatisfy { $0.total.knownEvents == 0 && $0.cost.pricedEvents == 0 })
    #expect(empty.activity.count == all.activity.count)
    #expect(empty.activity.allSatisfy { !$0.hasEvents })
    #expect(empty.trends.values.allSatisfy { $0.allSatisfy { !$0.hasEvents } })
    #expect(empty.models.isEmpty)
}

@Test func menuActivityIncludesAnEntireLeapYearThroughToday() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let formatter = ISO8601DateFormatter()
    let now = try #require(formatter.date(from: "2024-02-29T18:00:00Z"))
    let first = try #require(formatter.date(from: "2023-03-01T00:00:00Z"))
    let today = calendar.startOfDay(for: now)
    var snapshot = UsageSnapshot()
    snapshot.settings.menuActivityCalendarMonths = 12
    snapshot.records = [
        UsageRecord(provider: .codex, conversationID: "old", eventID: "old", model: "fixture",
                    timestamp: first.addingTimeInterval(-1), tokens: TokenCounts(total: 10)),
        UsageRecord(provider: .codex, conversationID: "first", eventID: "first", model: "fixture",
                    timestamp: first, tokens: TokenCounts(total: 20)),
        UsageRecord(provider: .codex, conversationID: "today", eventID: "today", model: "fixture",
                    timestamp: today, tokens: TokenCounts(total: 30)),
    ]
    let analytics = MenuTokenAnalytics(snapshot: snapshot, now: now, calendar: calendar)
    #expect(analytics.activity.count == 366)
    #expect(analytics.activity.first?.date == first && analytics.activity.first?.tokens == 20)
    #expect(analytics.activity.last?.date == today && analytics.activity.last?.tokens == 30)
    #expect(analytics.activity.compactMap(\.tokens) == [20, 30])
    let previous = try #require(calendar.date(byAdding: .day, value: -1, to: now))
    let withoutLeapDay = MenuTokenAnalytics(snapshot: snapshot, now: previous, calendar: calendar)
    #expect(withoutLeapDay.activity.count == 365)
}

@Test func threeMonthActivityRetainsDaysOutsideMonthlyTrend() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let formatter = ISO8601DateFormatter()
    let now = try #require(formatter.date(from: "2026-11-29T18:00:00Z"))
    let first = try #require(formatter.date(from: "2026-08-30T00:00:00Z"))
    var snapshot = UsageSnapshot()
    snapshot.settings.menuActivityCalendarMonths = 3
    snapshot.records = [
        UsageRecord(provider: .codex, conversationID: "old", eventID: "old", model: "fixture",
                    timestamp: first.addingTimeInterval(-1), tokens: TokenCounts(total: 10)),
        UsageRecord(provider: .codex, conversationID: "new", eventID: "new", model: "fixture",
                    timestamp: first, tokens: TokenCounts(total: 20)),
    ]
    let analytics = MenuTokenAnalytics(snapshot: snapshot, now: now, calendar: calendar)
    #expect(analytics.activity.count == 92)
    #expect(analytics.activity.first?.date == first)
    #expect(analytics.activity.compactMap(\.tokens) == [20])
    #expect(analytics.trends[.month]?.compactMap(\.tokens) == [])
    #expect(analytics.models.isEmpty)
}

@Test func menuTokenTrendReadsPreviouslySavedRanges() throws {
    let baseline = try JSONEncoder().encode(MenuBarPreferences())
    let fields = try #require(JSONSerialization.jsonObject(with: baseline) as? [String: Any])
    for (value, expected) in [("day", MenuTokenTrendRange.last24h), ("total", .month), ("week", .week)] {
        var stored = fields
        stored["tokenTrend"] = value
        let data = try JSONSerialization.data(withJSONObject: stored)
        let preferences = try JSONDecoder().decode(MenuBarPreferences.self, from: data)
        #expect(preferences.tokenTrendRange == expected)
        let migrated = try JSONSerialization.jsonObject(with: JSONEncoder().encode(preferences)) as? [String: Any]
        #expect(migrated?["tokenTrend"] as? String == expected.rawValue)
    }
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
    settings.menuBar.tokenTrendRange = .month
    settings.menuBar.showsMultipleAccountLabels = true

    let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    #expect(decoded.orderedProviders.prefix(3) == [.codex, .cursor, .claude])
    #expect(decoded.orderedMenuBarProviders.prefix(4) == [.gemini, .claude, .codex, .cursor])
    #expect(decoded.menuBar.preferredTab == .tokens)
    #expect(!decoded.menuBar.tokenSections.models)
    #expect(decoded.menuBar.tokenTrendRange == .month)
    #expect(decoded.menuBar.showsMultipleAccountLabels)
}

@Test func statusItemUsesTrackedAccountsAcrossProvidersInMenuOrder() throws {
    func status(_ provider: Provider, used: Double) -> AccountStatus {
        AccountStatus(provider: provider, executablePath: nil, windows: [
            QuotaWindow(name: "Usage", usedPercent: used, resetsAt: nil),
        ], checkedAt: nil, message: nil)
    }

    let now = Date()
    let codex = status(.codex, used: 60)
    var snapshot = UsageSnapshot()
    snapshot.accounts = [codex, status(.cursor, used: 20), status(.claude, used: 10)]
    snapshot.codexAccounts = [
        CodexAccountQuota(profileID: nil, label: "System default", status: codex, isSelected: true, maskedLogin: "c•••@example.test"),
    ]
    var settings = AppSettings()
    settings.menuBar.order = .configured
    settings.menuBar.customOrder = [.cursor, .codex, .claude]
    settings.menuBar.visibleProviders = [.codex, .cursor]
    try settings.setQuotaAccountAlias(" Cursor Team ", for: .cursor, profileID: nil)

    #expect(QuotaMenuData.statusGroups(snapshot: snapshot, settings: settings, now: now).map(\.id) == [.cursor])
    settings.menuBar.visibleProviders = [.cursor, .codex]
    settings.menuBar.statusQuotaProviders = [.claude, .codex, .cursor]
    let labels = QuotaMenuData.statusGroups(snapshot: snapshot, settings: settings, now: now)
    #expect(labels.map(\.id) == [.cursor, .codex, .claude])
    #expect(labels.compactMap(\.preferred).allSatisfy { $0.label == nil && !$0.canRename })
    settings.menuBar.order = .mostUsed
    #expect(QuotaMenuData.groups(snapshot: snapshot, settings: settings, now: now).map(\.id) == [.codex, .cursor])

    let codexTeam = UUID().uuidString
    snapshot.codexAccounts = [
        CodexAccountQuota(profileID: nil, label: "System default", status: codex, isSelected: false),
        CodexAccountQuota(profileID: codexTeam, label: "Project", status: codex, isSelected: true, profileName: "Project"),
    ]
    snapshot.accountIdentities[.codex] = [
        UsageAccountIdentity(provider: .codex, profileID: nil, isSelected: false, profileName: nil, loginName: "casey"),
        UsageAccountIdentity(provider: .codex, profileID: codexTeam, isSelected: true, profileName: "Project", loginName: nil),
    ]
    let ordered = QuotaMenuData.statusGroups(snapshot: snapshot, settings: settings, now: now)
    #expect(ordered.compactMap(\.preferred).map(\.id) == ["codex:" + codexTeam, "cursor:", "claude:"])
    #expect(ordered.first?.preferred?.label == "Project")
    settings.setPollingInterval(nil, kind: .quota, for: .cursor)
    #expect(QuotaMenuData.groups(snapshot: snapshot, settings: settings, now: now).map(\.id) == [.codex])
    #expect(QuotaMenuData.rows(for: .cursor, snapshot: snapshot, settings: settings).count == 1)
    settings.menuBar.showsPlanQuota = false
    #expect(QuotaMenuData.groups(snapshot: snapshot, settings: settings, now: now).isEmpty)
    #expect(QuotaMenuData.statusGroups(snapshot: snapshot, settings: settings, now: now).map(\.id) == [.codex, .claude])
    settings.menuBar.showsPlanQuota = true
    settings.menuBar.showsStatusQuota = false
    #expect(QuotaMenuData.groups(snapshot: snapshot, settings: settings, now: now).map(\.id) == [.codex])
    #expect(QuotaMenuData.statusGroups(snapshot: snapshot, settings: settings, now: now).isEmpty)
    settings.menuBar.showsStatusQuota = true
    settings.menuBar.statusQuotaProviders = []
    let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    #expect(restored.menuBar.statusQuotaProviders == [])
    #expect(QuotaMenuData.statusGroups(snapshot: snapshot, settings: restored, now: now).isEmpty)
}

@Test func statusQuotaColumnsPairConsecutiveSelections() throws {
    let expected = [[1], [1, 2], [1, 2, 3], [1, 2, 3, 4], [1, 2, 3, 4, 5]]
    let columns = [[[1]], [[1, 2]], [[1, 2], [3]], [[1, 2], [3, 4]], [[1, 2], [3, 4], [5]]]
    for (selection, pairs) in zip(expected, columns) {
        #expect(MenuBarTextLayout.quotaColumns(selection).map(Array.init) == pairs)
    }
    for obsolete in ["tokensToday", "spendToday"] {
        let saved = Data("\"\(obsolete)\"".utf8)
        #expect(try JSONDecoder().decode(MenuBarLabelStyle.self, from: saved) == .quota)
    }
    #expect(MenuBarLabelStyle.allCases == [.iconOnly, .spendTotal, .quota])
}

@Test func quotaAccountAliasTracksProfileAndMergesIndependentChanges() async throws {
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let paths = AppPaths(home: home, dataDirectory: home)
    let engine = UsageEngine(paths: paths, environment: [:])
    let named = try AccountProfiles.add(.cursor, name: "Engineering", paths: paths)
    let other = try AccountProfiles.add(.cursor, name: "Personal", paths: paths)
    try AccountProfiles.select(named.id, provider: .cursor, paths: paths)
    var snapshot = try await engine.load()
    #expect(snapshot.activeAccountProfiles[.cursor]?.id == named.id)
    #expect(snapshot.accountProfiles[.cursor]?.count == 2)
    #expect(snapshot.accountIdentities[.cursor]?.isEmpty != false)

    _ = try PlanCredentials.securedStore(paths)
    let keys = paths.dataDirectory.appending(path: "Credentials/profile-api-keys.json")
    try JSONEncoder().encode([named.id: "fixture-key-a"]).write(to: keys)
    snapshot = try await engine.load()
    #expect(snapshot.accountIdentities[.cursor]?.map(\.id) == [named.id])
    #expect(snapshot.accountTitle(for: .cursor, profileID: named.id, settings: .init(), language: .english) == "Grok Build")

    try JSONEncoder().encode([named.id: "fixture-key-a", other.id: "fixture-key-b"]).write(to: keys)
    // The account reader labels a cached quota only when its owner matches the selected profile.
    let observationFile = home.appending(path: "observations.json")
    func cacheQuota(owner: String?) throws {
        try JSONSerialization.data(withJSONObject: [
            "sources": [:], "remoteStatus": [:], "accountSelection": owner.map { ["cursor": $0] } ?? [:],
            "accounts": [
                "cursor": ["provider": "cursor", "windows": [["name": "Plan", "usedPercent": 10]]],
            ],
        ]).write(to: observationFile)
    }
    try cacheQuota(owner: nil)
    snapshot = try await engine.load()
    #expect(snapshot.showsAccountNames(for: .cursor))
    #expect(QuotaMenuData.rows(for: .cursor, snapshot: snapshot, settings: .init()).isEmpty)
    try cacheQuota(owner: named.id)
    snapshot = try await engine.load()
    let now = Date()

    let before = AppSettings()
    var settings = before
    try settings.setQuotaAccountAlias("Default alias", for: .cursor, profileID: nil)
    #expect(QuotaMenuData.groups(snapshot: snapshot, settings: settings, now: now).first?.preferred?.label == "Engineering")
    try settings.setQuotaAccountAlias("Named alias", for: .cursor, profileID: named.id)
    #expect(QuotaMenuData.groups(snapshot: snapshot, settings: settings, now: now).first?.preferred?.label == "Named alias")

    var parallel = before
    try parallel.setQuotaAccountAlias("Qoder team", for: .qoder, profileID: nil)
    try parallel.setQuotaAccountAlias("Another profile", for: .cursor, profileID: UUID().uuidString)
    try parallel.setQuotaAccountAlias("Existing Codex alias", for: .codex, profileID: nil)
    parallel.mergeQuotaAliasChanges(from: before, to: settings)
    let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(parallel))
    #expect(decoded.quotaAccountAliases?["cursor"]?.count == 3)
    #expect(decoded.quotaAccountAlias(for: .qoder, profileID: nil) == "Qoder team")
    #expect(decoded.codexAccountAlias(profileID: nil) == "Existing Codex alias")

    try settings.setQuotaAccountAlias(nil, for: .cursor, profileID: named.id)
    #expect(QuotaMenuData.groups(snapshot: snapshot, settings: settings, now: now).first?.preferred?.label == "Engineering")
    try AccountProfiles.select(nil, provider: .cursor, paths: paths)
    try cacheQuota(owner: nil)
    snapshot = try await engine.load()
    #expect(QuotaMenuData.groups(snapshot: snapshot, settings: settings, now: now).first?.preferred?.label == "Default alias")
    try settings.setQuotaAccountAlias(nil, for: .cursor, profileID: nil)
    settings.language = .simplifiedChinese
    #expect(QuotaMenuData.groups(snapshot: snapshot, settings: settings, now: now).first?.preferred?.label == "系统默认")
}
