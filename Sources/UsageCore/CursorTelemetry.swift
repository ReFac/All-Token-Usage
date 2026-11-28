import Foundation

enum CursorTelemetry {
    // Cursor's OpenTelemetry wire reference documents these attributes on api_request logs.
    static func records(in resources: [JSONObject]) -> [UsageRecord] {
        var rows: [UsageRecord] = []
        for envelope in resources {
            let resource = attributes((envelope["resource"] as? JSONObject)?["attributes"])
            guard resource["service.name"] as? String == "cursor",
                  let surface = resource["cursor.surface"] as? String,
                  surface == "cli" || surface == "desktop" else { continue }
            for scope in envelope["scopeLogs"] as? [JSONObject] ?? [] {
                guard (scope["scope"] as? JSONObject)?["name"] as? String == "cursor.telemetry" else { continue }
                for log in scope["logRecords"] as? [JSONObject] ?? [] {
                    if let record = parseRequest(log, source: surface == "desktop" ? "ide" : "cli") { rows.append(record) }
                }
            }
        }
        return rows
    }

    private static func parseRequest(_ log: JSONObject, source: String) -> UsageRecord? {
        guard (log["body"] as? JSONObject)?["stringValue"] as? String == "api_request" else { return nil }
        let data = attributes(log["attributes"])
        guard let conversation = (data["cursor.conversation.id"] as? String)?.nilIfEmpty,
              let event = (data["cursor.event.id"] as? String)?.nilIfEmpty,
              let fresh = JSONFields.integer(data["cursor.api.request.input_tokens"]),
              let output = JSONFields.integer(data["cursor.api.request.output_tokens"]),
              let hit = JSONFields.integer(data["cursor.api.request.cache_read_tokens"]),
              let write = JSONFields.integer(data["cursor.api.request.cache_creation_tokens"]),
              let input = adding(adding(fresh, hit), write) else { return nil }
        let tokens = TokenCounts(input: input, output: output, cachedInput: hit, cacheWrite: write)
        guard tokens.isValid else { return nil }
        let requestedModel = (data["cursor.model.name"] as? String)?.nilIfEmpty
        let routerModes = ["auto", "thinking", "pro", "premium"]
        let model = requestedModel.flatMap { routerModes.contains($0.lowercased()) ? nil : $0 }
        let timestamp = JSONFields.integer(log["timeUnixNano"]).flatMap { nanos in
            nanos > 0 ? Date(timeIntervalSince1970: Double(nanos) / 1_000_000_000) : nil
        }
        return UsageRecord(
            provider: .cursor, conversationID: conversation, eventID: "otel:\(event)", model: model,
            timestamp: timestamp, tokens: tokens, project: data["cursor.project.name"] as? String, source: source
        )
    }

    private static func attributes(_ value: Any?) -> JSONObject {
        var result: JSONObject = [:]
        for attribute in value as? [JSONObject] ?? [] {
            guard let key = attribute["key"] as? String, let value = attribute["value"] as? JSONObject else { continue }
            if let scalar = value["stringValue"] ?? value["intValue"] { result[key] = scalar }
        }
        return result
    }
}
