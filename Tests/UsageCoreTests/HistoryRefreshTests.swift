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

@Test func codexSkipsLargeUnmeteredBodiesAndKeepsAdjacentUsageAcrossBlocks() throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let timestamp = "2026-11-29T12:00:00Z"
    let header = #"{"timestamp":"\#(timestamp)","ordinal":1,"#
    let long = String(repeating: "x", count: 800_000)
    let log = [
        header + #""type":"session_meta","payload":{"id":"main","model":"gpt"}}"#,
        header + #""type":"compacted","payload":{"old":"\#(long)"}}"#,
        header + #""type":"event_msg","payload":{"type":"item_completed","text":"\#(long)"}}"#,
        // A noncanonical key order and a payload larger than the read buffer still use the full decoder.
        #"{ "payload" : {"extra":"\#(long)","response_id":"one","usage":{"input_tokens":11,"output_tokens":2}}, "type":"token_usage_record"}"#,
        header + #""type":"token_usage_record","payload":{"response_id":"two","usage":{"input_tokens":3,"output_tokens":7}}}"#,
    ]
    try Data(log.joined(separator: "\n").utf8).write(to: file)
    let rows = try RustCollector.transcript(file, format: "codex")
    #expect(rows.map(\.eventID) == ["response:one", "response:two"])
    #expect(rows.map(\.tokens.resolvedTotal) == [13, 10])
}

@Test func cachedUsageMergePreservesConcurrentWritersAndNoopRevision() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let paths = AppPaths(home: root, dataDirectory: root)
    let a = UsageEngine(paths: paths, environment: [:])
    let b = UsageEngine(paths: paths, environment: [:])
    let store = DiskStore(paths: paths)
    func fixture(_ id: String) throws -> URL {
        let url = root.appending(path: id + ".json")
        let record = UsageRecord(provider: .codex, conversationID: "会话", eventID: id, model: "gpt",
                                 timestamp: nil, tokens: .init(input: 2, output: 1))
        try Interchange.encode([record]).write(to: url)
        return url
    }
    let first = try fixture("first")
    let second = try fixture("second")
    let third = try fixture("third")
    #expect(try await a.importFile(first) == 1)
    _ = try await b.load()
    async let addSecond = a.importFile(second)
    async let addThird = b.importFile(third)
    let counts = try await [addSecond, addThird]
    #expect(counts == [1, 1])
    let revision = store.revision("usage.json")
    #expect(try await a.importFile(first) == 0)
    #expect(store.revision("usage.json") == revision)
    #expect(try await a.load().records.count == 3)
    #expect(try await b.load().records.count == 3)
    let saved = try store.read("usage.json", default: [String: UsageRecord]())
    #expect(saved.keys.contains("5:codex6:会话0:5:first"))
}

@Test func macSettingsKeepOtherClientsFieldsAndSerializeConcurrentEdits() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let paths = AppPaths(home: root, dataDirectory: root)
    let store = AppSettingsStore(paths: paths)
    let file = root.appending(path: "settings.json")
    let initial = Data(#"{"futureOption":"keep","menuBarOptions":{"otherClient":123},"remoteHosts":[{"destination":"old","transport":"saved"}]}"#.utf8)
    try initial.write(to: file)
    #expect(try store.read().remoteHosts.count == 1)
    _ = try store.update { _ in }
    #expect(try Data(contentsOf: file) == initial)
    #expect(throws: UsageError.self) {
        _ = try store.update { $0.liveSpeedSeconds = -1 }
    }
    #expect(try Data(contentsOf: file) == initial)

    try await withThrowingTaskGroup(of: Void.self) { tasks in
        for index in 0..<6 {
            tasks.addTask {
                _ = try store.update { settings in
                    settings.remoteHosts.append(try RemoteHost(destination: "fixture-\(index)"))
                    settings.menuBar.density = .detailed
                }
            }
        }
        try await tasks.waitForAll()
    }
    let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(json["futureOption"] as? String == "keep")
    let menu = try #require(json["menuBarOptions"] as? [String: Any])
    #expect(menu["otherClient"] as? Int == 123 && menu["density"] as? String == "detailed")
    let hosts = try #require(json["remoteHosts"] as? [[String: String]])
    #expect(hosts.count == 7 && hosts.first?["transport"] == "saved")
}
