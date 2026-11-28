import Foundation

enum CodexAdapter {
    static func scan(_ context: ScanContext) -> SourceScan {
        let root = context.directory(".codex", environment: "CODEX_HOME")
        let names = titles(at: root.appending(path: "session_index.jsonl"))
        let files = ["sessions", "archived_sessions"].flatMap {
            context.files(in: root.appending(path: $0)) {
                $0.lastPathComponent.hasPrefix("rollout-")
                    && ["jsonl", "zst"].contains($0.pathExtension)
            }
        }
        return context.collect(files) { try parse($0, titles: names) }
    }

    static func parse(_ url: URL, titles: [String: String] = [:]) throws -> [UsageRecord] {
        struct Pending {
            let identity: String
            let eventID: String
            let turn: String?
            let model: String?
            let stamp: Date?
            let tokens: TokenCounts
        }

        var thread: String?
        var vendor: String?
        var project: String?
        var currentModel: String?
        var currentTurn: String?
        var modelByTurn: [String: String] = [:]
        var cumulative: TokenCounts?
        var rows: [Pending] = []
        var pendingLegacy: Pending?
        var lastModern: (turn: String?, counts: TokenCounts, cumulative: TokenCounts?)?

        try JSONLines.read(url) { object in
            guard let kind = object["type"] as? String, let payload = object["payload"] as? JSONObject else { return }
            let stamp = JSONFields.date(object["timestamp"])
            switch kind {
            case "session_meta":
                if let id = payload["id"] as? String, thread == nil {
                    thread = id
                    project = payload["cwd"] as? String
                    vendor = payload["model_provider"] as? String
                    currentModel = payload["model"] as? String
                }
            case "turn_context":
                currentTurn = payload["turn_id"] as? String ?? currentTurn
                currentModel = payload["model"] as? String ?? currentModel
                if let currentTurn, let currentModel { modelByTurn[currentTurn] = currentModel }
            case "token_usage_record":
                guard let id = payload["thread_id"] as? String ?? thread,
                      thread == nil || thread == id,
                      let response = payload["response_id"] as? String,
                      let tokens = decode(payload["usage"]) else { return }
                let turn = payload["turn_id"] as? String ?? currentTurn
                let threadTotal = decode(payload["thread_token_usage"])
                lastModern = (turn, tokens, threadTotal)
                if let previous = pendingLegacy {
                    if previous.turn != turn || previous.tokens != tokens { rows.append(previous) }
                    pendingLegacy = nil
                }
                rows.append(Pending(
                    identity: id, eventID: "response:" + response, turn: turn, model: currentModel,
                    stamp: stamp, tokens: tokens
                ))
            case "event_msg":
                switch payload["type"] as? String {
                case "task_started", "turn_started":
                    currentTurn = payload["turn_id"] as? String ?? currentTurn
                case "token_count":
                    guard let id = thread, let info = payload["info"] as? JSONObject,
                          let now = decode(info["total_token_usage"]) else { return }
                    let before = cumulative
                    cumulative = now
                    guard before != now else { return }
                    let tokens = before == nil ? (decode(info["last_token_usage"]) ?? now)
                        : difference(now, since: before) ?? decode(info["last_token_usage"])
                    guard let tokens, (tokens.resolvedTotal ?? 0) > 0 else { return }
                    if let previous = lastModern,
                       previous.cumulative == now
                        || (previous.turn == currentTurn && previous.counts == tokens) {
                        lastModern = nil
                        return
                    }
                    lastModern = nil
                    if let pendingLegacy { rows.append(pendingLegacy) }
                    let counters = [now.input, now.output, now.total, now.cachedInput, now.cacheWrite, now.reasoning]
                        .map { $0.map(String.init) ?? "-" }.joined(separator: ":")
                    let stampKey = (object["timestamp"] as? String) ?? ""
                    pendingLegacy = Pending(
                        identity: id, eventID: "legacy:\(stampKey):\(counters)", turn: currentTurn,
                        model: currentModel, stamp: stamp, tokens: tokens
                    )
                default:
                    break
                }
            default:
                break
            }
        }
        if let pendingLegacy { rows.append(pendingLegacy) }

        return rows.map { row in
            let model = row.turn.flatMap { modelByTurn[$0] } ?? row.model
            return UsageRecord(
                provider: .codex, conversationID: row.identity, eventID: row.eventID,
                model: model, timestamp: row.stamp, tokens: row.tokens, title: titles[row.identity],
                project: project, modelVendor: vendor
            )
        }
    }

    private static func titles(at url: URL) -> [String: String] {
        var result: [String: String] = [:]
        try? JSONLines.read(url) { record in
            if let id = record["id"] as? String, let name = record["thread_name"] as? String {
                result[id] = name
            }
        }
        return result
    }

    private static func decode(_ value: Any?) -> TokenCounts? {
        guard let object = value as? JSONObject else { return nil }
        let tokens = TokenCounts(
            input: JSONFields.integer(object["input_tokens"]),
            output: JSONFields.integer(object["output_tokens"]),
            total: JSONFields.integer(object["total_tokens"]),
            cachedInput: JSONFields.integer(object["cached_input_tokens"]),
            cacheWrite: JSONFields.integer(object["cache_write_input_tokens"]),
            reasoning: JSONFields.integer(object["reasoning_output_tokens"])
        )
        return tokens.hasUsage && tokens.isValid ? tokens : nil
    }

    private static func difference(_ after: TokenCounts, since before: TokenCounts?) -> TokenCounts? {
        guard let before else { return after }
        func delta(_ a: Int64?, _ b: Int64?) -> Int64? {
            guard let a, let b else { return nil }
            return a - b
        }
        let result = TokenCounts(
            input: delta(after.input, before.input), output: delta(after.output, before.output),
            total: delta(after.total, before.total), cachedInput: delta(after.cachedInput, before.cachedInput),
            cacheWrite: delta(after.cacheWrite, before.cacheWrite), reasoning: delta(after.reasoning, before.reasoning)
        )
        return result.isValid && result.hasUsage ? result : nil
    }
}

enum ClaudeAdapter {
    static func scan(_ context: ScanContext) -> SourceScan {
        let home = context.directory(".claude", environment: "CLAUDE_CONFIG_DIR")
        return context.collect(context.files(in: home.appending(path: "projects")) {
            $0.pathExtension == "jsonl"
        }, parse: parse)
    }

    static func parse(_ url: URL) throws -> [UsageRecord] {
        var rows: [String: UsageRecord] = [:]
        var names: [String: String] = [:]
        try JSONLines.read(url) { object in
            guard let session = object["sessionId"] as? String else { return }
            if object["type"] as? String == "custom-title", let title = object["customTitle"] as? String {
                names[session] = title
            }
            guard object["type"] as? String == "assistant",
                  let message = object["message"] as? JSONObject,
                  let id = message["id"] as? String,
                  let usage = message["usage"] as? JSONObject,
                  (message["model"] as? String) != "<synthetic>" else { return }
            let input = JSONFields.integer(usage["input_tokens"])
            let cached = JSONFields.integer(usage["cache_read_input_tokens"]) ?? (input == nil ? nil : 0)
            let written = JSONFields.integer(usage["cache_creation_input_tokens"]) ?? (input == nil ? nil : 0)
            let writeBreakdown = usage["cache_creation"] as? JSONObject
            let outputDetails = usage["output_tokens_details"] as? JSONObject
            let record = UsageRecord(
                provider: .claude, conversationID: session, eventID: id,
                model: message["model"] as? String, timestamp: JSONFields.date(object["timestamp"]),
                tokens: TokenCounts(
                    input: adding(adding(input, cached), written),
                    output: JSONFields.integer(usage["output_tokens"]), cachedInput: cached,
                    cacheWrite: written, reasoning: JSONFields.integer(outputDetails?["reasoning_tokens"])
                        ?? JSONFields.integer(outputDetails?["thinking_tokens"])
                ),
                project: object["cwd"] as? String, modelVendor: "anthropic",
                cacheWriteLong: JSONFields.integer(writeBreakdown?["ephemeral_1h_input_tokens"])
            )
            if let previous = rows[record.id],
               (previous.tokens.output ?? 0) > (record.tokens.output ?? 0) { return }
            rows[record.id] = record
        }
        return rows.values.map { $0.withMetadata(title: names[$0.conversationID]) }
    }
}
