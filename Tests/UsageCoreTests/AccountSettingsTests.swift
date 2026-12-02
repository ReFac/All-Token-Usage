import Foundation
import Testing
@testable import UsageCore

@Test func unavailableNamedQuotaEnvironmentDoesNotLaunchSystemCLI() async throws {
    let manager = FileManager.default
    let home = manager.temporaryDirectory.appending(path: UUID().uuidString)
    let paths = AppPaths(home: home, dataDirectory: home)
    defer { try? manager.removeItem(at: home) }
    try manager.createDirectory(at: home, withIntermediateDirectories: false)
    let executable = home.appending(path: "codex")
    try Data("#!/bin/sh\nprintf called > \"$0.marker\"\n".utf8).write(to: executable)
    try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    try Data("""
        {"profiles":[{"provider":"codex","id":"invalid-profile-id","name":"Isolated","loginMethod":"native"}],
         "active":{"codex":"invalid-profile-id"}}
        """.utf8).write(to: home.appending(path: "accounts.json"))

    let engine = UsageEngine(paths: paths, environment: ["PATH": home.path])
    let snapshot = try await engine.tick(force: true, provider: .codex, fetch: .quota)
    let account = try #require(snapshot.accounts.first { $0.provider == .codex })
    #expect(account.windows.isEmpty)
    #expect(account.message == "The selected account configuration is unavailable.")
    #expect(!manager.fileExists(atPath: executable.path + ".marker"))
}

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

@Test func apiKeyProfilesKeepTheSystemCredentialOutOfManagedLaunches() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "api-profile-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let paths = AppPaths(home: root, dataDirectory: root.appending(path: "state"))
    let cursor = try AccountProfiles.add(.cursor, name: "Work", paths: paths)
    #expect(cursor.loginMethod == .apiKey)
    let base = ["CURSOR_API_KEY": "ambient-fixture", "CURSOR_USAGE_COOKIE": "cookie-fixture"]
    #expect(try AccountProfiles.environment(for: cursor, paths: paths, base: base)["CURSOR_API_KEY"] == nil)
    _ = try PlanCredentials.securedStore(paths)
    let keys = paths.dataDirectory.appending(path: "Credentials/profile-api-keys.json")
    try JSONEncoder().encode([cursor.id: "saved-fixture"]).write(to: keys)
    let scoped = try AccountProfiles.environment(for: cursor, paths: paths, base: base)
    #expect(scoped["CURSOR_API_KEY"] == "saved-fixture")
    #expect(scoped["CURSOR_CONFIG_DIR"]?.contains(cursor.id) == true)
    try AccountProfiles.select(cursor.id, provider: .cursor, paths: paths)
    let engine = UsageEngine(paths: paths, environment: base)
    let refreshed = try await engine.tick(force: true, provider: .cursor, fetch: .quota, checkPricing: false, origin: .local)
    let quota = try #require(refreshed.accounts.first { $0.provider == .cursor })
    #expect(quota.windows.isEmpty)
    #expect(quota.message == "Account subscription quota is unavailable for this API or cloud credential.")
    #expect(throws: UsageError.self) { try AccountProfiles.add(.devin, name: "Work", method: .apiKey, paths: paths) }
}

@Test func planAuthenticationCanSwitchWithoutDeletingSavedCredentials() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "auth-plan-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let paths = AppPaths(home: root, dataDirectory: root.appending(path: "state"))
    try PlanCredentials.save(.opencode, options: .init(authentication: .account),
                             apiKey: "fixture-api-key", cookie: "__Host-console_session=fixture-cookie", paths: paths)
    try PlanCredentials.save(.opencode, options: .init(authentication: .apiKey), paths: paths)
    let current = try PlanCredentials.status(.opencode, paths: paths)
    #expect(current.hasAPIKey && current.hasCookie)
    let env = try PlanCredentials.environment(for: .opencode, paths: paths, base: [:])
    #expect(PlanAuthentication.selected(in: env) == .apiKey)
    #expect(!PlanAuthentication.selected(in: env).allowsAccount)
    #expect(throws: UsageError.self) {
        try PlanCredentials.save(.kimi, options: .init(), apiKey: "fixture-open-platform-key", paths: paths)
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
    #expect(restored.menuBar.measure == .used)
    #expect(restored.menuBar.density == .detailed)
}

@Test func reorderingVisibleSourcesPreservesHiddenPositions() {
    var settings = AppSettings()
    settings.providerOrder = [.codex, .claude, .cursor, .antigravity, .grok]
    settings.applyVisibleProviderOrder([.grok, .codex, .cursor])
    #expect(Array(settings.orderedProviders.prefix(5)) == [.grok, .claude, .codex, .antigravity, .cursor])
    settings.applyVisibleProviderOrder([.codex, .codex])
    #expect(Array(settings.orderedProviders.prefix(5)) == [.grok, .claude, .codex, .antigravity, .cursor])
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

@Test func conversationInventoryKeepsMetadataWithoutDisplayingUnmeasuredUsage() throws {
    let entry = ConversationInventoryEntry(
        provider: .cursor, conversationID: "ide-session", title: "IDE conversation",
        project: nil, timestamp: Date(timeIntervalSince1970: 100), source: "ide"
    )
    var snapshot = UsageSnapshot()
    snapshot.conversationInventory = [entry]
    #expect(snapshot.filteredInventory(provider: .cursor).first?.title == "IDE conversation")
    #expect(ConversationUsage.group([], inventory: snapshot.conversationInventory).isEmpty)
}
