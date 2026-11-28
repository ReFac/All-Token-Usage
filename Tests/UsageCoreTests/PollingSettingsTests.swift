import Foundation
import Testing
import UsageCore

@Test func pollingDefaultsAreFifteenMinutesAndSavedOverridesSurvive() throws {
    let encoded = Data("""
    {"language":"english","showMenuBar":true,"showDock":true,"refreshPricesAutomatically":true,
     "polling":{"codex":{"usageSeconds":60,"quotaSeconds":300},"claude":{"quotaSeconds":270}},"remoteHosts":[]}
    """.utf8)
    let settings = try JSONDecoder().decode(AppSettings.self, from: encoded)
    #expect(settings.polling(for: .cursor) == PollingSettings(usageSeconds: 900, quotaSeconds: 900))
    #expect(settings.polling(for: .codex) == PollingSettings(usageSeconds: 60, quotaSeconds: 300))
    #expect(settings.polling(for: .claude) == PollingSettings(usageSeconds: nil, quotaSeconds: 270))
}

@Test func forcedPollingWorksWhenAutomaticPollingIsOff() async throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(path: "polling-tests-" + UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let engine = UsageEngine(paths: AppPaths(home: root, dataDirectory: root), environment: [:])
    _ = try await engine.updateSettings {
        $0.setPollingInterval(nil, kind: .usage, for: .kimi)
        $0.setPollingInterval(nil, kind: .quota, for: .devin)
    }

    let idle = try await engine.tick(provider: .kimi, fetch: .usage)
    #expect(idle.scannedAt == nil)
    let forcedUsage = try await engine.tick(force: true, provider: .kimi, fetch: .usage)
    #expect(forcedUsage.sources.contains { $0.provider == .kimi })

    let idleQuota = try await engine.tick(provider: .devin, fetch: .quota)
    #expect(idleQuota.accounts.first { $0.provider == .devin }?.checkedAt == nil)
    let forcedQuota = try await engine.tick(force: true, provider: .devin, fetch: .quota)
    #expect(forcedQuota.accounts.first { $0.provider == .devin }?.checkedAt != nil)
    #expect(forcedQuota.settings.polling(for: .devin).quotaSeconds == nil)
}
