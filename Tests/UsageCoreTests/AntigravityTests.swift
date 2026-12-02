import Foundation
import SQLite3
import Testing
@testable import UsageCore

@Test func antigravityReadsIDETranscriptsWhenNoDatabaseExists() throws {
    try withAntigravityHome { root in
        try writeAntigravityTranscript("""
            {"type":"USER_INPUT","step_index":2,"input_tokens":999,"output_tokens":999}
            {"type":"PLANNER_RESPONSE","step_index":3,"model":"gemini-4-hydrogen-high","created_at":"2026-11-28T08:00:00Z","input_tokens":10,"cache_read_tokens":5,"output_tokens":4}
            {"type":"PLANNER_RESPONSE","step_index":4,"model":"claude-test","created_at":"2026-11-28T08:00:01Z","input_tokens":8,"cache_read_tokens":0,"output_tokens":7,"thinking_tokens":2}
            """, at: root, surface: "antigravity-ide")
        let result = try fixtureScan(.antigravity, ScanContext(home: root, environment: [:]))
        #expect(result.failures == 0)
        #expect(result.files == 1)
        #expect(result.records.count == 2)
        let first = try #require(result.records.first { $0.eventID == "3" })
        #expect(first.conversationID == "sample-conversation")
        #expect(first.model == "gemini-4-hydrogen")
        #expect(first.timestamp?.ISO8601Format() == "2026-11-28T08:00:00Z")
        #expect(first.tokens == TokenCounts(input: 15, output: 4, total: 19, cachedInput: 5))
        let second = try #require(result.records.first { $0.eventID == "4" })
        #expect(second.model == "claude-test")
        #expect(second.tokens.reasoning == 2)
    }
}

@Test func antigravityKeepsSQLiteCountsAndFillsMissingStepMetadataFromTranscript() throws {
    try withAntigravityHome { root in
        let url = root.appending(path: ".gemini/antigravity-cli/conversations/sample-conversation.db")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var connection: OpaquePointer?
        #expect(sqlite3_open(url.path, &connection) == SQLITE_OK)
        defer { sqlite3_close(connection) }
        // Metadata field 9 stores usage: uncached 8, output 3, cached 2, reasoning 1.
        let sql = """
            CREATE TABLE trajectory_meta (cascade_id TEXT);
            CREATE TABLE steps (idx INTEGER, metadata BLOB);
            INSERT INTO trajectory_meta VALUES ('sample-conversation');
            INSERT INTO steps VALUES (3, X'4A081008180328024801');
            """
        #expect(sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK)
        let transcript = """
            {"type":"PLANNER_RESPONSE","step_index":3,"model":"gemini-4-hydrogen-high","created_at":"2026-11-28T08:00:00Z","input_tokens":9,"cache_read_tokens":2,"output_tokens":3}
            """
        try writeAntigravityTranscript(transcript, at: root, surface: "antigravity")
        try writeAntigravityTranscript(transcript, at: root, surface: "antigravity", name: "transcript_full.jsonl")

        let result = try fixtureScan(.antigravity, ScanContext(home: root, environment: [:]))
        #expect(result.failures == 0)
        #expect(result.files == 3)
        #expect(result.records.count == 1)
        let record = try #require(result.records.first)
        #expect(record.model == "gemini-4-hydrogen")
        #expect(record.timestamp?.ISO8601Format() == "2026-11-28T08:00:00Z")
        #expect(record.tokens == TokenCounts(input: 10, output: 3, total: 13, cachedInput: 2, reasoning: 1))
    }
}

@Test func antigravityEnrichesTranscriptUsageWithStoredConversationMetadata() throws {
    try withAntigravityHome { root in
        try writeAntigravityTranscript("""
            {"type":"USER_INPUT","step_index":1,"content":"User prompt never used as a title"}
            {"type":"PLANNER_RESPONSE","step_index":2,"model":"gemini-test","input_tokens":10,"output_tokens":3}
            """, at: root, surface: "antigravity-ide")
        let context = ScanContext(home: root, environment: [:])
        let original = try #require(try fixtureScan(.antigravity, context).records.first)
        #expect(original.title == nil)

        let directory = root.appending(path: ".gemini/antigravity-cli")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(directory.appending(path: "conversation_summaries.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT, preview TEXT, workspace_uris TEXT, parent_conversation_id TEXT);
            CREATE TABLE conversation_parents (conversation_id TEXT PRIMARY KEY, parent_id TEXT);
            INSERT INTO conversation_summaries VALUES ('sample-conversation','Evaluate fixtures','Ignore preview','["https://test.example/workspace", "file:///project/Dev%20Space"]',NULL),
                ('reported-parent','Original conversation',NULL,NULL,NULL);
            INSERT INTO conversation_parents VALUES ('sample-conversation','reported-parent');
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)

        let result = try fixtureScan(.antigravity, context)
        #expect(result.files == 1)
        #expect(result.failures == 0)
        let record = try #require(result.records.first)
        #expect(record.id == original.id)
        #expect(record.tokens == original.tokens)
        #expect(record.title == "Evaluate fixtures")
        #expect(record.project == "/project/Dev Space")
        #expect(record.parentConversationID == "reported-parent")
        #expect(record.parentTitle == "Original conversation")
    }
}

@Test func antigravityReadsInsidersAndT3ProfilesWithoutDuplicatingAliases() throws {
    try withAntigravityHome { root in
        let transcript = """
            {"type":"PLANNER_RESPONSE","step_index":3,"model":"gemini-test","input_tokens":5,"output_tokens":2}
            """
        try writeAntigravityTranscript(transcript, at: root, surface: "antigravity-insiders")
        let profiles = root.appending(path: ".t3/userdata/providers/antigravity")
        let t3 = profiles.appending(path: "fixture-profile/antigravity-acp")
        let logs = t3.appending(path: "brain/t3-conversation/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data(transcript.utf8).write(to: logs.appending(path: "transcript.jsonl"))
        let alias = profiles.appending(path: "fixture-alias/antigravity-acp")
        try FileManager.default.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: t3)

        let result = try fixtureScan(.antigravity, ScanContext(home: root, environment: [:]))
        #expect(result.files == 2)
        #expect(result.failures == 0)
        #expect(Set(result.records.map(\.conversationID)) == ["sample-conversation", "t3-conversation"])
        #expect(result.records.allSatisfy { $0.tokens.resolvedTotal == 7 })
    }
}

private func withAntigravityHome(_ body: (URL) throws -> Void) throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(path: "antigravity-tests-" + UUID().uuidString)
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: root) }
    try body(root)
}

private func writeAntigravityTranscript(
    _ text: String, at root: URL, surface: String, name: String = "transcript.jsonl"
) throws {
    let directory = root.appending(path: ".gemini/\(surface)/brain/sample-conversation/.system_generated/logs")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: directory.appending(path: name))
}
