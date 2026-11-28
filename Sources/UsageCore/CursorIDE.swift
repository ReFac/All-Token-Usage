import Foundation
import SQLite3

enum CursorIDEAdapter {
    static func scan(_ context: ScanContext) -> (usage: SourceScan, inventory: [ConversationInventoryEntry]) {
        let home = context.directory("Library/Application Support/Cursor/User/globalStorage")
        let index = home.appending(path: "conversation-search.db")
        let state = home.appending(path: "state.vscdb")
        var result = SourceScan()

        func read(_ file: URL, query: String, visit: (OpaquePointer) -> Void) -> Bool {
            guard FileManager.default.fileExists(atPath: file.path) else { return false }
            result.files += 1
            var database: OpaquePointer?
            let opened = sqlite3_open_v2(file.path, &database, SQLITE_OPEN_READONLY, nil)
            defer { sqlite3_close(database) }
            guard opened == SQLITE_OK else { result.failures += 1; return false }
            sqlite3_busy_timeout(database, 200)
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK,
                  let statement else { result.failures += 1; return false }
            defer { sqlite3_finalize(statement) }
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                visit(statement)
                status = sqlite3_step(statement)
            }
            if status != SQLITE_DONE { result.failures += 1 }
            return status == SQLITE_DONE
        }

        var inventory: [String: ConversationInventoryEntry] = [:]
        let indexed = read(index, query: """
            SELECT id, title, updated_at FROM conversations
            WHERE source = 'local' AND id IS NOT NULL
            """) { row in
            guard let id = text(row, 0), !id.hasPrefix("bc-") else { return }
            inventory[id] = ConversationInventoryEntry(
                provider: .cursor, conversationID: id, title: text(row, 1), project: nil,
                timestamp: date(row, 2), source: "ide"
            )
        }

        // Use the IDE's composer metadata for its creation date and older desktop versions.
        // Conversation bodies, token-window gauges, and empty billing placeholders aren't persisted.
        _ = read(state, query: """
            SELECT substr(key, 14),
                json_extract(CAST(value AS TEXT), '$.name'),
                json_extract(CAST(value AS TEXT), '$.createdAt'),
                json_extract(CAST(value AS TEXT), '$.lastUpdatedAt'),
                COALESCE(
                    json_extract(CAST(value AS TEXT), '$.workspaceIdentifier.uri.fsPath'),
                    json_extract(CAST(value AS TEXT), '$.workspaceIdentifier.configPath.fsPath')
                ),
                json_extract(CAST(value AS TEXT), '$.isDraft'),
                json_type(CAST(value AS TEXT), '$.subagentInfo'),
                json_extract(CAST(value AS TEXT), '$.isBestOfNSubcomposer')
            FROM cursorDiskKV
            WHERE key >= 'composerData:' AND key < 'composerData;'
                AND json_valid(CAST(value AS TEXT))
            """) { row in
            guard let id = text(row, 0), !id.hasPrefix("bc-"), !indexed || inventory[id] != nil else { return }
            if !indexed, sqlite3_column_int(row, 5) != 0 || text(row, 6) == "object" || sqlite3_column_int(row, 7) != 0 { return }
            let summary = inventory[id]
            inventory[id] = ConversationInventoryEntry(
                provider: .cursor, conversationID: id, title: summary?.title ?? text(row, 1), project: text(row, 4),
                timestamp: date(row, 2) ?? summary?.timestamp ?? date(row, 3), source: "ide"
            )
        }
        if !inventory.isEmpty {
            result.note = "Cursor IDE conversation metadata is available. Token counts appear only when Cursor reports usage for the conversation."
        }
        return (result, inventory.values.sorted { $0.conversationID < $1.conversationID })
    }

    private static func text(_ row: OpaquePointer, _ column: Int32) -> String? {
        guard let value = sqlite3_column_text(row, column) else { return nil }
        return String(cString: value).nilIfEmpty
    }

    private static func date(_ row: OpaquePointer, _ column: Int32) -> Date? {
        guard sqlite3_column_type(row, column) != SQLITE_NULL else { return nil }
        let value = sqlite3_column_int64(row, column)
        return value > 0 ? JSONFields.date(value) : nil
    }
}
