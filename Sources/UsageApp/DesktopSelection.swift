import Foundation
import UsageCore

/// Selections for this Mac's desktop UI. The shared collector settings stay in settings.json.
struct DesktopSelection: Codable, Equatable {
    var page: DashboardPage?
    var settingsPage: SettingsPage?
    var layoutScope: DashboardLayoutScope?
    var dashboardProvider: Provider?
    var historyProject: HistoryProjectKey?
    var conversation: ConversationKey?
    var collapsedProjects: Set<HistoryProjectKey>?
    var expandedAllModelCosts: Bool?
    var expandedProviderModelCosts: Set<Provider>?
    var dailyUsage = DailyUsagePreferences()
    var menuActivityDay: Date?
    var modelSort: ModelTableOrder?
    var expandedModelRows: Set<ModelTableRowKey>?
    var showAllSources: Bool?
    var importProvider: Provider?
    var workspaces: [DashboardWorkspace]?
    var activeWorkspaceID: UUID?
    var workspaceProject: HistoryProjectKey?
    var outputSpeedOrigin: UsageOrigin?
    var adaptiveActivityCalendar: Bool?
    var historyOrganization: HistoryOrganization?

    static func load(at paths: AppPaths) -> Self {
        let url = paths.dataDirectory.appending(path: "desktop-selection.json")
        guard let data = try? Data(contentsOf: url), let selected = try? JSONDecoder().decode(Self.self, from: data) else {
            return Self()
        }
        return selected
    }

    func save(at paths: AppPaths) throws {
        try FileManager.default.createDirectory(
            at: paths.dataDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let url = paths.dataDirectory.appending(path: "desktop-selection.json")
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

struct DashboardWorkspace: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var filters: DashboardFilters
    var provider: Provider?
    var project: HistoryProjectKey?
}

struct DailyUsagePreferences: Codable, Equatable {
    var hourly: Bool?
    var visible: Set<TokenSeries>?
}

struct ModelTableOrder: Codable, Equatable {
    let field: ModelUsageSort
    let ascending: Bool
}

struct ModelTableRowKey: Codable, Hashable {
    let provider: Provider
    let name: String?
    let vendor: String?

    init(_ row: UsageRecord) {
        provider = row.provider
        name = row.model
        vendor = row.modelVendor
    }
}
