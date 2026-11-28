import CryptoKit
import Foundation

public enum CursorHooks {
    static let eventPrefix = "cursor-hook:"
    static let usageNote = "Reads Cursor desktop turn totals from local hooks. Subagent usage and unresolved routed models may be unavailable."

    private static let managedArguments = " cursor-hooks record"
    private static let maximumPayloadBytes = 128 * 1024

    static func scan(_ context: ScanContext, cursorData: URL, localIDEIDs: Set<String>) -> SourceScan {
        let logs = context.files(in: cursorData.appending(path: "logs")) {
            $0.lastPathComponent.hasPrefix("cursor.hooks.workspaceId-") && $0.pathExtension == "log"
        }
        let captured = context.files(in: storage(home: context.home)) { $0.pathExtension == "json" }
        // The user hook configuration can also run in the CLI. The desktop index identifies its IDE captures.
        var result = context.collect(captured) { url in
            guard let object = try? JSONFields.object(Data(contentsOf: url)),
                  let date = JSONFields.date(object["timestamp"]),
                  let row = usage(in: object, timestamp: date) else { return [] }
            return [row]
        }
        result.records = result.records.filter { localIDEIDs.contains($0.conversationID) }
        result.merge(context.collect(logs, parse: parseLog))
        if !result.records.isEmpty { result.note = usageNote }
        return result
    }

    static func parseLog(_ url: URL) throws -> [UsageRecord] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var records: [UsageRecord] = []
        var timestamp: Date?
        var payload: String?
        var stop = false
        let text = String(decoding: data, as: UTF8.self)
        text.enumerateLines { line, _ in
            if line.hasPrefix("["), let end = line.firstIndex(of: "]"),
               let time = JSONFields.date(String(line[line.index(after: line.startIndex)..<end])) {
                timestamp = time
                payload = nil
                stop = false
            } else if let current = payload {
                if line == "}", let timestamp, let fields = try? JSONFields.object(Data((current + line).utf8)),
                   let record = usage(in: fields, timestamp: timestamp) {
                    records.append(record)
                }
                if line == "}" || current.utf8.count + line.utf8.count > maximumPayloadBytes {
                    payload = nil
                } else {
                    payload = current + line + "\n"
                }
            } else if line == "stop" {
                stop = true
            } else if line == "INPUT:", stop, timestamp != nil {
                payload = ""
                stop = false
            }
        }
        return records
    }

    private static func usage(in fields: JSONObject, timestamp: Date) -> UsageRecord? {
        guard (fields["hook_event_name"] as? String) == "stop",
              let conversation = identifier(fields["conversation_id"]), !conversation.hasPrefix("bc-"),
              let generation = identifier(fields["generation_id"]),
              let input = JSONFields.integer(fields["input_tokens"]),
              let output = JSONFields.integer(fields["output_tokens"]) else { return nil }
        // Desktop stop payloads report inclusive extended usage. Cache is a component of input.
        let tokens = TokenCounts(input: input, output: output,
                                 cachedInput: JSONFields.integer(fields["cache_read_tokens"]),
                                 cacheWrite: JSONFields.integer(fields["cache_write_tokens"]))
        guard tokens.isValid, let total = tokens.resolvedTotal, total > 0 else { return nil }
        let model = (identifier(fields["model_id"]) ?? identifier(fields["model"])).flatMap {
            let low = $0.lowercased()
            return ["default", "unknown", "auto", "router", "dynamic", "best", "pro", "thinking"].contains(low)
                || low.hasPrefix("auto-") ? nil : $0
        }
        return UsageRecord(provider: .cursor, conversationID: conversation, eventID: eventPrefix + generation,
                           model: model, timestamp: timestamp, tokens: tokens, source: "ide")
    }

    private static func identifier(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty, value.utf8.count <= 160,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                  || [45, 46, 47, 58, 95].contains($0) }) else { return nil }
        return value
    }

    private static func storage(home: URL) -> URL {
        home.appending(path: "Library/Application Support/CLI Token Usage/CursorHooks", directoryHint: .isDirectory)
    }

    public static func recordFromStandardInput() throws {
        var data = Data()
        while let chunk = try FileHandle.standardInput.read(upToCount: 4096), !chunk.isEmpty {
            data.append(chunk)
            if data.count > maximumPayloadBytes { return }
        }
        try record(data)
    }

    public static func record(_ data: Data, paths: AppPaths = AppPaths(), now: Date = Date()) throws {
        guard data.count <= maximumPayloadBytes, let fields = try? JSONFields.object(data),
              let row = usage(in: fields, timestamp: now) else { return }
        var kept: JSONObject = ["hook_event_name": "stop", "conversation_id": row.conversationID,
                                "generation_id": String(row.eventID.dropFirst(eventPrefix.count)), "timestamp": now.ISO8601Format()]
        kept["model_id"] = row.model
        kept["input_tokens"] = row.tokens.input
        kept["output_tokens"] = row.tokens.output
        kept["cache_read_tokens"] = row.tokens.cachedInput
        kept["cache_write_tokens"] = row.tokens.cacheWrite
        let directory = storage(home: paths.home)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let identity = SHA256.hash(data: Data((row.conversationID + "\0" + row.eventID).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let destination = directory.appending(path: identity + ".json")
        let saved = try JSONSerialization.data(withJSONObject: kept, options: [.sortedKeys])
        if let old = try? Data(contentsOf: destination), var previous = try? JSONFields.object(old) {
            previous["timestamp"] = kept["timestamp"]
            if try JSONSerialization.data(withJSONObject: previous, options: [.sortedKeys]) == saved { return }
        }
        try saved.write(to: destination, options: .atomic)
    }

    public static func isEnabled(paths: AppPaths = AppPaths()) throws -> Bool {
        let (_, _, _, entries) = try configuration(paths: paths)
        return entries.contains { ($0["command"] as? String) == command(paths: paths) }
    }

    public static func setEnabled(_ enabled: Bool, paths: AppPaths = AppPaths()) throws {
        let (url, previous, root, entries) = try configuration(paths: paths)
        let installation = command(paths: paths)
        let alreadyEnabled = entries.contains { ($0["command"] as? String) == installation }
        guard alreadyEnabled != enabled else { return }
        if enabled, !FileManager.default.isExecutableFile(atPath: paths.terminalExecutable.path) {
            throw UsageError.operation("Install the Terminal command before enabling Cursor desktop tracking.")
        }
        var document = root
        var hooks = document["hooks"] as? JSONObject ?? [:]
        let newEntries = enabled ? entries + [["command": installation]] : entries.filter { ($0["command"] as? String) != installation }
        hooks["stop"] = newEntries.isEmpty ? nil : newEntries
        document["hooks"] = hooks
        let current = try configuration(paths: paths).1
        guard current == previous else { throw UsageError.operation("Cursor hook settings changed. Try again.") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var output = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        output.append(10)
        try output.write(to: url, options: .atomic)
    }

    private static func command(paths: AppPaths) -> String {
        let executable = paths.terminalExecutable.path.replacingOccurrences(of: "'", with: "'\"'\"'")
        return "'" + executable + "'" + managedArguments
    }

    private static func configuration(paths: AppPaths) throws -> (URL, Data?, JSONObject, [JSONObject]) {
        let url = paths.home.appending(path: ".cursor/hooks.json")
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw UsageError.operation("Cursor hook settings must be a regular JSON file.")
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return (url, nil, ["version": 1], []) }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw UsageError.operation("Cursor hook settings must be a regular JSON file.")
        }
        let original = try Data(contentsOf: url)
        let root = try? JSONFields.object(original)
        guard let root, JSONFields.integer(root["version"]) == 1,
              root["hooks"] == nil || root["hooks"] is JSONObject else {
            throw UsageError.operation("Cursor hook settings must be a version 1 JSON file.")
        }
        let hooks = root["hooks"] as? JSONObject
        guard hooks?["stop"] == nil || hooks?["stop"] is [JSONObject] else {
            throw UsageError.operation("Cursor stop hooks must be a JSON array of hook objects.")
        }
        return (url, original, root, hooks?["stop"] as? [JSONObject] ?? [])
    }
}
