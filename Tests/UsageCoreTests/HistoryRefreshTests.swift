import Foundation
import Testing
@testable import UsageCore

@Test func dashboardPeriodAndHostSurviveReopening() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let paths = AppPaths(home: root, dataDirectory: root)
    let initial = try await UsageEngine(paths: paths, environment: [:]).loadSettings()
    #expect(initial.dashboardFilters == nil)

    let range = DateInterval(start: Date(timeIntervalSince1970: 1_800_000_000), duration: 7_200)
    let engine = UsageEngine(paths: paths, environment: [:])
    for window in UsageWindow.allCases {
        var selection = DashboardFilters()
        selection.window = window
        selection.origin = .remote("local")
        selection.customRange = range
        let saved = selection
        _ = try await engine.updateSettings { $0.dashboardFilters = saved }
        let reopened = try await UsageEngine(paths: paths, environment: [:]).loadSettings()
        #expect(reopened.dashboardFilters == saved)
        #expect(reopened.dashboardFilters?.origin.available(in: ["local"]) == .remote("local"))
        #expect(reopened.dashboardFilters?.origin.available(in: []) == .all)
    }
}

@MainActor
@Test func idleDashboardReusesHistoryAndSeesExternalReplacements() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = UsageEngine(paths: AppPaths(home: root, dataDirectory: root), environment: [:])
    _ = try await engine.updateSettings {
        $0.setPollingInterval(nil, kind: .usage)
        $0.setPollingInterval(nil, kind: .quota)
        $0.refreshPricesAutomatically = false
    }

    func replaceHistory(_ output: Int64) throws {
        let row = UsageRecord(provider: .codex, conversationID: "fixture", eventID: "turn",
                              model: "model", timestamp: nil, tokens: TokenCounts(input: 20, output: output))
        try JSONEncoder().encode([row.id: row]).write(to: root.appending(path: "usage.json"), options: .atomic)
    }
    var syncStarts = 0
    try replaceHistory(1)
    let first = try await engine.pollForChanges { syncStarts += 1 }
    #expect(first?.records.first?.tokens.output == 1)
    #expect(first?.lastSyncedAt == nil)
    #expect(try await engine.pollForChanges() == nil)
    try replaceHistory(2)
    #expect(try await engine.pollForChanges { syncStarts += 1 }?.records.first?.tokens.output == 2)
    try FileManager.default.removeItem(at: root.appending(path: "usage.json"))
    #expect(try await engine.pollForChanges()?.records.isEmpty == true)

    let external = UsageEngine(paths: AppPaths(home: root, dataDirectory: root), environment: [:])
    let collected = try await external.tick(force: true, provider: .codex, fetch: .usage)
    #expect(collected.lastSyncedAt != nil)
    #expect(try await engine.pollForChanges { syncStarts += 1 }?.lastSyncedAt == collected.lastSyncedAt)
    #expect(syncStarts == 0)

    _ = try await external.updateSettings { $0.setPollingInterval(15, kind: .usage, for: .codex) }
    let automatic = try await engine.pollForChanges { syncStarts += 1 }
    #expect(syncStarts == 1)
    #expect(try #require(automatic?.lastSyncedAt) > #require(collected.lastSyncedAt))
}

@Test func streamedJSONLinesHandlesLongRecordsAndUnterminatedTail() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let longText = String(repeating: "x", count: 860_000)
    try Data("{\"value\":1}\n{\"value\":2,\"text\":\"\(longText)\"}\n\n{\"value\":3}".utf8)
        .write(to: url)
    var values: [Int] = []
    try JSONLines.read(url) { if let number = $0["value"] as? Int { values.append(number) } }
    #expect(values == [1, 2, 3])
}

@Test func historyGroupsOnlyRelatedAgentsWithinTheirProviderAndHost() throws {
    func event(_ id: String, _ parent: String? = nil, agent: String? = nil, host: String? = nil, review: Bool = false) -> UsageRecord {
        UsageRecord(provider: .codex, conversationID: id, eventID: agent ?? id, model: "model",
                    timestamp: Date(timeIntervalSince1970: 100), tokens: TokenCounts(input: 10),
                    title: id == "root" ? "Readable session" : nil, project: "/repo", origin: host,
                    parentConversationID: parent, agentID: agent, isAutomaticReview: review)
    }
    let rows = [event("root"), event("child", "root"), event("nested", "child"), event("root", agent: "inline"),
                event("root", host: "server"), event("review-1", review: true), event("review-2", review: true)]
    let grouped = ConversationUsage.group(rows)
    #expect(grouped.count == 3)
    #expect(ConversationUsage.count(rows) == grouped.count)
    let local = try #require(grouped.first { $0.id.conversationID == "root" && $0.id.origin == nil })
    #expect(local.title == "Readable session")
    #expect(local.members.map(\.conversationID) == ["root", "child", "inline", "nested"])
    #expect(local.records.count == 4)
    let automatic = grouped.first { $0.isUnlinkedReviewGroup }
    let reviews = try #require(automatic)
    #expect(reviews.members.map(\.conversationID) == ["review-1", "review-2"])
}

@Test func cursorInventoryChildrenKeepTheParentTitleAndLastActivity() throws {
    func entry(_ id: String, _ name: String, _ parent: String? = nil, _ seconds: Double) -> ConversationInventoryEntry {
        ConversationInventoryEntry(provider: .cursor, conversationID: id, title: name, project: "/fixture",
                                   timestamp: Date(timeIntervalSince1970: seconds), source: "ide", parentConversationID: parent)
    }
    let inventory = [entry("nested", "Worker", "child", 90), entry("child", "Agent", "main", 80),
                     entry("main", "Primary conversation", nil, 30)]
    let events = [UsageRecord(provider: .cursor, conversationID: "nested", eventID: "request", model: "x",
                              timestamp: Date(timeIntervalSince1970: 60), tokens: TokenCounts(input: 10, output: 2))]
    let grouped = ConversationUsage.group(events, inventory: inventory)
    #expect(ConversationUsage.count(events, inventory: inventory) == 1)
    let item = try #require(grouped.first)
    #expect(item.id.conversationID == "main" && item.title == "Primary conversation")
    #expect(item.latest == Date(timeIntervalSince1970: 90))
    #expect(item.members.map(\.conversationID) == ["nested"])
    let matched = ConversationUsage.matching(sessionID: "main", records: events, inventory: inventory)
    #expect(matched.inventory.count == 3 && matched.records.count == 1)
}

@Test func cursorReconcilesOverlappingSourcesOnTheSameDayAndHost() async throws {
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let engine = UsageEngine(paths: AppPaths(home: home), environment: [:])
    let file = home.appending(path: "import.json")
    func row(_ event: String, _ day: Int, _ host: String? = nil) -> UsageRecord {
        UsageRecord(provider: .cursor, conversationID: "chat", eventID: event, model: "model",
                    timestamp: Date(timeIntervalSince1970: Double(day * 86400)),
                    tokens: TokenCounts(input: 12, output: 1), origin: host, source: "ide")
    }
    func ingest(_ rows: [UsageRecord]) async throws {
        try Interchange.encode(rows).write(to: file, options: .atomic)
        _ = try await engine.importFile(file)
    }
    let nextDay = row("cursor-dashboard:b", 2)
    let otherHost = row("cursor-dashboard:a", 1, "build")
    let overlapping = row("cursor-dashboard:a", 1)
    let hook = row("cursor-hook:turn", 1)
    let request = row("otel:req", 1)
    try await ingest([overlapping, nextDay, otherHost])
    try await ingest([hook])
    try await ingest([request])
    try await ingest([hook, overlapping])
    let snapshot = try await engine.load()
    #expect(Set(snapshot.records.map(\.id)) == Set([nextDay, otherHost, request].map(\.id)))
}

@Test func historyHidesOnlyTokenlessFamiliesAndMembers() throws {
    func row(_ id: String, _ parent: String?, _ counts: TokenCounts) -> UsageRecord {
        UsageRecord(provider: .codex, conversationID: id, eventID: id, model: nil, timestamp: nil,
                    tokens: counts, title: id == "coordinator" ? "Working session" : nil, parentConversationID: parent)
    }
    let rows = [row("coordinator", nil, .init(input: 0)), row("empty-worker", "coordinator", .init(output: 0)),
                row("working", "coordinator", .init(cachedInput: 20)), row("empty", nil, .init()),
                row("idle-child", "empty", .init(total: 0)), row("independent", nil, .init(output: 1)),
                row("also-idle", "independent", .init(reasoning: 0))]
    let groups = ConversationUsage.group(rows)
    #expect(ConversationUsage.count(rows) == 2)
    #expect(Set(groups.map(\.id.conversationID)) == ["coordinator", "independent"])
    let active = try #require(groups.first { $0.id.conversationID == "coordinator" })
    #expect(active.title == "Working session" && active.members.map(\.conversationID) == ["working"])
    #expect(active.records.count == 1)
    let indexedOnly = ConversationInventoryEntry(provider: .cursor, conversationID: "meta", title: "Title",
                                                project: nil, timestamp: nil, source: "ide")
    #expect(ConversationUsage.count([], inventory: [indexedOnly]) == 0)
    #expect(ConversationUsage.group([], inventory: [indexedOnly]).isEmpty)
}
