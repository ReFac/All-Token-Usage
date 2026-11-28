import Foundation
import Testing
@testable import UsageCore

@Test func cursorTelemetryIncludesOnlyCLIModelsAndUsesReportedCounts() throws {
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
        envelope("cli", model: "Auto"),
    ]]).write(to: url)

    let records = try CursorAdapter.parseCapture(url)
    #expect(records.count == 2)
    #expect(Set(records.compactMap(\.model)) == ["composer-2.5"])
    #expect(records.allSatisfy { $0.tokens.resolvedTotal == 19 })
    #expect(records.allSatisfy { $0.conversationID == "session-1" })
}
