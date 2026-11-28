import Foundation

private let captureRoot = "Library/Application Support/CLI Token Usage/Captures"

public enum GrokAdapter {
    static func scan(_ context: ScanContext) -> SourceScan {
        let root = context.directory(".grok", environment: "GROK_HOME")
            .appending(path: "sessions", directoryHint: .isDirectory)
        let files = context.files(in: root) {
            $0.pathComponents.count == root.pathComponents.count + 3
                && ["usage.json", "updates.jsonl"].contains($0.lastPathComponent)
        }
        let ledgers = context.collect(files.filter { $0.lastPathComponent == "usage.json" }, parse: parseNative)
        let updates = context.collect(files.filter { $0.lastPathComponent == "updates.jsonl" }, parse: parseNative)
        var result = ledgers
        result.merge(preferLocalHistory(ledgers, over: updates))

        let captures = context.files(in: context.directory("\(captureRoot)/Grok"), matching: isCaptureFile)
        result.merge(preferLocalHistory(result, over: context.collect(captures, parse: parseCapture)))
        result.note = "Reads Grok Build's saved usage and completed session turns. Some older versions did not save model usage."
        return result
    }

    private static func preferLocalHistory(_ primary: SourceScan, over fallback: SourceScan) -> SourceScan {
        let recordedSessions = Set(primary.records.map(\.conversationID))
        var remaining = fallback
        remaining.records.removeAll { recordedSessions.contains($0.conversationID) }
        return remaining
    }

    private struct SessionMetadata {
        let id: String
        let title: String?
        let project: String?
        var forkedAt: Date? = nil

        func owns(_ timestamp: Date?) -> Bool {
            guard let forkedAt, let timestamp else { return true }
            return timestamp >= forkedAt
        }
    }

    private static func parseNative(_ url: URL) throws -> [UsageRecord] {
        let directory = url.deletingLastPathComponent()
        let group = directory.deletingLastPathComponent()
        let summaryURL = directory.appending(path: "summary.json")
        let summary = (try? JSONFields.object(Data(contentsOf: summaryURL))) ?? [:]
        let project = (summary["info"] as? JSONObject)?["cwd"] as? String
            ?? summary["cwd"] as? String
            ?? (try? String(contentsOf: group.appending(path: ".cwd"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? group.lastPathComponent.removingPercentEncoding
        let metadata = SessionMetadata(
            id: directory.lastPathComponent,
            title: summary["session_summary"] as? String,
            project: project,
            forkedAt: JSONFields.date(summary["forked_at"])
        )
        if url.lastPathComponent == "usage.json" {
            return parseLedger(try JSONFields.object(Data(contentsOf: url)), metadata: metadata)
        }

        var rows: [UsageRecord] = []
        var turn = 0
        try JSONLines.read(url) { line in
            let params = line["params"] as? JSONObject
            let update = (params?["update"] as? JSONObject) ?? line
            guard update["sessionUpdate"] as? String == "turn_completed",
                  let usage = update["usage"] as? JSONObject else { return }
            turn += 1
            let meta = params?["_meta"] as? JSONObject
            let eventID = (update["prompt_id"] as? String)?.nilIfEmpty
                ?? meta?["eventId"] as? String ?? "completed-\(turn)"
            // A replayed update can name the source session of the copied turn.
            let timestamp = JSONFields.date(meta?["agentTimestampMs"] ?? line["timestamp"])
            let eventSession = (params?["sessionId"] as? String) ?? metadata.id
            guard eventSession == metadata.id, metadata.owns(timestamp) else { return }
            rows += usageRecords(
                usage, session: metadata, eventID: "native-update:\(eventID)",
                timestamp: timestamp, inputIncludesCache: true
            )
        }
        return rows
    }

    private static func parseLedger(_ report: JSONObject, metadata: SessionMetadata?) -> [UsageRecord] {
        guard let id = (report["sessionId"] as? String)?.nilIfEmpty ?? metadata?.id,
              let turns = report["turns"] as? [JSONObject] else { return [] }
        let session = SessionMetadata(id: id, title: metadata?.title, project: metadata?.project, forkedAt: metadata?.forkedAt)
        return turns.flatMap { turn -> [UsageRecord] in
            let timestamp = JSONFields.date(turn["endedAt"])
            guard let number = JSONFields.integer(turn["turnNumber"]), number > 0,
                  session.owns(timestamp) else { return [] }
            return usageRecords(
                turn, session: session, eventID: "native-turn:\(number)",
                timestamp: timestamp, inputIncludesCache: true
            )
        }
    }

    public static func parseCapture(_ url: URL) throws -> [UsageRecord] {
        if url.lastPathComponent == "usage.json",
           FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appending(path: "summary.json").path) {
            return try parseNative(url)
        }
        var rows: [UsageRecord] = []
        var projects: [String: String] = [:]
        let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try readCapture(url) { line in
            if line["turns"] is [JSONObject], line["sessionId"] is String {
                rows += parseLedger(line, metadata: nil)
                return
            }
            guard let id = sessionID(line) else { return }
            let kind = line["type"] as? String
            if kind == "system", line["subtype"] as? String == "init" {
                projects[id] = line["cwd"] as? String
                return
            }
            // One result per turn, even when the stream also exposes per-response usage.
            guard (kind == "end" || kind == "result" || kind == "error" || kind == nil),
                  let usage = line["usage"] as? JSONObject else { return }
            let session = SessionMetadata(id: id, title: nil, project: projects[id])
            let eventID = requestID(line) ?? "\(url.lastPathComponent)-\(rows.count)"
            rows += usageRecords(
                usage, models: line["modelUsage"] as? JSONObject, session: session, eventID: "headless:\(eventID)",
                timestamp: JSONFields.date(line["timestamp"]) ?? date,
                inputIncludesCache: false, fallbackModel: line["model"] as? String
            )
        }
        return rows
    }

    private static func usageRecords(
        _ usage: JSONObject, models: JSONObject? = nil, session: SessionMetadata,
        eventID: String, timestamp: Date?, inputIncludesCache: Bool, fallbackModel: String? = nil
    ) -> [UsageRecord] {
        func record(_ model: String?, _ tokens: TokenCounts, qualifier: String) -> UsageRecord {
            let model = reportedModel(model)
            return UsageRecord(
                provider: .grok, conversationID: session.id,
                eventID: "\(eventID):\(qualifier)", model: model, timestamp: timestamp,
                tokens: tokens, title: session.title, project: session.project
            )
        }

        let breakdown = models ?? usage["modelUsage"] as? JSONObject ?? [:]
        let rows = breakdown.keys.sorted().compactMap { model -> UsageRecord? in
            guard let data = breakdown[model] as? JSONObject,
                  let tokens = tokenCounts(data, inputIncludesCache: inputIncludesCache) else { return nil }
            return record(model, tokens, qualifier: "model:\(model)")
        }
        guard let aggregate = tokenCounts(usage, inputIncludesCache: inputIncludesCache) else { return rows }
        if rows.isEmpty {
            // The file's primary model is selected by call count and can represent only part of the turn.
            return [record(fallbackModel, aggregate, qualifier: "total")]
        }

        func remainder(_ field: KeyPath<TokenCounts, Int64?>) -> Int64? {
            guard let total = aggregate[keyPath: field],
                  let known = rows.reduce(Int64?.some(0), { adding($0, $1.tokens[keyPath: field]) }),
                  total >= known else { return nil }
            return total - known
        }

        // Preserve the measured total when xAI reports a partial model breakdown.
        guard let total = remainder(\.resolvedTotal), total > 0 else { return rows }
        let unassigned = TokenCounts(
            input: remainder(\.input), output: remainder(\.output), total: total,
            cachedInput: remainder(\.cachedInput), cacheWrite: remainder(\.cacheWrite), reasoning: remainder(\.reasoning)
        )
        return rows + [record(nil, unassigned.isValid ? unassigned : TokenCounts(total: total), qualifier: "unassigned")]
    }
}

public enum CursorAdapter {
    static func scan(_ context: ScanContext) -> SourceScan {
        let defaultHome = context.directory(".cursor")
        let configuredHome = context.directory(".cursor", environment: "CURSOR_CONFIG_DIR")
        let homes = configuredHome.standardizedFileURL == defaultHome.standardizedFileURL
            ? [defaultHome] : [configuredHome, defaultHome]
        let native = homes.flatMap { home in
            let root = home.appending(path: "projects")
            return context.files(in: root) { url in
                let components = url.pathComponents.dropFirst(root.pathComponents.count)
                guard components.count >= 3 else { return false }
                let category = components[components.index(after: components.startIndex)]
                return (category == "agent-tools" && components.count == 3 && url.pathExtension == "txt")
                    || (category == "agent-transcripts" && url.pathExtension == "jsonl")
            }
        }
        let captures = context.files(in: context.directory("\(captureRoot)/Cursor"), matching: isCaptureFile)
        var result = context.collect(native + captures, parse: parseCapture)
        if !result.records.isEmpty {
            result.note = "Reads Cursor CLI structured results. Interactive history does not expose token counts. Auto-routed usage can lack a resolved model."
        } else if native.isEmpty && captures.isEmpty {
            result.note = "No Cursor usage files were found. Capture a headless CLI run or import a recorded file."
        } else {
            result.note = "Cursor files were found without recorded token counts. Capture a headless CLI run or import a recorded file."
        }
        return result
    }

    public static func parseCapture(_ url: URL) throws -> [UsageRecord] {
        struct Session {
            let model: String?
            let project: String?
            var hasSubagents = false
        }

        var sessions: [String: Session] = [:]
        var rows: [UsageRecord] = []
        let captureDate = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try readCapture(url) { line in
            if let resources = line["resourceLogs"] as? [JSONObject] {
                rows += CursorTelemetry.records(in: resources)
                return
            }
            guard let id = sessionID(line), let kind = line["type"] as? String else { return }
            if kind == "system", line["subtype"] as? String == "init" {
                sessions[id] = Session(model: line["model"] as? String, project: line["cwd"] as? String)
                return
            }
            if kind == "tool_call", let call = line["tool_call"] as? JSONObject,
               call.keys.contains(where: { $0.lowercased().contains("tasktoolcall") || $0.lowercased().contains("subagent") }) {
                sessions[id]?.hasSubagents = true
            }
            guard kind == "result", let usage = line["usage"] as? JSONObject,
                  let tokens = tokenCounts(usage, inputIncludesCache: false) else { return }
            let declaredModel = line["model"] as? String ?? usage["model"] as? String ?? sessions[id]?.model
            let model = sessions[id]?.hasSubagents == true ? nil : reportedModel(declaredModel)
            rows.append(UsageRecord(
                provider: .cursor, conversationID: id,
                eventID: requestID(line) ?? "\(url.lastPathComponent)-\(rows.count)", model: model,
                timestamp: JSONFields.date(line["timestamp_ms"] ?? line["timestamp"]) ?? captureDate,
                tokens: tokens, project: (line["cwd"] as? String) ?? sessions[id]?.project, source: "cli"
            ))
            sessions[id]?.hasSubagents = false
        }
        return rows
    }
}

private func readCapture(_ url: URL, visit: (JSONObject) throws -> Void) throws {
    if url.pathExtension.lowercased() == "json" {
        try visit(JSONFields.object(Data(contentsOf: url)))
    } else {
        var found = false
        try JSONLines.read(url) { row in
            found = true
            try visit(row)
        }
        // Stdin captures use an extensionless temporary file. A formatted JSON response can span lines.
        if !found, url.pathExtension.isEmpty,
           let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1_048_576,
           let row = try? JSONFields.object(Data(contentsOf: url)) {
            try visit(row)
        }
    }
}

private func isCaptureFile(_ url: URL) -> Bool {
    ["json", "jsonl", "ndjson"].contains(url.pathExtension.lowercased())
}

private func sessionID(_ line: JSONObject) -> String? {
    ((line["sessionId"] ?? line["session_id"]) as? String)?.nilIfEmpty
}

private func requestID(_ line: JSONObject) -> String? {
    ((line["requestId"] ?? line["request_id"]) as? String)?.nilIfEmpty
}

private func reportedModel(_ candidate: String?) -> String? {
    guard let name = candidate?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
          !["unknown", "auto", "auto balance", "auto-balance", "auto-fast", "auto-fastest"].contains(name.lowercased()) else { return nil }
    return name
}

private func tokenCounts(_ data: JSONObject, inputIncludesCache: Bool) -> TokenCounts? {
    let rawInput = JSONFields.integer(data["inputTokens"] ?? data["input_tokens"])
    let output = JSONFields.integer(data["outputTokens"] ?? data["output_tokens"])
    let total = JSONFields.integer(data["totalTokens"] ?? data["total_tokens"])
    let hit = JSONFields.integer(data["cachedReadTokens"] ?? data["cacheReadInputTokens"] ?? data["cacheReadTokens"] ?? data["cache_read_input_tokens"])
    let write = JSONFields.integer(data["cacheCreationTokens"] ?? data["cacheCreationInputTokens"] ?? data["cacheWriteTokens"] ?? data["cache_creation_input_tokens"])
    let reasoning = JSONFields.integer(data["reasoningTokens"] ?? data["reasoning_tokens"])
    let input = inputIncludesCache ? rawInput : adding(adding(rawInput, hit ?? 0), write ?? 0)
    let counts = TokenCounts(input: input, output: output, total: total, cachedInput: hit, cacheWrite: write, reasoning: reasoning)
    return counts.hasUsage && counts.isValid ? counts : nil
}
