import Foundation
import SQLite3

enum OpenCodeAdapter {
    static func scan(_ context: ScanContext) -> SourceScan {
        let base = context.directory(".local/share", environment: "XDG_DATA_HOME")
            .appendingPathComponent("opencode", isDirectory: true)
        let fileManager = FileManager.default
        let databases: [URL]
        if let override = context.environment["OPENCODE_DB"], !override.isEmpty {
            switch override {
            case ":memory:":
                databases = []
            default:
                let url = override.hasPrefix("/")
                    ? URL(fileURLWithPath: override)
                    : base.appendingPathComponent(override)
                databases = fileManager.fileExists(atPath: url.path) ? [url] : []
            }
        } else {
            let paths = try? fileManager.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isRegularFileKey])
            databases = (paths ?? []).filter { url in
                let name = url.deletingPathExtension().lastPathComponent
                return url.pathExtension == "db" && (name == "opencode" || name.hasPrefix("opencode-"))
                    && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }

        var result = context.collectScans(databases, sqlite: true, transcriptFormat: "opencode-native") {
            SourceScan(records: try readDatabase($0))
        }
        if context.environment["OPENCODE_DB"] == ":memory:" {
            result.note = "OpenCode is using an in-memory database. Its usage is unavailable from local storage."
        }

        let storage = base.appendingPathComponent("storage", isDirectory: true)
        let messageRoot = storage.appendingPathComponent("message", isDirectory: true)
        let messages = context.files(in: messageRoot) { $0.pathExtension == "json" }
        if !messages.isEmpty {
            let sessionRoot = storage.appendingPathComponent("session", isDirectory: true)
            var sessions: [String: JSONObject] = [:]
            for url in context.files(in: sessionRoot, matching: { $0.pathExtension == "json" }) {
                if let object = try? JSONFields.object(Data(contentsOf: url)),
                   let id = object["id"] as? String {
                    sessions[id] = object
                }
            }
            var json = context.collect(messages) { url in
                let object = try JSONFields.object(Data(contentsOf: url))
                guard object["role"] as? String == "assistant",
                      let tokens = object["tokens"] as? JSONObject else { return [] }
                let conversationID = object["sessionID"] as? String
                    ?? url.deletingLastPathComponent().lastPathComponent
                let eventID = object["id"] as? String ?? url.deletingPathExtension().lastPathComponent
                let time = object["time"] as? JSONObject
                let session = sessions[conversationID]
                let path = object["path"] as? JSONObject
                return usage(
                    conversationID: conversationID, eventID: eventID,
                    model: object["modelID"] as? String,
                    vendor: object["providerID"] as? String,
                    timestamp: JSONFields.date(time?["completed"] ?? time?["created"]),
                    title: nil,
                    project: session?["directory"] as? String ?? path?["cwd"] as? String,
                    tokens: tokens, legacy: true
                ).map { [$0] } ?? []
            }
            json.records = json.records.map { record in
                let session = sessions[record.conversationID]
                let parent = parentID(session?["parentID"] as? String, of: record.conversationID)
                return record.withMetadata(title: session?["title"] as? String, parentID: parent,
                                           parentTitle: parent.flatMap { sessions[$0]?["title"] as? String })
            }
            result.merge(json)
        }

        // SQLite migrations preserve the original message IDs.
        var indices: [OpenCodeMessageID: Int] = [:]
        var distinct: [UsageRecord] = []
        for row in result.records {
            let id = OpenCodeMessageID(session: row.conversationID, message: row.eventID)
            if let index = indices[id] {
                let existing = distinct[index]
                if (existing.parentConversationID == nil || existing.parentConversationID == row.parentConversationID),
                   row.parentConversationID != nil {
                    distinct[index] = existing.withMetadata(parentID: row.parentConversationID,
                                                            parentTitle: existing.parentTitle ?? row.parentTitle)
                }
            } else {
                indices[id] = distinct.count
                distinct.append(row)
            }
        }
        result.records = distinct
        return result
    }

    private struct OpenCodeMessageID: Hashable {
        let session: String
        let message: String
    }

    private static func readDatabase(_ url: URL) throws -> [UsageRecord] {
        var db: OpaquePointer?
        let opened = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        defer { sqlite3_close(db) }
        guard opened == SQLITE_OK, let db else { throw OpenCodeReadError(operation: "open", code: opened) }
        sqlite3_busy_timeout(db, 500)

        let modern = try columns(in: "session_message", db: db)
        let modernSessions = try columns(in: "session_v2", db: db)
        let legacy = try columns(in: "message", db: db)
        let legacySessions = try columns(in: "session", db: db)

        var records: [UsageRecord] = []
        var recognized = false
        if !modern.isEmpty && !modernSessions.isEmpty {
            let fork = modernSessions.contains("fork_session_id")
                ? "AND (s.fork_session_id IS NULL OR m.time_created >= s.time_created)" : ""
            let parent = lineageSQL(in: "session_v2", columns: modernSessions)
            let sql = """
                SELECT m.session_id, m.id, m.time_created, s.title, s.directory,
                       json_extract(m.data, '$.model.id'), json_extract(m.data, '$.model.providerID'),
                       json_extract(m.data, '$.tokens'), \(parent.columns)
                FROM session_message AS m JOIN session_v2 AS s ON s.id = m.session_id
                \(parent.join)
                WHERE m.type = 'assistant' AND json_type(m.data, '$.tokens') = 'object'
                \(fork)
                """
            records += try readMessages(db, sql: sql, legacy: false)
            recognized = true
        }
        if !legacy.isEmpty && !legacySessions.isEmpty {
            let fork = legacySessions.contains("fork_session_id")
                ? "AND (s.fork_session_id IS NULL OR m.time_created >= s.time_created)" : ""
            let parent = lineageSQL(in: "session", columns: legacySessions)
            let sql = """
                SELECT m.session_id, m.id, m.time_created, s.title, s.directory,
                       json_extract(m.data, '$.modelID'), json_extract(m.data, '$.providerID'),
                       json_extract(m.data, '$.tokens'), \(parent.columns)
                FROM message AS m JOIN session AS s ON s.id = m.session_id
                \(parent.join)
                WHERE json_extract(m.data, '$.role') = 'assistant'
                  AND json_type(m.data, '$.tokens') = 'object'
                \(fork)
                """
            records += try readMessages(db, sql: sql, legacy: true)
            recognized = true
        }
        guard recognized else { throw OpenCodeReadError(operation: "recognize schema", code: SQLITE_SCHEMA) }
        return records
    }

    private static func parentID(_ value: String?, of conversation: String) -> String? {
        guard let value, !value.isEmpty, value != conversation else { return nil }
        return value
    }

    private static func lineageSQL(in table: String, columns: Set<String>) -> (columns: String, join: String) {
        guard columns.contains("parent_id") else { return ("NULL, NULL", "") }
        return ("s.parent_id, parent.title", "LEFT JOIN \(table) AS parent ON parent.id = s.parent_id")
    }

    private static func columns(in table: String, db: OpaquePointer) throws -> Set<String> {
        var names: Set<String> = []
        try query(db, "PRAGMA table_info(\(table))") { row in
            if let name = column(row, 1) { names.insert(name) }
        }
        return names
    }

    private static func readMessages(_ db: OpaquePointer, sql: String, legacy: Bool) throws -> [UsageRecord] {
        var records: [UsageRecord] = []
        try query(db, sql) { row in
            guard let conversationID = column(row, 0), let eventID = column(row, 1),
                  let value = column(row, 7) else { return }
            let tokens = try JSONFields.object(Data(value.utf8))
            let timestamp = sqlite3_column_type(row, 2) == SQLITE_NULL
                ? nil : JSONFields.date(sqlite3_column_int64(row, 2))
            if let item = usage(
                conversationID: conversationID, eventID: eventID,
                model: column(row, 5), vendor: column(row, 6), timestamp: timestamp,
                title: column(row, 3), project: column(row, 4), tokens: tokens, legacy: legacy,
                parentConversationID: parentID(column(row, 8), of: conversationID), parentTitle: column(row, 9)
            ) {
                records.append(item)
            }
        }
        return records
    }

    private static func usage(
        conversationID: String, eventID: String, model: String?, vendor: String?, timestamp: Date?,
        title: String?, project: String?, tokens: JSONObject, legacy: Bool,
        parentConversationID: String? = nil, parentTitle: String? = nil
    ) -> UsageRecord? {
        let cache = tokens["cache"] as? JSONObject
        let cacheRead = JSONFields.integer(cache?["read"])
        let cacheWrite = JSONFields.integer(cache?["write"])
        let reasoning = JSONFields.integer(tokens["reasoning"])
        let input = tokenSum(JSONFields.integer(tokens["input"]), cacheRead, cacheWrite)
        let rawOutput = JSONFields.integer(tokens["output"])
        let reportedTotal = legacy ? JSONFields.integer(tokens["total"]) : nil
        let output: Int64?
        if legacy, let total = reportedTotal, let input, let rawOutput,
           total == tokenSum(input, rawOutput) {
            // Earlier SDKs could expose reasoning as part of the reported output.
            output = rawOutput
        } else {
            output = tokenSum(rawOutput, reasoning)
        }
        let total = reportedTotal ?? tokenSum(input, output)
        guard [input, output, total].contains(where: { ($0 ?? 0) > 0 }) else { return nil }
        return UsageRecord(
            provider: .opencode, conversationID: conversationID, eventID: eventID,
            model: model, timestamp: timestamp,
            tokens: TokenCounts(
                input: input, output: output, total: total,
                cachedInput: cacheRead, cacheWrite: cacheWrite, reasoning: reasoning
            ),
            title: title, project: project, modelVendor: vendor, parentConversationID: parentConversationID,
            parentTitle: parentConversationID == nil ? nil : parentTitle
        )
    }

    private static func query(
        _ db: OpaquePointer, _ sql: String, visit: (OpaquePointer) throws -> Void
    ) throws {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard prepared == SQLITE_OK, let statement else {
            throw OpenCodeReadError(operation: "prepare query", code: prepared)
        }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            try visit(statement)
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw OpenCodeReadError(operation: "read", code: status) }
    }

    private static func column(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard let text = sqlite3_column_text(statement, index) else { return nil }
        let data = UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(statement, index)))
        return String(decoding: data, as: UTF8.self)
    }

    private struct OpenCodeReadError: LocalizedError {
        let operation: String
        let code: Int32

        var errorDescription: String? { "OpenCode could not \(operation) the database (SQLite \(code))." }
    }
}

enum KimiAdapter {
    static func scan(_ context: ScanContext) -> SourceScan {
        let current: [URL]
        let legacy: [URL]
        if let custom = context.environment["TOKEN_USAGE_KIMI_SOURCE_PATH"], !custom.isEmpty {
            let files = customWires(URL(filePath: custom), context: context)
            current = files.filter(isCodeWire)
            legacy = files.filter { !isCodeWire($0) }
        } else {
            let currentHome = context.directory(".kimi-code", environment: "KIMI_CODE_HOME")
            let legacyHome = context.directory(".kimi", environment: "KIMI_SHARE_DIR")
            current = wires(in: currentHome.appendingPathComponent("sessions"), context: context).filter(isCodeWire)
            legacy = wires(in: legacyHome.appendingPathComponent("sessions"), context: context).filter { !isCodeWire($0) }
        }
        var result = context.collectScans(current, transcriptFormat: "kimi-native") {
            SourceScan(records: try readCodeWire($0))
        }
        let older = context.collectScans(legacy, transcriptFormat: "kimi-native") {
            SourceScan(records: try readLegacyWire($0))
        }
        result.merge(older)
        if older.records.contains(where: { $0.model == nil }) {
            result.note = "Some legacy Kimi logs omit the model name. Their token usage is attributed to Unknown model."
        }
        var seen: Set<String> = []
        result.records = result.records.filter { seen.insert($0.id).inserted }
        return result
    }

    private static func wires(in directory: URL, context: ScanContext) -> [URL] {
        context.files(in: directory.resolvingSymlinksInPath()) { $0.lastPathComponent == "wire.jsonl" }
    }

    private static func isCodeWire(_ url: URL) -> Bool {
        url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "agents"
    }

    private static func customWires(_ path: URL, context: ScanContext) -> [URL] {
        let root = path.resolvingSymlinksInPath()
        var directory: ObjCBool = false
        let manager = FileManager.default
        guard manager.fileExists(atPath: root.path, isDirectory: &directory) else { return [] }
        guard directory.boolValue else { return root.lastPathComponent == "wire.jsonl" ? [root] : [] }
        let conventional = ["sessions", ".kimi-code/sessions", ".kimi/sessions"].map { root.appending(path: $0) }.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        let roots = conventional.isEmpty ? [root] : conventional
        let found = Set(roots.flatMap { wires(in: $0, context: context).map { $0.resolvingSymlinksInPath() } })
        return found.sorted { $0.path < $1.path }
    }

    private static func readCodeWire(_ url: URL) throws -> [UsageRecord] {
        let agent = url.deletingLastPathComponent()
        let session = agent.deletingLastPathComponent().deletingLastPathComponent()
        let state = readState(session)
        let forked = state["forkedFrom"] is String
        let createdAt = JSONFields.date(state["createdAt"])

        var records: [UsageRecord] = []
        var index = 0
        try JSONLines.read(url) { line in
            index += 1
            if line["type"] as? String == "forked" {
                // Forks persist a copy of their parent's wire log followed by a marker.
                records.removeAll()
                return
            }
            guard line["type"] as? String == "usage.record",
                  let usage = line["usage"] as? JSONObject else { return }
            let time = JSONFields.date(line["time"])
            if forked, let createdAt, let time, time < createdAt { return }
            if let record = usageRecord(
                usage, camelCase: true,
                conversationID: session.lastPathComponent,
                eventID: "\(agent.lastPathComponent):\(index)",
                stream: agent.lastPathComponent,
                model: line["model"] as? String,
                vendor: line["providerID"] as? String,
                time: time, state: state
            ) {
                records.append(record)
            }
        }
        return records
    }

    private static func readLegacyWire(_ url: URL) throws -> [UsageRecord] {
        let parent = url.deletingLastPathComponent()
        let nestedAgent = parent.deletingLastPathComponent().lastPathComponent == "subagents"
        let session = nestedAgent
            ? parent.deletingLastPathComponent().deletingLastPathComponent() : parent
        let state = readState(session)
        var records: [UsageRecord] = []
        var index = 0
        var seen: Set<String> = []
        try JSONLines.read(url) { line in
            index += 1
            let message = line["message"] as? JSONObject ?? line
            guard message["type"] as? String == "StatusUpdate",
                  let payload = message["payload"] as? JSONObject,
                  let usage = payload["token_usage"] as? JSONObject else { return }
            let rawTime = line["timestamp"] ?? line["time"]
            // The Python CLI persists time.time() as fractional Unix seconds.
            let time = JSONFields.date(rawTime) ?? (rawTime as? Double).flatMap {
                guard $0.isFinite else { return nil }
                return Date(timeIntervalSince1970: $0)
            }
            let stream = nestedAgent ? parent.lastPathComponent : "main"
            let messageID = payload["message_id"] as? String
            let eventID = "legacy:\(stream):\(messageID ?? String(index))"
            guard seen.insert(eventID).inserted else { return }
            if let record = usageRecord(
                usage, camelCase: false,
                conversationID: session.lastPathComponent, eventID: eventID,
                stream: stream,
                model: payload["model"] as? String,
                vendor: payload["provider"] as? String,
                time: time, state: state
            ) {
                records.append(record)
            }
        }
        return records
    }

    private static func usageRecord(
        _ usage: JSONObject, camelCase: Bool, conversationID: String, eventID: String, stream: String,
        model: String?, vendor: String?, time: Date?, state: JSONObject
    ) -> UsageRecord? {
        let cacheRead = JSONFields.integer(usage[camelCase ? "inputCacheRead" : "input_cache_read"])
        let cacheWrite = JSONFields.integer(usage[camelCase ? "inputCacheCreation" : "input_cache_creation"])
        let input = tokenSum(JSONFields.integer(usage[camelCase ? "inputOther" : "input_other"]), cacheRead, cacheWrite)
        let output = JSONFields.integer(usage["output"])
        let total = tokenSum(input, output)
        guard [input, output, total].contains(where: { ($0 ?? 0) > 0 }) else { return nil }
        let agentID = ["main", "root"].contains(stream) ? nil : stream
        return UsageRecord(
            provider: .kimi, conversationID: conversationID, eventID: eventID,
            model: model, timestamp: time,
            tokens: TokenCounts(input: input, output: output, total: total, cachedInput: cacheRead, cacheWrite: cacheWrite),
            title: state["title"] as? String, project: state["cwd"] as? String, modelVendor: vendor,
            parentTitle: agentID == nil ? nil : state["title"] as? String, agentID: agentID
        )
    }

    private static func readState(_ session: URL) -> JSONObject {
        let url = session.appendingPathComponent("state.json")
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONFields.object(data)) ?? [:]
    }
}

private func tokenSum(_ fields: Int64?...) -> Int64? {
    let counts = fields.compactMap { $0 }
    guard !counts.isEmpty else { return nil }
    var total: Int64 = 0
    for value in counts {
        let next = total.addingReportingOverflow(value)
        guard !next.overflow else { return nil }
        total = next.partialValue
    }
    return total
}
