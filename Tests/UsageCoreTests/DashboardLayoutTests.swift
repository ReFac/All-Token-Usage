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
    #expect(settings.menuActivityCalendarMonths == 5)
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
    let legacy = Data(#"{"language":"english","showMenuBar":true,"showDock":true,"refreshPricesAutomatically":true,"calendarMonths":8,"polling":{},"remoteHosts":[]}"#.utf8)
    var settings = try JSONDecoder().decode(AppSettings.self, from: legacy)
    #expect(settings.activityCalendarMonths == 8 && settings.menuActivityCalendarMonths == 8)
    settings.activityCalendarMonths = 3
    settings.activityCalendarMonths = 2
    #expect(settings.activityCalendarMonths == 3)
    settings.activityCalendarMonths = 12
    settings.activityCalendarMonths = 13
    #expect(settings.menuActivityCalendarMonths == 8)
    settings.menuActivityCalendarMonths = 6
    settings.menuActivityCalendarMonths = 2
    let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    #expect(restored.activityCalendarMonths == 12)
    #expect(restored.menuActivityCalendarMonths == 6)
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

@Test func dashboardSectionWidthsRoundTripAndCanBeResetIndependently() throws {
    let legacy = Data(#"{"sectionOrder":[],"hiddenSections":[],"density":"compact","columns":"double"}"#.utf8)
    var layout = try JSONDecoder().decode(DashboardLayoutPreferences.self, from: legacy)
    #expect(layout.width(for: .activitySummary) == nil)
    #expect(DashboardSectionID.activitySummary.defaultWidth == .full)
    layout.setWidth(.half, for: .activitySummary)
    layout.setWidth(.full, for: .dailyActivity)
    let encoded = try JSONEncoder().encode(layout)
    let options = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(options["sectionWidths"] as? [String: String] == ["activitySummary": "half", "dailyActivity": "full"])
    var restored = try JSONDecoder().decode(DashboardLayoutPreferences.self, from: encoded)
    restored.setWidth(nil, for: .activitySummary)
    #expect(restored.width(for: .activitySummary) == nil)
    #expect(restored.width(for: .dailyActivity) == .full)
    #expect(restored.columns == .double && restored.density == .compact)
}

@Test func appIconStylePersistsAndDefaultsToCeramicGlass() throws {
    var settings = AppSettings()
    #expect(settings.appIconStyle == .light)
    settings.appIconStyle = .dark
    let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    #expect(restored.appIconStyle == .dark)
}
