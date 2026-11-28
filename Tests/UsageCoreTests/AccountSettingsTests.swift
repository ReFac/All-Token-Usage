import Foundation
import Testing
@testable import UsageCore

@Test func profileSelectionIsIsolatedAndDefaultCanBeRestored() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "profile-tests-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let paths = AppPaths(home: root, dataDirectory: root.appending(path: "state"))
    let work = try AccountProfiles.add(.codex, name: "Work", paths: paths)
    let personal = try AccountProfiles.add(.codex, name: "Personal", paths: paths)
    let base = ["CODEX_HOME": root.appending(path: ".codex").path, "OPENAI_API_KEY": "test-environment-value"]
    #expect(try AccountProfiles.selectedEnvironment(for: .codex, paths: paths, base: base) == base)
    try AccountProfiles.select(work.id, provider: .codex, paths: paths)
    let environment = try AccountProfiles.selectedEnvironment(for: .codex, paths: paths, base: base)
    let profileHome = try #require(environment["CODEX_HOME"])
    #expect(profileHome.hasSuffix(work.id))
    #expect(environment["OPENAI_API_KEY"] == nil)
    let configuration = try String(contentsOf: URL(filePath: profileHome).appending(path: "config.toml"), encoding: .utf8)
    #expect(configuration.contains("cli_auth_credentials_store"))
    try AccountProfiles.select(personal.id, provider: .codex, paths: paths)
    #expect(try AccountProfiles.selectedEnvironment(for: .codex, paths: paths, base: base)["CODEX_HOME"]?.hasSuffix(personal.id) == true)
    try AccountProfiles.remove(personal.id, provider: .codex, paths: paths)
    #expect(try AccountProfiles.activeID(.codex, paths: paths) == nil)
    #expect(try AccountProfiles.list(.codex, paths: paths) == [work])
    #expect(FileManager.default.fileExists(atPath: profileHome))
}

@Test func planOptionsRoundTripWithoutExposingCredentialInStatus() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "plan-tests-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let paths = AppPaths(home: root, dataDirectory: root.appending(path: "state"))
    let secret = "fixture-value"
    let options = PlanOptions(region: "cn", group: "test-group", model: "general")
    try PlanCredentials.save(.minimax, options: options, apiKey: secret, cookie: "session=fixture", paths: paths)
    let status = try PlanCredentials.status(.minimax, paths: paths)
    #expect(status.options == options)
    #expect(status.hasAPIKey && status.hasCookie)
    let redacted = String(decoding: try JSONEncoder().encode(status), as: UTF8.self)
    #expect(!redacted.contains(secret))
    let environment = try PlanCredentials.environment(for: .minimax, paths: paths, base: [:])
    #expect(environment["MINIMAX_API_KEY"] == secret)
    #expect(environment["MINIMAX_GROUP_ID"] == "test-group")
    #expect(environment["MINIMAX_REGION"] == "cn")
    try PlanCredentials.save(.minimax, options: options, clearKey: true, paths: paths)
    #expect(try PlanCredentials.status(.minimax, paths: paths).hasAPIKey == false)
    #expect(try PlanCredentials.status(.minimax, paths: paths).hasCookie == true)
    #expect(throws: UsageError.self) {
        try PlanCredentials.save(.opencode, options: PlanOptions(workspace: "../wrong"), paths: paths)
    }
}

@Test func providerAndMenuOrderUsePersistedPreferences() throws {
    var settings = AppSettings()
    #expect(Array(settings.orderedProviders.prefix(8)) == [.codex, .claude, .antigravity, .grok, .cursor, .opencode, .zcode, .kimi])
    settings.providerOrder = [.cursor, .codex, .cursor]
    settings.menuBar.visibleProviders = [.cursor, .codex]
    settings.menuBar.density = .detailed
    let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    #expect(Array(restored.orderedProviders.prefix(3)) == [.cursor, .codex, .claude])
    #expect(restored.menuBar.visibleProviders == [.cursor, .codex])
    #expect(restored.menuBar.measure == .remaining)
    #expect(restored.menuBar.density == .detailed)
}

@Test func measuredCacheRateUsesOnlyKnownInputAndHitPairs() throws {
    func record(_ id: String, input: Int64?, hits: Int64?) -> UsageRecord {
        UsageRecord(
            provider: .codex, conversationID: "test", eventID: id, model: "model",
            timestamp: nil, tokens: TokenCounts(input: input, output: 1, cachedInput: hits)
        )
    }
    let summary = UsageSummary([
        record("a", input: 100, hits: 80),
        record("b", input: 100, hits: 10),
        record("c", input: 200, hits: nil),
        record("d", input: nil, hits: 20),
    ], pricing: PricingCatalog())
    #expect(summary.cacheHitRateEvents == 2)
    #expect(summary.cacheHitRate == 0.45)
}

@Test func conversationInventoryKeepsUnknownUsageVisible() throws {
    let entry = ConversationInventoryEntry(
        provider: .cursor, conversationID: "ide-session", title: "IDE conversation",
        project: nil, timestamp: Date(timeIntervalSince1970: 100), source: "ide"
    )
    let conversations = ConversationUsage.group([], inventory: [entry])
    let conversation = try #require(conversations.first)
    #expect(conversation.title == "IDE conversation")
    #expect(conversation.source == "ide")
    #expect(conversation.records.isEmpty)
    #expect(UsageSummary(conversation.records, pricing: PricingCatalog()).total.knownEvents == 0)
}
