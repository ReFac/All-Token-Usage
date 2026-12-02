import Foundation

struct CodexTurn: Decodable, Sendable {
    let conversationID: String
    let parentConversationID: String?
    let project: String?
    let model: String?
    let timestamp: Date
    let running: Bool

    var key: ConversationKey { ConversationKey(provider: .codex, conversationID: conversationID, origin: nil) }
}

enum CodexAdapter {
    static func scan(_ context: ScanContext) -> SourceScan {
        let root = context.directory(".codex", environment: "CODEX_HOME")
        let recent = context.recentFrom != nil
        let files = (recent ? ["sessions"] : ["sessions", "archived_sessions"]).flatMap {
            context.files(in: root.appending(path: $0)) {
                $0.lastPathComponent.hasPrefix("rollout-")
                    && ["jsonl", "zst"].contains($0.pathExtension)
            }
        }
        var scan = context.collectScans(files, transcriptFormat: "codex") { file in
            SourceScan(records: try parse(file))
        }
        guard !scan.records.isEmpty else { return scan }
        let index = context.codexHistory(at: root)
        for i in scan.records.indices {
            let record = scan.records[i]
            let parent = index.root(of: index.parents[record.conversationID] ?? record.parentConversationID)
            let title = index.titles[record.conversationID]
            let parentName = parent.flatMap { index.titles[$0] }
            if title != record.title || parent != record.parentConversationID || parentName != record.parentTitle {
                scan.records[i] = record.withMetadata(title: title, parentID: parent, parentTitle: parentName)
            }
        }
        return scan
    }

    // Rollouts commonly contain multi-megabyte prompts, tool output and compaction snapshots.
    // Match only the canonical envelope prefix. Other encodings and field orders use the full parser.
    private static let unusedEnvelope = try! NSRegularExpression(
        pattern: #"^\{"timestamp":"[0-9TZ:+.\-]+",(?:"ordinal":[0-9]+,)?"type":(?:"(?:response_item|compacted|world_state|inter_agent_communication_metadata)"|"event_msg","payload":\{"type":"(?:item_completed|agent_message|user_message|agent_reasoning|exec_command_end|patch_apply_end)")"#
    )

    private static func acceptsPrefix(_ prefix: Data) -> Bool {
        let header = String(decoding: prefix, as: UTF8.self)
        return unusedEnvelope.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)) == nil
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

        var parentID: String?
        var automaticReview: Bool?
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

        try JSONLines.read(url, acceptsPrefix: acceptsPrefix) { object in
            guard let kind = object["type"] as? String, let payload = object["payload"] as? JSONObject else { return }
            switch kind {
            case "session_meta":
                if let id = payload["id"] as? String, thread == nil {
                    thread = id
                    let agent = (payload["source"] as? JSONObject)?["subagent"] as? JSONObject
                    if agent != nil || ["subagent", "guardian_review"].contains(payload["thread_source"] as? String ?? "") {
                        parentID = (agent?["thread_spawn"] as? JSONObject)?["parent_thread_id"] as? String
                            ?? payload["parent_thread_id"] as? String
                        if agent?["other"] as? String == "guardian" || payload["thread_source"] as? String == "guardian_review" {
                            automaticReview = true
                        }
                    }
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
                    stamp: JSONFields.date(object["timestamp"]), tokens: tokens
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
                        model: currentModel, stamp: JSONFields.date(object["timestamp"]), tokens: tokens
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
                project: project, modelVendor: vendor, parentConversationID: parentID, isAutomaticReview: automaticReview
            )
        }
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

struct CodexHistoryIndex {
    var titles: [String: String] = [:]
    var parents: [String: String] = [:]

    static func database(in home: URL) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        let versions = files.compactMap { name -> (Int, String)? in
            guard name.hasPrefix("state_"), name.hasSuffix(".sqlite"),
                  let version = Int(name.dropFirst(6).dropLast(7)) else { return nil }
            return (version, name)
        }
        return versions.max(by: { $0.0 < $1.0 }).map { home.appending(path: $0.1) }
    }

    init(titleFile: URL, database: URL?) {
        try? JSONLines.read(titleFile) { record in
            if let id = record["id"] as? String, let name = (record["thread_name"] as? String)?.nilIfEmpty {
                titles[id] = name
            }
        }
        guard let database, let db = try? UsageSourceDatabase(database) else { return }
        var columns = Set<String>()
        try? db.rows("PRAGMA table_info(threads)") { if let name = $0.text(1) { columns.insert(name) } }
        let title = columns.contains("name") ? "coalesce(nullif(name,''),title)" : "title"
        try? db.rows("SELECT id, substr(\(title),1,180) FROM threads") { row in
            if let id = row.text(0), let name = row.text(1)?.nilIfEmpty, self.titles[id] == nil {
                self.titles[id] = name
            }
        }
        if columns.contains("attached_thread_parent_id") {
            try? db.rows("SELECT attached_thread_parent_id, id FROM threads WHERE attached_thread_parent_id IS NOT NULL") { row in
                if let parent = row.text(0)?.nilIfEmpty, let child = row.text(1), parent != child { parents[child] = parent }
            }
        }
        try? db.rows("SELECT parent_thread_id, child_thread_id FROM thread_spawn_edges") { row in
            if let parent = row.text(0), let child = row.text(1), parent != child { parents[child] = parent }
        }
    }

    func root(of parent: String?) -> String? {
        guard var current = parent else { return nil }
        var visited = Set<String>()
        while let next = parents[current], visited.insert(current).inserted { current = next }
        return current
    }
}

enum ClaudeAdapter {
    static func scan(_ context: ScanContext) -> SourceScan {
        let home = context.directory(".claude", environment: "CLAUDE_CONFIG_DIR")
        let files = context.files(in: home.appending(path: "projects")) {
            $0.pathExtension == "jsonl"
        }
        return context.collectScans(files, transcriptFormat: "claude") {
            SourceScan(records: try parse($0))
        }
    }

    static func parse(_ url: URL) throws -> [UsageRecord] {
        let folder = url.deletingLastPathComponent()
        let isAgentFile = folder.lastPathComponent == "subagents" && url.lastPathComponent.hasPrefix("agent-")
        let pathAgent = isAgentFile ? String(url.deletingPathExtension().lastPathComponent.dropFirst(6)) : nil
        let owner = isAgentFile ? folder.deletingLastPathComponent().lastPathComponent : nil
        var rows: [String: UsageRecord] = [:]
        var customTitles: [String: String] = [:]
        var generatedTitles: [String: String] = [:]
        var sessionByEntry: [String: String] = [:]
        var summaries: [(session: String?, leaf: String?, title: String)] = []
        try JSONLines.read(url) { object in
            let kind = object["type"] as? String
            let sessionID = object["sessionId"] as? String
            if kind == "summary", let title = (object["summary"] as? String)?.nilIfEmpty {
                summaries.append((sessionID, object["leafUuid"] as? String, title))
            }
            guard let session = sessionID else { return }
            if let entry = object["uuid"] as? String { sessionByEntry[entry] = session }
            if kind == "custom-title", let title = (object["customTitle"] as? String)?.nilIfEmpty {
                customTitles[session] = title
            } else if kind == "ai-title", let title = (object["aiTitle"] as? String)?.nilIfEmpty {
                generatedTitles[session] = title
            }
            guard kind == "assistant",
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
                cacheWriteLong: JSONFields.integer(writeBreakdown?["ephemeral_1h_input_tokens"]),
                parentConversationID: owner == session ? nil : owner, agentID: object["agentId"] as? String ?? pathAgent
            )
            if let previous = rows[record.id],
               (previous.tokens.output ?? 0) > (record.tokens.output ?? 0) { return }
            rows[record.id] = record
        }
        let basename = url.deletingPathExtension().lastPathComponent
        let fileSession = rows.values.contains { $0.conversationID == basename } ? basename : nil
        var summaryTitles: [String: String] = [:]
        for summary in summaries {
            if let session = summary.session ?? summary.leaf.flatMap({ sessionByEntry[$0] }) ?? fileSession {
                summaryTitles[session] = summary.title
            }
        }
        return rows.values.map { row in
            let session = row.conversationID
            return row.withMetadata(title: customTitles[session] ?? generatedTitles[session] ?? summaryTitles[session])
        }
    }
}
