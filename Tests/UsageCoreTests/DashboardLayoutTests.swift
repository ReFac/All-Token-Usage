import Foundation
import Testing
@testable import UsageCore

@Test func legacySettingsDefaultToStandardDashboardLayout() throws {
    let oldJSON = Data("""
    {"language":"english","showMenuBar":true,"showDock":true,
     "refreshPricesAutomatically":true,"polling":{},"remoteHosts":[]}
    """.utf8)
    let settings = try JSONDecoder().decode(AppSettings.self, from: oldJSON)
    #expect(!settings.dashboardDisplay.enabled)
    #expect(settings.appIconStyle == .light)
    #expect(settings.activityCalendarMonths == 5)
    #expect(settings.dashboardDisplay.layout(for: .overall).visibleSections(in: .overall) == [
        .activitySummary, .usageSummary, .subscriptionQuota, .dailyActivity, .tokenDistribution, .providers,
        .dailyUsage, .byProject, .modelCosts, .recentConversations,
    ])
    #expect(settings.dashboardDisplay.layout(for: .provider).visibleSections(in: .provider) == [
        .usageSummary, .subscriptionQuota, .dailyUsage, .byModel, .byProject, .cursorAccount, .modelCosts,
        .recentConversations,
    ])
}

@Test func activityCalendarSpanPersistsAndRejectsUnsupportedLengths() throws {
    var settings = AppSettings()
    settings.activityCalendarMonths = 3
    settings.activityCalendarMonths = 2
    #expect(settings.activityCalendarMonths == 3)
    settings.activityCalendarMonths = 12
    settings.activityCalendarMonths = 13
    let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    #expect(restored.activityCalendarMonths == 12)
}

@Test func dashboardCustomizationPreservesIndependentLayoutsWhenDisabled() throws {
    var settings = AppSettings()
    var overall = DashboardLayoutPreferences()
    overall.sectionOrder = [.modelCosts, .usageSummary, .modelCosts, .byProject]
    overall.hiddenSections = [.providers]
    overall.columns = .double
    var provider = DashboardLayoutPreferences()
    provider.sectionOrder = [.dailyUsage, .modelCosts]
    provider.density = .compact
    settings.dashboardDisplay.setLayout(overall, for: .overall)
    settings.dashboardDisplay.setLayout(provider, for: .provider)
    settings.dashboardDisplay.enabled = true
    settings.dashboardDisplay.enabled = false

    var restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    #expect(!restored.dashboardDisplay.enabled)
    restored.dashboardDisplay.enabled = true
    let visible = restored.dashboardDisplay.layout(for: .overall).visibleSections(in: .overall)
    #expect(Array(visible.prefix(2)) == [.modelCosts, .usageSummary])
    #expect(visible.filter { $0 == .modelCosts }.count == 1)
    #expect(!visible.contains(.providers) && visible.contains(.byProject))
    #expect(restored.dashboardDisplay.layout(for: .overall).columns == .double)
    #expect(restored.dashboardDisplay.layout(for: .provider) == provider)

    restored.dashboardDisplay.setLayout(DashboardLayoutPreferences(), for: .overall)
    #expect(restored.dashboardDisplay.layout(for: .overall) == DashboardLayoutPreferences())
    #expect(restored.dashboardDisplay.layout(for: .provider) == provider)
}

@Test func appIconStylePersistsAndDefaultsToCeramicGlass() throws {
    var settings = AppSettings()
    #expect(settings.appIconStyle == .light)
    settings.appIconStyle = .dark
    let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    #expect(restored.appIconStyle == .dark)
}
