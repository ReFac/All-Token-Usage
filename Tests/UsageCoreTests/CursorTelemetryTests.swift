import Foundation
import SQLite3
import Testing
@testable import UsageCore

@Test func cursorTelemetryIncludesCLIAndIDEModelsAndUsesReportedCounts() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".json")
    defer { try? FileManager.default.removeItem(at: url) }

    func attribute(_ key: String, _ value: String, number: Bool = false) -> JSONObject {
        ["key": key, "value": [number ? "intValue" : "stringValue": value]]
    }
    func envelope(_ surface: String, model: String) -> JSONObject {
        [
            "resource": ["attributes": [attribute("service.name", "cursor"), attribute("cursor.surface", surface)]],
            "scopeLogs": [[
                "scope": ["name": "cursor.telemetry"],
                "logRecords": [[
                    "body": ["stringValue": "api_request"],
                    "timeUnixNano": "1783800296000000000",
                    "attributes": [
                        attribute("cursor.conversation.id", "session-1"),
                        attribute("cursor.event.id", "request-\(model)"),
                        attribute("cursor.model.name", model),
                        attribute("cursor.api.request.input_tokens", "4", number: true),
                        attribute("cursor.api.request.output_tokens", "5", number: true),
                        attribute("cursor.api.request.cache_read_tokens", "8", number: true),
                        attribute("cursor.api.request.cache_creation_tokens", "2", number: true),
                    ],
                ]],
            ]],
        ]
    }
    try JSONSerialization.data(withJSONObject: ["resourceLogs": [
        envelope("cli", model: "composer-2.5"), envelope("desktop", model: "desktop-model"),
        envelope("cli", model: "Auto"), envelope("cloud_agent", model: "cloud-model"),
    ]]).write(to: url)

    let records = try CursorAdapter.parseCapture(url)
    #expect(records.count == 3)
    #expect(Set(records.compactMap(\.model)) == ["composer-2.5", "desktop-model"])
    #expect(records.first { $0.model == "desktop-model" }?.source == "ide")
    #expect(records.first { $0.model == "composer-2.5" }?.source == "cli")
    #expect(records.allSatisfy { $0.tokens.resolvedTotal == 19 })
    #expect(records.allSatisfy { $0.conversationID == "session-1" })
}

@Test func cursorDashboardAggregatesAccountUsageWithoutInventingConversationIDs() throws {
    let now = try #require(JSONFields.date("2026-11-28T18:00:00Z"))
    let start = try #require(JSONFields.date("2026-11-27T00:00:00Z"))
    let base: JSONObject = [
        "billingItemId": "dashboard-1", "eventTime": "2026-11-28T12:20:21.123Z",
        "product": "cursor", "chargeCategory": "usage",
        "usage": ["Prompt text tokens": "10", "cached-prompt-text-tokens": "3", "Completion text tokens": "7"],
        "displayExtras": ["model": "auto-intelligence:claude-sonnet"],
    ]
    let ide = base.merging(["billingItemId": "dashboard-2", "surface": "desktop", "conversationId": "local-session"]) { _, next in next }
    let cli = base.merging(["billingItemId": "dashboard-3", "surface": "cli", "conversationId": "local-session"]) { _, next in next }
    let bot = base.merging(["billingItemId": "dashboard-4", "product": "grok-bot"]) { _, next in next }
    let result = CursorAccountUsageProbe.parse([base, base, ide, cli, bot], start: start, now: now, localIDEIDs: ["local-session"])
    let report = try #require(result.report)
    #expect(report.buckets.count == 3)
    #expect(report.buckets.allSatisfy { $0.tokens.resolvedTotal == 20 && $0.model == "claude-sonnet" && $0.events == 1 })
    #expect(report.buckets.contains { $0.source == nil })
    #expect(result.records.map(\.eventID) == ["cursor-dashboard:dashboard-2"])
    #expect(result.records.map(\.source) == ["ide"])
}

@Test func cursorDashboardLegacyUsageRequiresAnExactLocalCursorIDEConversation() throws {
    let start = try #require(JSONFields.date("2026-11-27T00:00:00Z"))
    let end = try #require(JSONFields.date("2026-11-29T00:00:00Z"))
    let base: JSONObject = [
        "conversationId": "local-session", "timestamp": "1795867200123", "model": "example-model",
        "tokenUsage": ["inputTokens": 10, "outputTokens": 5, "cacheReadTokens": 4, "cacheWriteTokens": 3],
        "clientType": "USAGE_EVENT_CLIENT_TYPE_IDE",
    ]
    let cli = base.merging(["clientType": "USAGE_EVENT_CLIENT_TYPE_CLI"]) { _, next in next }
    let remote = base.merging(["conversationId": "another-session"]) { _, next in next }
    let headless = base.merging(["isHeadless": true]) { _, next in next }
    let records = CursorAccountUsageProbe.parseLegacy([base, cli, base, remote, headless], start: start, end: end, localIDEIDs: ["local-session"])
    #expect(records.count == 2)
    #expect(Set(records.map(\.eventID)).count == 2)
    #expect(records.allSatisfy { $0.tokens.resolvedTotal == 22 && $0.source == "ide" })
}

@Test func cursorDesktopHookKeepsReportedTokensAndPreservesUnrelatedHooks() throws {
    let manager = FileManager.default
    let home = manager.temporaryDirectory.appending(path: UUID().uuidString)
    let paths = AppPaths(home: home)
    defer { try? manager.removeItem(at: home) }
    try manager.createDirectory(at: paths.terminalExecutable.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: paths.terminalExecutable)
    try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.terminalExecutable.path)

    let config = home.appending(path: ".cursor/hooks.json")
    #expect(try !CursorHooks.isEnabled(paths: paths))
    try manager.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
    let original: JSONObject = ["version": 1, "hooks": ["stop": [["command": "existing"]], "afterFileEdit": [["command": "format"]]]]
    try JSONSerialization.data(withJSONObject: original).write(to: config)
    try CursorHooks.setEnabled(true, paths: paths)
    try CursorHooks.setEnabled(true, paths: paths)
    #expect(try CursorHooks.isEnabled(paths: paths))
    let active = try JSONFields.object(Data(contentsOf: config))["hooks"] as? [String: [JSONObject]]
    #expect(active?["stop"]?.count == 2)
    try CursorHooks.setEnabled(false, paths: paths)
    #expect(try !CursorHooks.isEnabled(paths: paths))
    let disabled = try JSONFields.object(Data(contentsOf: config))["hooks"] as? [String: [[String: String]]]
    #expect(disabled == ["stop": [["command": "existing"]], "afterFileEdit": [["command": "format"]]])

    let payload = """
    {
      "conversation_id": "desktop-chat",
      "generation_id": "turn-1",
      "model_id": "grok-4.7",
      "model": "grok-4.7-high",
      "hook_event_name": "stop",
      "input_tokens": 150,
      "output_tokens": 4,
      "cache_read_tokens": 120,
      "cache_write_tokens": 10,
      "text": "discarded example text"
    }
    """
    let timestamp = try #require(JSONFields.date("2026-11-28T00:01:02Z"))
    let log = home.appending(path: "cursor.hooks.workspaceId-fixture.log")
    try Data("[2026-11-28T00:01:02.000Z] hook\n════\nstop\n════\n\nINPUT:\n\(payload)\n\nOUTPUT:\n{}\n".utf8).write(to: log)
    let rows = try CursorHooks.parseLog(log)
    #expect(rows.map(\.eventID) == ["cursor-hook:turn-1"])
    #expect(rows.map(\.tokens.resolvedTotal) == [154])
    #expect(rows.map(\.model) == ["grok-4.7"])
    #expect(rows.map(\.timestamp) == [timestamp])
    try CursorHooks.record(Data(payload.utf8), paths: paths, now: timestamp)
    try CursorHooks.record(Data(payload.utf8), paths: paths, now: timestamp.addingTimeInterval(10))
    let directory = paths.dataDirectory.appending(path: "CursorHooks")
    let recorded = try #require(manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
    let clean = try JSONFields.object(Data(contentsOf: recorded))
    #expect(clean["text"] == nil)
    #expect(JSONFields.date(clean["timestamp"]) == timestamp)
}

@Test func cursorBillingCSVRemainsSeparateAndInvalidReplacementPreservesIt() async throws {
    let manager = FileManager.default
    let home = manager.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? manager.removeItem(at: home) }
    try manager.createDirectory(at: home, withIntermediateDirectories: false)
    let url = home.appending(path: "cursor.csv")
    let csv = "\u{FEFF}Date,User,Cloud Agent ID,Model,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Total Tokens,Cost\r\n"
        + "2026-11-27T17:20:00Z,\"Example, Person\",,auto-intelligence:claude-sonnet,2,3,9,4,18,0.5\r\n"
        + "2026-11-27T17:21:00Z,Example,,claude-sonnet,2,3,8,4,1000,0.5\r\n"
    try Data(csv.utf8).write(to: url)
    let engine = UsageEngine(paths: AppPaths(home: home), environment: [:])
    #expect(try await engine.importFile(url, provider: .cursor) == 1)
    let snapshot = try await engine.load()
    #expect(snapshot.records.isEmpty)
    #expect(snapshot.cursorAccountUsage == nil)
    let report = try #require(snapshot.cursorImportedUsage)
    #expect(report.importedFromCSV == true)
    #expect(report.buckets.map(\.tokens.resolvedTotal) == [18])
    #expect(report.buckets.map(\.tokens.input) == [14])
    #expect(report.buckets.map(\.model) == ["claude-sonnet"])
    #expect(report.buckets.first?.source == nil)
    try Data("Date,Model\n".utf8).write(to: url)
    await #expect(throws: UsageError.self) { try await engine.importFile(url) }
    #expect(try await engine.load().cursorImportedUsage == report)
}

@Test func cursorDesktopIndexAddsNestedMetadataAndKeepsLastActivity() throws {
    let manager = FileManager.default
    let home = manager.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? manager.removeItem(at: home) }
    let cursor = home.appending(path: "Library/Application Support/Cursor")
    let storage = cursor.appending(path: "User/globalStorage")
    try manager.createDirectory(at: storage, withIntermediateDirectories: true)
    func fixture(_ name: String, _ sql: String) throws {
        var database: OpaquePointer?
        let opened = sqlite3_open(storage.appending(path: name).path, &database)
        defer { sqlite3_close(database) }
        try #require(opened == SQLITE_OK)
        let result = sqlite3_exec(database, sql, nil, nil, nil)
        try #require(result == SQLITE_OK)
    }
    try fixture("conversation-search.db", """
        CREATE TABLE conversations (id TEXT, title TEXT, updated_at INTEGER, source TEXT);
        INSERT INTO conversations VALUES ('root', 'Primary project', 1795860000000, 'local');
        INSERT INTO conversations VALUES ('legacy', 'Existing older chat', 1795860000000, 'local');
        """)
    try fixture("state.vscdb", """
        CREATE TABLE cursorDiskKV (key TEXT, value TEXT);
        INSERT INTO cursorDiskKV VALUES
          ('composerData:root', '{"name":"Composer title","createdAt":1795800000000,"lastUpdatedAt":1795861200000}'),
          ('composerData:child', '{"name":"Worker","createdAt":1795850000000,"lastUpdatedAt":1795862400000,
            "subagentInfo":{"parentComposerId":"root","rootParentConversationId":"root"}}'),
          ('composerData:nested', '{"name":"Nested worker","createdAt":1795850000000,"lastUpdatedAt":1795863600000,
            "subagentInfo":{"parentComposerId":"child","rootParentConversationId":"root"}}'),
          ('composerData:root-fallback','{"subagentInfo":{"parentComposerId":"unavailable","rootParentConversationId":"root"}}'),
          ('composerData:orphan', '{"subagentInfo":{"parentComposerId":"missing"}}');
        """)
    let logs = cursor.appending(path: "logs")
    try manager.createDirectory(at: logs, withIntermediateDirectories: false)
    try Data("""
        [2026-11-28T15:00:00.000Z] Hook
        stop
        INPUT:
        {
          "conversation_id":"nested","generation_id":"one","hook_event_name":"stop","input_tokens":50,"output_tokens":5
        }
        """.utf8).write(to: logs.appending(path: "cursor.hooks.workspaceId-fixture.log"))

    let result = CursorIDEAdapter.scan(ScanContext(home: home, environment: [:]))
    let inventory = Dictionary(uniqueKeysWithValues: result.inventory.map { ($0.conversationID, $0) })
    #expect(Set(inventory.keys) == ["root", "legacy", "child", "nested", "root-fallback"])
    #expect(inventory["root"]?.title == "Primary project")
    #expect(inventory["root"]?.timestamp == Date(timeIntervalSince1970: 1_795_861_200))
    #expect(inventory["nested"]?.timestamp == Date(timeIntervalSince1970: 1_795_863_600))
    #expect(inventory["child"]?.parentConversationID == "root")
    #expect(inventory["nested"]?.parentConversationID == "child")
    #expect(inventory["root-fallback"]?.parentConversationID == "root")
    #expect(result.usage.records.map(\.parentConversationID) == ["child"])
}

@Test func cursorRemoteInventoryIsOptionalAndTagsItsConfiguredHost() async {
    let runner = RemoteCommand(prefix: ["fixture-agent"])
    let records = Data("""
        [{"provider":"cursor","conversationID":"main","eventID":"counted","tokens":{"input":10}}]
        """.utf8)
    let inventory = Data("""
        [{"provider":"cursor","source":"ide","conversationID":"main","title":"Primary"},
         {"provider":"cursor","source":"ide","conversationID":"child","origin":"untrusted",
          "parentConversationID":"main","timestamp":"2026-11-28T17:30:10.123Z"}]
        """.utf8)
    let modern = await RemoteUsage.reading(host: "fixture", provider: .cursor, runner: runner) { command in
        ProcessCapture.Result(status: 0, output: command.contains("inventory") ? inventory : records)
    }
    #expect(modern.error == nil)
    #expect(modern.records.map(\.origin) == ["fixture"])
    #expect(modern.inventory?.map(\.origin) == ["fixture", "fixture"])
    #expect(modern.inventory?.first?.parentConversationID == "main")
    #expect(modern.inventory?.first?.timestamp == JSONFields.date("2026-11-28T17:30:10.123Z"))

    let legacy = await RemoteUsage.reading(host: "fixture", provider: .cursor, runner: runner) { command in
        ProcessCapture.Result(status: command.contains("inventory") ? 2 : 0, output: records)
    }
    #expect(legacy.error == nil)
    #expect(legacy.records.count == 1)
    #expect(legacy.inventory == nil)

    let empty = await RemoteUsage.reading(host: "fixture", provider: .cursor, runner: runner) { command in
        ProcessCapture.Result(status: 0, output: command.contains("inventory") ? Data("[]".utf8) : records)
    }
    #expect(empty.inventory?.isEmpty == true)
}

@Test func remoteBatchDecodesTypedRecordsAndIsolatesInvalidProviders() async throws {
    let payload = Data("""
    {
      "codex":{"records":[{"provider":"codex","conversationID":"thread","eventID":"a","origin":"other",
         "timestamp":"2026-11-29T07:04:03.111Z","tokens":{"input":4,"output":3}}],"failures":1},
      "grok":{"records":[{"provider":"grok","conversationID":"bad","eventID":"a","tokens":{"input":-7}}]},
      "kimi":{"records":"invalid"},
      "claude":{"records":[]}
    }
    """.utf8)
    let rows = await RemoteUsage.readings(host: "server", providers: [.codex, .grok, .kimi, .claude, .zcode],
                                          runner: RemoteCommand(prefix: ["fixture"])) { _ in
        ProcessCapture.Result(status: 0, output: payload)
    }
    let codex = try #require(rows.first)
    #expect(codex.records.map(\.origin) == ["server"])
    #expect(codex.records.first?.tokens.resolvedTotal == 7)
    #expect(codex.records.first?.timestamp == JSONFields.date("2026-11-29T07:04:03.111Z"))
    #expect(codex.error == "Some sources could not be read.")
    #expect(rows.filter { $0.error == "Invalid remote source data." }.map(\.provider) == [.grok, .kimi, .zcode])
    #expect(rows.first { $0.provider == .claude }?.error == nil)
}
