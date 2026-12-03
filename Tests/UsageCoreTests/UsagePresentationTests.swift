import Foundation
import Testing
import WidgetData
@testable import UsageCore

@Test func usdPresentationRoundsToCentsAndKeepsExactTotals() throws {
    let amount = try #require(Decimal(string: "1234.505"))
    var cost = CostSummary()
    cost.append(amount)
    cost.append(nil)
    for locale in [Locale(identifier: "en-US"), Locale(identifier: "zh-CN")] {
        #expect(cost.formatted(locale: locale) == "$1,234.51")
        #expect(USDDisplay.format(1.0, locale: locale) == "$1.00")
        #expect(CostSummary().formatted(locale: locale) == "—")
    }
    #expect(cost.estimatedUSD == amount)
    #expect(cost.unpricedEvents == 1)
}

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
    #expect(settings.menuBar.quotaWindowPreference == .fiveHour)
    settings.menuBar.showsPlanQuota = false
    settings.menuBar.quotaWindowPreference = .other
    let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    #expect(!restored.menuBar.showsPlanQuota)
    #expect(restored.menuBar.showsStatusQuota)
    #expect(restored.menuBar.quotaWindowPreference == .other)
    let window = QuotaWindow(name: "Weekly", usedPercent: 48, resetsAt: nil)
    #expect(window.remainingPercent == 52)
    func account(_ provider: Provider, _ windows: [QuotaWindow]) -> AccountStatus {
        AccountStatus(provider: provider, executablePath: nil, windows: windows, checkedAt: Date(), message: nil)
    }
    settings.setPolling(PollingSettings(usageSeconds: 900, quotaSeconds: nil), for: .kimi)
    let tracked = settings.trackedQuotaAccounts(in: [account(.kimi, [window]), account(.claude, []), account(.codex, [window])])
    #expect(tracked.map(\.provider) == [.codex])
}

@Test func disablingQuotaInLegacyPreferencesMigratesBothSurfaces() throws {
    let legacy = Data(#"{"label":"quota","density":"compact","measure":"used","order":"configured","showPlanQuota":false}"#.utf8)
    var prefs = try JSONDecoder().decode(MenuBarPreferences.self, from: legacy)
    #expect(!prefs.showsPlanQuota)
    #expect(!prefs.showsStatusQuota)
    prefs.showsPlanQuota = true
    let restored = try JSONDecoder().decode(MenuBarPreferences.self, from: JSONEncoder().encode(prefs))
    #expect(restored.showsPlanQuota)
    #expect(!restored.showsStatusQuota)
}

@Test func preferredQuotaPeriodUsesAvailableWindowsAndRecognizesOlderReadings() {
    let now = Date()
    let five = QuotaWindow(name: "Scoped quota", usedPercent: 8, resetsAt: nil, durationMinutes: 300)
    let legacy = QuotaWindow(name: "Gemini Models · Five-hour limit", usedPercent: 12, resetsAt: nil)
    let long = QuotaWindow(name: "Weekly limit", usedPercent: 98, resetsAt: nil)
    let plan = QuotaWindow(name: "Monthly membership credits", usedPercent: 42, resetsAt: nil)
    let expired = QuotaWindow(name: "5h", usedPercent: 99, resetsAt: now)
    let mismatched = QuotaWindow(name: "Five-hour limit", usedPercent: 10, resetsAt: nil, durationMinutes: 900)
    #expect(!mismatched.isFiveHour)
    #expect(!QuotaWindow(name: "15-hour limit", usedPercent: 0, resetsAt: nil).isFiveHour)
    func account(_ windows: [QuotaWindow]) -> AccountStatus {
        AccountStatus(provider: .kimi, executablePath: nil, windows: windows, checkedAt: now, message: nil)
    }
    let mixed = account([expired, long, five, plan, legacy])
    #expect(QuotaMenuData.primaryWindow(mixed, now: now) == legacy)
    #expect(QuotaMenuData.planWindow(mixed, now: now) == legacy)
    #expect(QuotaMenuData.orderedWindows(mixed, now: now) == [legacy, five, long, plan, expired])
    #expect(QuotaMenuData.primaryWindow(mixed, now: now, preference: .other) == long)
    #expect(QuotaMenuData.planWindow(mixed, now: now, preference: .other) == plan)
    #expect(QuotaMenuData.orderedWindows(mixed, now: now, preference: .other) == [long, plan, five, legacy, expired])
    #expect(QuotaMenuData.primaryWindow(account([expired, long]), now: now) == long)
    #expect(QuotaMenuData.primaryWindow(account([expired]), now: now, preference: .other) == expired)
    #expect(QuotaMenuData.primaryWindow(account([five]), now: now, preference: .other) == five)
    #expect(QuotaMenuData.primaryWindow(account([]), now: now) == nil)
}

@Test func quotaMenuOrderingUsesTheSelectedPeriod() {
    let now = Date()
    func account(_ provider: Provider, fiveHour: Double, weekly: Double, shortReset: Double, longReset: Double) -> AccountStatus {
        let windows = [
            QuotaWindow(name: "Weekly limit", usedPercent: weekly, resetsAt: now.addingTimeInterval(longReset)),
            QuotaWindow(name: "Five-hour limit", usedPercent: fiveHour, resetsAt: now.addingTimeInterval(shortReset)),
        ]
        return AccountStatus(provider: provider, executablePath: nil, windows: windows, checkedAt: now, message: nil)
    }
    var snapshot = UsageSnapshot()
    snapshot.accounts = [account(.codex, fiveHour: 10, weekly: 95, shortReset: 5, longReset: 50),
                         account(.claude, fiveHour: 60, weekly: 70, shortReset: 10, longReset: 40)]
    var settings = AppSettings()
    func order() -> [Provider] { QuotaMenuData.groups(snapshot: snapshot, settings: settings, now: now).map(\.id) }
    settings.menuBar.order = .mostUsed
    #expect(order() == [.claude, .codex])
    settings.menuBar.quotaWindowPreference = .other
    #expect(order() == [.codex, .claude])
    settings.menuBar.order = .nearestReset
    #expect(order() == [.claude, .codex])
    settings.menuBar.quotaWindowPreference = .fiveHour
    #expect(order() == [.codex, .claude])
}
