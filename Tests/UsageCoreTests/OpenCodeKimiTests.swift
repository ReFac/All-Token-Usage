import Foundation
import SQLite3
import Testing
@testable import UsageCore

@Test func openCodeProjectsAssistantUsageAndExcludesForkCopies() throws {
    try withFixtureDirectory { root in
        let url = root.appending(path: ".local/share/opencode/opencode.db")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE session_v2 (id TEXT, title TEXT, directory TEXT, parent_id TEXT, fork_session_id TEXT, time_created INTEGER);
            CREATE TABLE session_message (session_id TEXT, id TEXT, time_created INTEGER, type TEXT, data TEXT);
            INSERT INTO session_v2 VALUES ('source','Original','/test',NULL,NULL,1800000000000),
                                          ('fork','Fork','/test',NULL,'source',1800000002000),
                                          ('child','Child','/test','source',NULL,1800000002000);
            INSERT INTO session_message VALUES ('source','m1',1800000001000,'assistant',
              '{"model":{"id":"gpt-test","providerID":"openai"},"tokens":{"input":12,"output":3,"reasoning":2,"cache":{"read":4,"write":1}}}'),
              ('fork','copied-m1',1800000001000,'assistant',
              '{"model":{"id":"gpt-test","providerID":"openai"},"tokens":{"input":12,"output":3,"reasoning":2,"cache":{"read":4,"write":1}}}'),
              ('fork','m2',1800000003000,'assistant',
              '{"model":{"id":"claude-test","providerID":"anthropic"},"tokens":{"input":9,"output":2,"reasoning":0,"cache":{"read":1,"write":0}}}'),
              ('child','m3',1800000004000,'assistant',
              '{"model":{"id":"claude-test","providerID":"anthropic"},"tokens":{"input":9,"output":2,"reasoning":0,"cache":{"read":1,"write":0}}}');
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        let result = try fixtureScan(.opencode, ScanContext(home: root, environment: [:]))
        #expect(result.failures == 0)
        #expect(result.records.count == 3)
        let first = try #require(result.records.first { $0.eventID == "m1" })
        #expect(first.conversationID == "source")
        #expect(first.model == "gpt-test")
        #expect(first.modelVendor == "openai")
        #expect(first.tokens == TokenCounts(input: 17, output: 5, total: 22, cachedInput: 4, cacheWrite: 1, reasoning: 2))
        let fork = try #require(result.records.first { $0.conversationID == "fork" })
        #expect(fork.model == "claude-test")
        #expect(fork.parentConversationID == nil)
        let child = try #require(result.records.first { $0.conversationID == "child" })
        #expect(child.parentConversationID == "source")
        #expect(child.parentTitle == "Original")
    }
}

@Test func kimiUsesNativeModelAndCountsDurableRecordsAfterFork() throws {
    try withFixtureDirectory { root in
        try writeFixture("""
            {"type":"usage.record","model":"copied-model","usageScope":"turn","time":1799999999000,"usage":{"inputOther":9,"output":1,"inputCacheRead":0,"inputCacheCreation":0}}
            {"type":"forked","time":1800000000000}
            {"type":"usage.record","model":"kimi-one","usageScope":"turn","time":1800000001000,"usage":{"inputOther":4,"output":2,"inputCacheRead":7,"inputCacheCreation":1}}
            {"type":"agent.status.updated","time":1800000001001,"usage":{"total":{"inputOther":4,"output":2,"inputCacheRead":7,"inputCacheCreation":1}}}
            {"type":"usage.record","model":"kimi-two","usageScope":"session","time":1800000001002,"usage":{"inputOther":2,"output":1,"inputCacheRead":0,"inputCacheCreation":0}}
            """, at: root.appending(path: ".kimi-code/sessions/workspace/current/agents/main/wire.jsonl"))
        try writeFixture("""
            {"title":"Fork","createdAt":1800000000000,"forkedFrom":"old"}
            """, at: root.appending(path: ".kimi-code/sessions/workspace/current/state.json"))
        try writeFixture("""
            {"timestamp":1800000001.5,"message":{"type":"StatusUpdate","payload":{"token_usage":{"input_other":4,"output":2,"input_cache_read":7,"input_cache_creation":1},"message_id":"old-call"}}}
            """, at: root.appending(path: ".kimi/sessions/workspace/legacy/wire.jsonl"))
        try writeFixture("""
            {"type":"usage.record","model":"child-model","time":1800000001001,"usage":{"inputOther":2,"output":1}}
            """, at: root.appending(path: ".kimi-code/sessions/workspace/current/agents/agent-0/wire.jsonl"))
        try writeFixture("""
            {"type":"usage.record","model":"root-model","time":1800000001001,"usage":{"inputOther":2,"output":1}}
            """, at: root.appending(path: ".kimi-code/sessions/workspace/another/agents/root/wire.jsonl"))
        try writeFixture("""
            {"timestamp":1800000001.5,"message":{"type":"StatusUpdate","payload":{"token_usage":{"input_other":4,"output":2},"message_id":"child-call"}}}
            """, at: root.appending(path: ".kimi/sessions/workspace/legacy/subagents/worker/wire.jsonl"))

        let result = try fixtureScan(.kimi, ScanContext(home: root, environment: [:]))
        #expect(result.failures == 0)
        #expect(result.records.count == 6)
        let current = result.records.filter { $0.conversationID == "current" }
        #expect(Set(current.compactMap(\.model)) == ["kimi-one", "kimi-two", "child-model"])
        let first = try #require(current.first { $0.model == "kimi-one" })
        #expect(first.tokens == TokenCounts(input: 12, output: 2, total: 14, cachedInput: 7, cacheWrite: 1))
        #expect(first.agentID == nil)
        #expect(current.first { $0.model == "child-model" }?.agentID == "agent-0")
        #expect(current.first { $0.model == "child-model" }?.parentConversationID == nil)
        #expect(result.records.first { $0.model == "root-model" }?.agentID == nil)
        #expect(result.records.first { $0.agentID == "worker" }?.conversationID == "legacy")
        let old = try #require(result.records.first { $0.eventID == "legacy:main:old-call" })
        #expect(old.model == nil)
        #expect(old.timestamp?.timeIntervalSince1970 == 1800000001.5)
    }
}

@Test func kimiCustomHomeAndWirePathReadBothFormatsOnce() throws {
    try withFixtureDirectory { root in
        let custom = root.appending(path: "custom")
        let current = custom.appending(path: ".kimi-code/sessions/work/modern/agents/main/wire.jsonl")
        let legacy = custom.appending(path: ".kimi/sessions/work/legacy/wire.jsonl")
        try writeFixture(#"{"type":"usage.record","model":"test","usage":{"inputOther":4,"output":3}}"#, at: current)
        try writeFixture(#"{"message":{"type":"StatusUpdate","payload":{"token_usage":{"input_other":9,"output":5}}}}"#, at: legacy)
        try FileManager.default.createSymbolicLink(at: custom.appending(path: "sessions"),
                                                    withDestinationURL: custom.appending(path: ".kimi-code/sessions"))
        let both = try fixtureScan(.kimi, ScanContext(home: root, environment: ["TOKEN_USAGE_KIMI_SOURCE_PATH": custom.path]))
        #expect(both.files == 2)
        #expect(both.failures == 0)
        #expect(Set(both.records.map(\.conversationID)) == ["modern", "legacy"])
        #expect(Set(both.records.compactMap { $0.tokens.resolvedTotal }) == [7, 14])

        let exact = try fixtureScan(.kimi, ScanContext(home: root, environment: ["TOKEN_USAGE_KIMI_SOURCE_PATH": current.path]))
        #expect(exact.records.count == 1)
        #expect(exact.records.first?.id == both.records.first { $0.conversationID == "modern" }?.id)
    }
}

@Test func openCodeV1LineageUsesOnlyExplicitSessionParents() throws {
    try withFixtureDirectory { root in
        let base = root.appending(path: ".local/share/opencode")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(base.appending(path: "opencode.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let body = #"{"role":"assistant","tokens":{"input":10,"output":4}}"#
        let sql = """
            CREATE TABLE session (id TEXT, title TEXT, directory TEXT, parent_id TEXT);
            CREATE TABLE message (session_id TEXT, id TEXT, time_created INTEGER, data TEXT);
            INSERT INTO session VALUES ('owner','Original','/test',NULL), ('child','Child','/test','owner');
            INSERT INTO message VALUES ('child','database-message',1800000000000,'\(body)');
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        try writeFixture(#"{"id":"owner","title":"Original"}"#, at: base.appending(path: "storage/session/project/owner.json"))
        try writeFixture(#"{"id":"export-child","parentID":"owner"}"#, at: base.appending(path: "storage/session/project/export-child.json"))
        try writeFixture(#"{"id":"fork","fork":{"sessionID":"owner"}}"#, at: base.appending(path: "storage/session/project/fork.json"))
        try writeFixture(body, at: base.appending(path: "storage/message/export-child/export-message.json"))
        try writeFixture(body, at: base.appending(path: "storage/message/fork/fork-message.json"))

        let result = try fixtureScan(.opencode, ScanContext(home: root, environment: [:]))
        #expect(result.failures == 0)
        #expect(result.records.count == 3)
        for session in ["child", "export-child"] {
            let child = try #require(result.records.first { $0.conversationID == session })
            #expect(child.parentConversationID == "owner")
            #expect(child.parentTitle == "Original")
        }
        let fork = try #require(result.records.first { $0.conversationID == "fork" })
        #expect(fork.parentConversationID == nil)
    }
}

private func withFixtureDirectory(_ body: (URL) throws -> Void) throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(path: "usage-tests-" + UUID().uuidString)
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: root) }
    try body(root)
}

private func writeFixture(_ text: String, at url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

@Test func openCodeV1SQLiteAndExportUseTheSameMessageIdentity() throws {
    try withFixtureDirectory { root in
        let base = root.appending(path: ".local/share/opencode")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(base.appending(path: "opencode.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let message = """
            {"id":"old-m1","sessionID":"s1","role":"assistant","modelID":"model-v1","providerID":"test","tokens":{"input":10,"output":4,"reasoning":2,"cache":{"read":5,"write":0},"total":19}}
            """
        let sql = """
            CREATE TABLE session (id TEXT, title TEXT, directory TEXT);
            CREATE TABLE message (session_id TEXT, id TEXT, time_created INTEGER, data TEXT);
            INSERT INTO session VALUES ('s1','Legacy fixture','/test');
            INSERT INTO message VALUES ('s1','old-m1',1800000000000,'\(message)');
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        try writeFixture(message, at: base.appending(path: "storage/message/s1/old-m1.json"))
        let result = try fixtureScan(.opencode, ScanContext(home: root, environment: [:]))
        #expect(result.failures == 0)
        #expect(result.records.count == 1)
        let usage = try #require(result.records.first)
        #expect(usage.model == "model-v1")
        #expect(usage.tokens == TokenCounts(input: 15, output: 4, total: 19, cachedInput: 5, cacheWrite: 0, reasoning: 2))
    }
}
