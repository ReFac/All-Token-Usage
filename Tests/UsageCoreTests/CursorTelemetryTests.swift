import Foundation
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
