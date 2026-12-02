import Foundation
import SQLite3

enum AntigravityAdapter {
    static func scan(_ context: ScanContext) -> SourceScan {
        let standard = [
            context.directory(".gemini/antigravity-cli", environment: "ANTIGRAVITY_CLI_DIR"),
            context.directory(".gemini/antigravity"),
            context.directory(".gemini/antigravity-ide"),
            context.directory(".gemini/antigravity-insiders"),
        ]
        var seen: Set<URL> = []
        let roots = (standard + t3Roots(context)).map { $0.resolvingSymlinksInPath() }
            .filter { seen.insert($0).inserted }
        let databases = Set(roots.flatMap { root in
            let conversations = root.appendingPathComponent("conversations").resolvingSymlinksInPath()
            return context.files(in: conversations) { file in
                file.pathExtension.lowercased() == "db"
            }
        })
        var result = context.collect(databases.sorted { $0.path < $1.path }, sqlite: true, parse: readConversation)
        let transcripts = Set(roots.flatMap(transcriptFiles))
        result.merge(context.collect(transcripts.sorted { $0.path < $1.path }, parse: readTranscript))

        // SQLite retains the exact reasoning counter and the underlying model ID.
        // The transcript uses the same conversation and step IDs and can fill gaps.
        var records: [String: UsageRecord] = [:]
        for record in result.records where record.isValid && (record.tokens.resolvedTotal ?? 0) > 0 {
            if let existing = records[record.id] {
                let model = existing.model ?? record.model
                records[record.id] = UsageRecord(
                    provider: existing.provider, conversationID: existing.conversationID, eventID: existing.eventID,
                    model: model, timestamp: existing.timestamp ?? record.timestamp,
                    tokens: existing.tokens, title: existing.title ?? record.title, project: existing.project ?? record.project,
                    modelVendor: existing.modelVendor ?? vendor(for: model)
                )
            } else {
                records[record.id] = record
            }
        }
        let summaries = records.isEmpty ? [:] : conversationSummaries(roots)
        result.records = records.values.map { record in
            guard let summary = summaries[record.conversationID] else { return record }
            return UsageRecord(
                provider: record.provider, conversationID: record.conversationID, eventID: record.eventID,
                model: record.model, timestamp: record.timestamp, tokens: record.tokens,
                title: summary.title ?? record.title, project: record.project ?? summary.project,
                modelVendor: record.modelVendor, parentConversationID: summary.parent,
                parentTitle: summary.parent.flatMap { summaries[$0]?.title }
            )
        }.sorted(by: UsageRecord.isNewer)
        result.note = "Reads Antigravity app, CLI, IDE, Insiders, and T3 Code conversation databases and transcripts. Legacy encrypted .pb files without a transcript do not expose token counts."
        return result
    }

    private static func t3Roots(_ context: ScanContext) -> [URL] {
        let parent = context.directory(".t3", environment: "TOKENTRACKER_T3_HOME")
            .appending(path: "userdata/providers/antigravity", directoryHint: .isDirectory)
        let profiles = (try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )) ?? []
        return profiles.compactMap { profile in
            let root = profile.appending(path: "antigravity-acp", directoryHint: .isDirectory)
            return (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ? root : nil
        }.sorted { $0.path < $1.path }
    }

    private struct ConversationSummary {
        var title: String?
        var project: String?
        var parent: String?
    }

    private static func conversationSummaries(_ roots: [URL]) -> [String: ConversationSummary] {
        var summaries: [String: ConversationSummary] = [:]
        let candidateKeys = ["title", "workspace_uris", "parent_conversation_id"]
        for root in roots {
            let url = root.appendingPathComponent("conversation_summaries.db")
            guard FileManager.default.fileExists(atPath: url.path), let db = try? UsageSourceDatabase(url) else { continue }
            var columns: Set<String> = []
            try? db.rows("PRAGMA table_info(conversation_summaries)") { row in
                if let name = row.text(1) { columns.insert(name) }
            }
            if columns.contains("conversation_id") {
                let fields = candidateKeys.map { columns.contains($0) ? $0 : "NULL" }.joined(separator: ", ")
                try? db.rows("SELECT conversation_id, \(fields) FROM conversation_summaries") { row in
                    guard let id = row.text(0) else { return }
                    var summary = summaries[id] ?? ConversationSummary()
                    summary.title = summary.title ?? row.text(1)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    summary.project = summary.project ?? workspacePath(row.text(2))
                    if let parent = row.text(3), parent != id { summary.parent = summary.parent ?? parent }
                    summaries[id] = summary
                }
            }
            try? db.rows("SELECT conversation_id, parent_id FROM conversation_parents") { row in
                guard let id = row.text(0), let parent = row.text(1), parent != id else { return }
                if summaries[id]?.parent == nil { summaries[id, default: ConversationSummary()].parent = parent }
            }
        }
        return summaries
    }

    private static func workspacePath(_ encoded: String?) -> String? {
        guard let encoded, let references = try? JSONDecoder().decode([String].self, from: Data(encoded.utf8)) else { return nil }
        return references.lazy.compactMap { reference -> String? in
            guard let url = URL(string: reference), url.isFileURL else { return nil }
            return url.path.nilIfEmpty
        }.first
    }

    private static func transcriptFiles(_ root: URL) -> [URL] {
        let brain = root.appendingPathComponent("brain", isDirectory: true).resolvingSymlinksInPath()
        let manager = FileManager.default
        let conversations = (try? manager.contentsOfDirectory(
            at: brain, includingPropertiesForKeys: [], options: [.skipsHiddenFiles]
        )) ?? []
        return conversations.flatMap { conversation in
            let logs = conversation.appendingPathComponent(".system_generated/logs", isDirectory: true)
            return ["transcript.jsonl", "transcript_full.jsonl"].compactMap { name in
                let url = logs.appendingPathComponent(name)
                return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true ? url : nil
            }
        }
    }

    private static func readTranscript(_ url: URL) throws -> [UsageRecord] {
        let conversation = url.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().lastPathComponent
        var records: [UsageRecord] = []
        try JSONLines.read(url) { line in
            guard line["type"] as? String == "PLANNER_RESPONSE",
                  let index = JSONFields.integer(line["step_index"]), index >= 0,
                  let uncached = JSONFields.integer(line["input_tokens"]), uncached >= 0,
                  let output = JSONFields.integer(line["output_tokens"]), output >= 0
            else { return }
            let cache = JSONFields.integer(line["cache_read_tokens"])
            // Transcript input excludes cached tokens. Its output already includes reasoning.
            guard cache.map({ $0 >= 0 }) != false, let input = added(uncached, cache) else { return }
            let model = transcriptModel(line["model"] as? String)
            records.append(UsageRecord(
                provider: .antigravity, conversationID: conversation, eventID: String(index),
                model: model, timestamp: JSONFields.date(line["created_at"]),
                tokens: TokenCounts(
                    input: input, output: output, total: adding(input, output), cachedInput: cache,
                    reasoning: JSONFields.integer(line["reasoning_tokens"] ?? line["thinking_tokens"])
                ),
                modelVendor: vendor(for: model)
            ))
        }
        return records
    }

    private static func transcriptModel(_ value: String?) -> String? {
        guard let name = value?.nilIfEmpty, !name.hasPrefix("MODEL_PLACEHOLDER_"),
              !name.allSatisfy({ $0.isNumber || $0 == "M" || $0 == "m" }) else { return nil }
        if name.hasPrefix("gemini-"), let effort = name.split(separator: "-").last,
           ["minimal", "low", "medium", "high", "xhigh", "max"].contains(effort) {
            return String(name.dropLast(effort.count + 1))
        }
        return name
    }

    private static func readConversation(_ url: URL) throws -> [UsageRecord] {
        let db = try UsageSourceDatabase(url)
        try db.rows("BEGIN") { _ in }

        var conversation = url.deletingPathExtension().lastPathComponent
        try db.rows("SELECT cascade_id FROM trajectory_meta LIMIT 1") { row in
            conversation = row.text(0) ?? conversation
        }

        let tables = try db.tables()
        var generations: [Generation] = []
        if tables.contains("gen_metadata") {
            try db.rows("SELECT data FROM gen_metadata WHERE data IS NOT NULL ORDER BY idx") { row in
                if let data = row.blob(0), let generation = Generation(data) {
                    generations.append(generation)
                }
            }
        }

        var namesByEnum: [Int64: Set<String>] = [:]
        var namesByStep: [Int64: Set<String>] = [:]
        for generation in generations {
            guard let model = generation.model else { continue }
            if let modelEnum = generation.modelEnum {
                namesByEnum[modelEnum, default: []].insert(model)
                if modelEnum < 1000 { namesByEnum[modelEnum + 1000, default: []].insert(model) }
            }
        }
        for generation in generations {
            guard let precedingStep = generation.precedingStep, precedingStep < Int64.max,
                  let model = generation.model ?? generation.modelEnum.flatMap({ unique(namesByEnum[$0]) })
            else { continue }
            namesByStep[precedingStep + 1, default: []].insert(model)
        }

        var project: String?
        if tables.contains("trajectory_metadata_blob") {
            try db.rows("SELECT data FROM trajectory_metadata_blob WHERE id = 'main' LIMIT 1") { row in
                guard let data = row.blob(0),
                      let workspace = UsageProto(data)?.message(1)?.text(1),
                      let uri = URL(string: workspace), uri.isFileURL else { return }
                project = uri.path
            }
        }

        var records: [UsageRecord] = []
        try db.rows("SELECT idx, metadata FROM steps WHERE metadata IS NOT NULL ORDER BY idx") { row in
            guard let step = row.integer(0), let blob = row.blob(1),
                  let metadata = UsageProto(blob), let usage = metadata.message(9) else { return }
            let uncached = usage.integer(2)
            let output = usage.integer(3)
            let cached = usage.integer(5)
            let reasoning = usage.integer(9)
            guard uncached != nil || output != nil || cached != nil || reasoning != nil else { return }

            // AGY's stored prompt counter excludes cache hits. Its output already includes reasoning.
            let input = added(uncached, cached)
            let resolvedOutput = output ?? added(usage.integer(10), reasoning)
            let total = added(input, resolvedOutput)
            let modelEnum = usage.integer(1)
            let exactName = unique(namesByStep[step])
            let enumName = modelEnum.flatMap { unique(namesByEnum[$0]) }
            let model: String?
            if let exactName, let enumName, exactName != enumName {
                model = nil
            } else {
                model = exactName ?? enumName
            }
            let timestamp = [1, 6, 7, 8, 32].lazy.compactMap { metadata.message($0)?.date }.first
            records.append(UsageRecord(
                provider: .antigravity, conversationID: conversation, eventID: String(step),
                model: model, timestamp: timestamp,
                tokens: TokenCounts(input: input ?? 0, output: resolvedOutput ?? 0, total: total,
                                    cachedInput: cached ?? 0, reasoning: reasoning ?? 0),
                project: project, modelVendor: vendor(for: model)
            ))
        }
        return records
    }

    private static func unique(_ names: Set<String>?) -> String? {
        guard let names, names.count == 1 else { return nil }
        return names.first
    }

    private static func vendor(for model: String?) -> String? {
        guard let model = model?.lowercased() else { return nil }
        if model.hasPrefix("gemini-") { return "google" }
        if model.hasPrefix("claude-") { return "anthropic" }
        if model.hasPrefix("gpt-") { return "openai" }
        return nil
    }

    private struct Generation {
        let model: String?
        var modelEnum: Int64?
        var precedingStep: Int64?

        init?(_ data: Data) {
            guard let metadata = UsageProto(data)?.message(1) else { return nil }
            let rawName = metadata.text(19)
            if let rawName, !rawName.hasPrefix("MODEL_PLACEHOLDER_"), Int64(rawName) == nil,
               !rawName.allSatisfy({ $0.isNumber || $0 == "M" || $0 == "m" }) {
                model = rawName
            } else {
                model = nil
            }
            for field in metadata.messages(20) {
                switch field.text(1) {
                case "last_step_index":
                    precedingStep = field.text(2).flatMap(Int64.init)
                case "model_enum":
                    let value = field.text(2)?.replacingOccurrences(of: "MODEL_PLACEHOLDER_", with: "")
                    modelEnum = value.flatMap { Int64($0.drop(while: { $0 == "M" || $0 == "m" })) }
                default:
                    break
                }
            }
        }
    }
}

enum ZcodeAdapter {
    static func scan(_ context: ScanContext) -> SourceScan {
        let database = context.directory(".zcode/cli/db/db.sqlite", environment: "ZCODE_SESSION_DB_PATH")
        let databases = FileManager.default.fileExists(atPath: database.path) ? [database] : []
        var result = context.collectScans(databases, sqlite: true, transcriptFormat: "zcode-native") {
            SourceScan(records: try readDatabase($0))
        }
        let storedSessions = Set(result.records.map(\.conversationID))

        let rollouts = context.files(in: context.directory(".zcode/cli/rollout")) { file in
            file.lastPathComponent.hasPrefix("model-io-") && file.pathExtension == "jsonl"
        }
        var historical = context.collectScans(rollouts, transcriptFormat: "zcode") {
            SourceScan(records: try readRollout($0))
        }
        // SQLite and rollouts describe the same requests. Use the database wherever it has session usage.
        historical.records.removeAll { storedSessions.contains($0.conversationID) }
        result.merge(historical)
        result.note = "Reads the local usage database and falls back to retained request logs for conversations without database usage."
        return result
    }

    private static func readDatabase(_ url: URL) throws -> [UsageRecord] {
        let db = try UsageSourceDatabase(url)
        let tables = try db.tables()
        let metadata = tables.contains("session") ? "s.title, s.directory" : "NULL, NULL"
        let join = tables.contains("session") ? "LEFT JOIN session AS s ON s.id = u.session_id" : ""
        var records: [UsageRecord] = []
        try db.rows("""
            SELECT u.id, u.session_id, u.model_id, u.started_at, u.provider_id,
                   u.input_tokens, u.output_tokens, u.cache_read_input_tokens, u.cache_creation_input_tokens,
                   u.reasoning_tokens, u.provider_total_tokens, u.computed_total_tokens, \(metadata)
            FROM model_usage AS u \(join)
            WHERE u.status != 'running' AND (
                u.input_tokens > 0 OR u.output_tokens > 0 OR u.cache_read_input_tokens > 0 OR
                u.cache_creation_input_tokens > 0 OR u.reasoning_tokens > 0 OR u.provider_total_tokens IS NOT NULL
            )
            ORDER BY u.started_at, u.id
            """) { row in
            guard let event = row.text(0), let session = row.text(1) else { return }
            records.append(UsageRecord(
                provider: .zcode, conversationID: session, eventID: event,
                model: row.text(2), timestamp: row.integer(3).map { Date(timeIntervalSince1970: Double($0) / 1_000) },
                tokens: counts(input: row.integer(5), output: row.integer(6), cached: row.integer(7),
                               cacheWrite: row.integer(8), reasoning: row.integer(9),
                               total: row.integer(10) ?? row.integer(11)),
                title: row.text(12), project: row.text(13), modelVendor: vendor(row.text(4))
            ))
        }
        return records
    }

    private static func readRollout(_ url: URL) throws -> [UsageRecord] {
        var records: [UsageRecord] = []
        let fallbackSession = String(url.deletingPathExtension().lastPathComponent.dropFirst("model-io-".count))
        try JSONLines.read(url) { raw in
            let session = (raw["sessionId"] as? String) ?? fallbackSession
            guard raw["type"] as? String == "model_io", !session.isEmpty,
                  let request = raw["requestId"] as? String, !request.isEmpty,
                  let response = raw["response"] as? JSONObject,
                  let usage = response["usage"] as? JSONObject else { return }
            let input = JSONFields.integer(usage["inputTokens"])
            let output = JSONFields.integer(usage["outputTokens"])
            let total = JSONFields.integer(usage["totalTokens"])
            let cached = JSONFields.integer(usage["cacheReadTokens"])
            let cacheWrite = JSONFields.integer(usage["cacheWriteTokens"])
            let reasoning = JSONFields.integer(usage["reasoningTokens"])
            guard [input, output, total, cached, cacheWrite, reasoning].contains(where: { $0 != nil })
            else { return }
            let model = raw["model"] as? JSONObject
            let attempt = JSONFields.integer(raw["attempt"]) ?? 0
            records.append(UsageRecord(
                provider: .zcode, conversationID: session, eventID: "\(request):\(attempt)",
                model: (model?["modelId"] as? String) ?? (response["modelId"] as? String),
                timestamp: JSONFields.date(raw["startedAt"]) ?? JSONFields.date(raw["completedAt"]),
                tokens: counts(input: input, output: output, cached: cached, cacheWrite: cacheWrite,
                               reasoning: reasoning, total: total),
                modelVendor: vendor(model?["providerId"] as? String)
            ))
        }
        return records
    }

    private static func counts(input: Int64?, output: Int64?, cached: Int64?, cacheWrite: Int64?,
                               reasoning: Int64?, total: Int64?) -> TokenCounts {
        let cache = added(cached, cacheWrite)
        var inclusiveInput = input ?? cache

        // Current ZCode normalizes input to include cache components. Older stores can be checked
        // against the provider total to identify the rows whose input excludes the cache.
        if let input, let cache, cache > 0, let withCache = added(input, cache) {
            if input < cache || (output.flatMap { added(withCache, $0) } == total && total != nil) {
                inclusiveInput = withCache
            }
        }
        return TokenCounts(input: inclusiveInput, output: output, total: total,
                           cachedInput: cached, cacheWrite: cacheWrite, reasoning: reasoning)
    }

    private static func vendor(_ provider: String?) -> String? {
        guard let provider else { return nil }
        let lower = provider.lowercased()
        if lower == "zai" || lower.hasPrefix("zai-") || lower.hasPrefix("account:zai-") ||
            lower == "zhipu" || lower == "bigmodel" || lower.hasPrefix("account:bigmodel-") {
            return "zai"
        }
        return provider
    }
}

private func added(_ left: Int64?, _ right: Int64?) -> Int64? {
    guard left != nil || right != nil else { return nil }
    let (result, overflow) = (left ?? 0).addingReportingOverflow(right ?? 0)
    return overflow ? nil : result
}

final class UsageSourceDatabase {
    private let connection: OpaquePointer

    init(_ url: URL) throws {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let connection else {
            if let connection { sqlite3_close(connection) }
            throw ReadError.open
        }
        self.connection = connection
        sqlite3_busy_timeout(connection, 500)
    }

    deinit { sqlite3_close(connection) }

    func rows(_ sql: String, _ visit: (Row) -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw ReadError.query }
        defer { sqlite3_finalize(statement) }

        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            visit(Row(statement: statement))
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw ReadError.query }
    }

    func tables() throws -> Set<String> {
        var names: Set<String> = []
        try rows("SELECT name FROM sqlite_master WHERE type = 'table'") { row in
            if let name = row.text(0) { names.insert(name) }
        }
        return names
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func text(_ column: Int32) -> String? {
            guard let value = sqlite3_column_text(statement, column) else { return nil }
            let bytes = UnsafeBufferPointer(start: value, count: Int(sqlite3_column_bytes(statement, column)))
            guard let text = String(bytes: bytes, encoding: .utf8), !text.isEmpty else { return nil }
            return text
        }

        func integer(_ column: Int32) -> Int64? {
            guard sqlite3_column_type(statement, column) == SQLITE_INTEGER else { return nil }
            let value = sqlite3_column_int64(statement, column)
            return value >= 0 ? value : nil
        }

        func blob(_ column: Int32) -> Data? {
            guard sqlite3_column_type(statement, column) == SQLITE_BLOB,
                  let value = sqlite3_column_blob(statement, column) else { return nil }
            return Data(bytes: value, count: Int(sqlite3_column_bytes(statement, column)))
        }
    }

    private enum ReadError: Error {
        case open
        case query
    }
}

// Minimal decoding of the protobuf wire fields in AGY's local metadata.
private struct UsageProto {
    private var scalars: [UInt64: UInt64] = [:]
    private var blobs: [UInt64: [Data]] = [:]

    init?(_ data: Data) {
        var cursor = data.startIndex
        while cursor < data.endIndex {
            guard let tag = Self.readVarint(data, from: &cursor), tag >> 3 > 0 else { return nil }
            let number = tag >> 3
            let length: Int
            switch tag & 7 {
            case 0:
                guard let value = Self.readVarint(data, from: &cursor) else { return nil }
                scalars[number] = value
                continue
            case 1:
                length = 8
            case 2:
                guard let count = Self.readVarint(data, from: &cursor),
                      let validLength = Int(exactly: count) else { return nil }
                length = validLength
            case 5:
                length = 4
            default:
                return nil
            }
            guard length <= data.endIndex - cursor else { return nil }
            let end = cursor + length
            if tag & 7 == 2 { blobs[number, default: []].append(data[cursor..<end]) }
            cursor = end
        }
    }

    func integer(_ field: UInt64) -> Int64? { scalars[field].flatMap(Int64.init(exactly:)) }

    func message(_ field: UInt64) -> Self? { blobs[field]?.last.flatMap(Self.init) }

    func messages(_ field: UInt64) -> [Self] { (blobs[field] ?? []).compactMap(Self.init) }

    func text(_ field: UInt64) -> String? {
        guard let data = blobs[field]?.last, !data.isEmpty else { return nil }
        return String(data: data, encoding: .utf8)
    }

    var date: Date? {
        guard let seconds = integer(1), seconds > 0, seconds <= 253_402_300_799 else { return nil }
        let nanos = integer(2) ?? 0
        guard nanos < 1_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1_000_000_000)
    }

    private static func readVarint(_ data: Data, from cursor: inout Data.Index) -> UInt64? {
        var value: UInt64 = 0
        for shift in stride(from: 0, through: 63, by: 7) {
            guard cursor < data.endIndex else { return nil }
            let byte = data[cursor]
            cursor += 1
            guard shift < 63 || byte < 2 else { return nil }
            value |= UInt64(byte & 127) << shift
            if byte & 128 == 0 { return value }
        }
        return nil
    }
}
