import Foundation
import SQLite3

enum CursorIDEAdapter {
    private struct Composer {
        let title: String?
        let project: String?
        let created: Date?
        let updated: Date?
        let isSubagent: Bool
        let isDraft: Bool
        let isBestOfN: Bool
        let relatedParents: [String]
    }

    static func scan(_ context: ScanContext) -> (usage: SourceScan, inventory: [ConversationInventoryEntry]) {
        let data = context.directory("Library/Application Support/Cursor", environment: "CURSOR_USER_DATA_DIR")
        let home = data.appending(path: "User/globalStorage")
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

        // The conversation index includes primary chats. The IDE stores the subagent tree in composer metadata.
        // Conversation bodies, token-window gauges, and empty billing placeholders aren't persisted.
        var composers: [String: Composer] = [:]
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
                json_extract(CAST(value AS TEXT), '$.isBestOfNSubcomposer'),
                json_extract(CAST(value AS TEXT), '$.subagentInfo.parentComposerId'),
                json_extract(CAST(value AS TEXT), '$.subagentInfo.rootParentConversationId')
            FROM cursorDiskKV
            WHERE key >= 'composerData:' AND key < 'composerData;'
                AND json_valid(CAST(value AS TEXT))
            """) { row in
            guard let id = text(row, 0), !id.hasPrefix("bc-") else { return }
            let parents = [Int32(8), Int32(9)].compactMap { column in
                sqlite3_column_type(row, column) == SQLITE_TEXT ? text(row, column) : nil
            }.filter { $0 != id && !$0.hasPrefix("bc-") }
            composers[id] = Composer(title: text(row, 1), project: text(row, 4), created: date(row, 2), updated: date(row, 3),
                                     isSubagent: text(row, 6) == "object", isDraft: sqlite3_column_int(row, 5) != 0,
                                     isBestOfN: sqlite3_column_int(row, 7) != 0, relatedParents: parents)
        }

        var known = Set(inventory.keys)
        var childrenByParent: [String: [String]] = [:]
        for (id, composer) in composers where !composer.isDraft && !composer.isBestOfN {
            if !indexed && !composer.isSubagent { known.insert(id) }
            for parent in composer.relatedParents { childrenByParent[parent, default: []].append(id) }
        }
        var pending = Array(known)
        while let parent = pending.popLast() {
            for child in childrenByParent[parent] ?? [] where known.insert(child).inserted { pending.append(child) }
        }
        for id in known {
            guard let composer = composers[id] else { continue }
            let summary = inventory[id]
            let lastActive = [summary?.timestamp, composer.updated].compactMap { $0 }.max() ?? composer.created
            inventory[id] = ConversationInventoryEntry(
                provider: .cursor, conversationID: id, title: summary?.title ?? composer.title, project: composer.project,
                timestamp: lastActive, source: "ide", parentConversationID: composer.relatedParents.first(where: known.contains)
            )
        }
        var hooks = CursorHooks.scan(context, cursorData: data, localIDEIDs: known)
        hooks.records = hooks.records.map { row in
            guard let parent = inventory[row.conversationID]?.parentConversationID else { return row }
            return row.withMetadata(parentID: parent)
        }
        if !inventory.isEmpty, hooks.records.isEmpty {
            result.note = "Cursor IDE conversation metadata is available. Token counts appear only when Cursor reports usage for the conversation."
        }
        result.merge(hooks)
        return (result, inventory.values.sorted { $0.conversationID < $1.conversationID })
    }

    private static func text(_ row: OpaquePointer, _ column: Int32) -> String? {
        guard let value = sqlite3_column_text(row, column) else { return nil }
        return String(cString: value).nilIfEmpty
    }

    private static func date(_ row: OpaquePointer, _ column: Int32) -> Date? {
        let value: Double
        if sqlite3_column_type(row, column) == SQLITE_TEXT, let raw = text(row, column) {
            if let timestamp = JSONFields.date(raw) { return timestamp }
            guard let numeric = Double(raw) else { return nil }
            value = numeric
        } else {
            value = sqlite3_column_double(row, column)
        }
        return value > 0 ? JSONFields.date(value) : nil
    }
}
