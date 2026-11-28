import Foundation
import Testing
@testable import UsageCore

@Test func modelSortPutsUnknownsLastAndRespectsDirection() {
    func value(_ name: String, _ tokens: TokenCounts, _ date: Double?) -> ModelUsageSortValue {
        let usage = UsageRecord(provider: .codex, conversationID: name, eventID: name, model: name,
                                timestamp: nil, tokens: tokens)
        return ModelUsageSortValue(name: name, provider: .codex, vendor: nil,
                                   summary: UsageSummary([usage], pricing: PricingCatalog()),
                                   latest: date.map { Date(timeIntervalSince1970: $0) })
    }
    let a = value("a", .init(input: 100, output: 10, cachedInput: 50), 2)
    let b = value("b", .init(input: 40, output: 0, cachedInput: 40), 9)
    let c = value("c", .init(output: 10), nil)
    func order(_ field: ModelUsageSort, ascending: Bool) -> [String] {
        [b, c, a].sorted { $0.precedes($1, by: field, ascending: ascending) }.compactMap(\.name)
    }
    #expect(order(.tokens, ascending: false) == ["a", "b", "c"])
    #expect(order(.cacheHitRate, ascending: false) == ["b", "a", "c"])
    #expect(order(.cacheHitRate, ascending: true) == ["a", "b", "c"])
    #expect(order(.recent, ascending: false) == ["b", "a", "c"])
    #expect(order(.name, ascending: false) == ["c", "b", "a"])
    #expect(order(.cost, ascending: false) == ["a", "b", "c"])
}

@Test func planMenuSwitchDecodesExistingPreferencesAndTracksReportedAllowances() throws {
    let legacy = Data(#"{"label":"quota","density":"compact","measure":"used","order":"configured"}"#.utf8)
    var settings = AppSettings()
    settings.menuBar = try JSONDecoder().decode(MenuBarPreferences.self, from: legacy)
    #expect(settings.menuBar.showsPlanQuota)
    settings.menuBar.showsPlanQuota = false
    let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    #expect(!restored.menuBar.showsPlanQuota)
    let window = QuotaWindow(name: "Weekly", usedPercent: 48, resetsAt: nil)
    #expect(window.remainingPercent == 52)
    func account(_ provider: Provider, _ windows: [QuotaWindow]) -> AccountStatus {
        AccountStatus(provider: provider, executablePath: nil, windows: windows, checkedAt: Date(), message: nil)
    }
    settings.setPolling(PollingSettings(usageSeconds: 900, quotaSeconds: nil), for: .kimi)
    let tracked = settings.trackedQuotaAccounts(in: [account(.kimi, [window]), account(.claude, []), account(.codex, [window])])
    #expect(tracked.map(\.provider) == [.codex])
}
