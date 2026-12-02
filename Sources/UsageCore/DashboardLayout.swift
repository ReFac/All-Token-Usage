public enum DashboardLayoutScope: String, CaseIterable, Codable, Identifiable, Sendable {
    case overall, provider

    public var id: String { rawValue }
}

public enum DashboardSectionID: String, Codable, Identifiable, Sendable {
    case activitySummary, usageSummary, dailyActivity, tokenDistribution, providers
    case subscriptionQuota, dailyUsage, byModel, byProject, cursorAccount, modelCosts, recentConversations

    public var id: String { rawValue }

    public var defaultWidth: DashboardSectionWidth {
        switch self {
        case .dailyActivity, .tokenDistribution, .byModel, .byProject, .recentConversations: .half
        default: .full
        }
    }

    static func defaults(in scope: DashboardLayoutScope) -> [Self] {
        switch scope {
        case .overall:
            [.activitySummary, .usageSummary, .subscriptionQuota, .dailyActivity, .tokenDistribution, .providers,
             .dailyUsage, .byProject, .modelCosts, .recentConversations]
        case .provider:
            [.usageSummary, .subscriptionQuota, .dailyUsage, .byModel, .byProject, .cursorAccount, .modelCosts,
             .recentConversations]
        }
    }
}

public enum DashboardLayoutDensity: String, CaseIterable, Codable, Identifiable, Sendable {
    case comfortable, compact

    public var id: String { rawValue }
}

public enum DashboardLayoutColumns: String, CaseIterable, Codable, Identifiable, Sendable {
    case automatic, single, double

    public var id: String { rawValue }
}

public enum DashboardSectionWidth: String, CaseIterable, Codable, Sendable {
    case half, full
}

public struct DashboardLayoutPreferences: Codable, Equatable, Sendable {
    public var sectionOrder: [DashboardSectionID] = []
    public var hiddenSections: [DashboardSectionID] = []
    public var density: DashboardLayoutDensity = .comfortable
    public var columns: DashboardLayoutColumns = .automatic
    private var sectionWidths: [String: DashboardSectionWidth]?

    public init() {}

    public func width(for section: DashboardSectionID) -> DashboardSectionWidth? {
        sectionWidths?[section.rawValue]
    }

    public mutating func setWidth(_ width: DashboardSectionWidth?, for section: DashboardSectionID) {
        var widths = sectionWidths ?? [:]
        widths[section.rawValue] = width
        sectionWidths = widths.isEmpty ? nil : widths
    }

    public func orderedSections(in scope: DashboardLayoutScope) -> [DashboardSectionID] {
        let defaults = DashboardSectionID.defaults(in: scope)
        let supported = Set(defaults)
        var seen: Set<DashboardSectionID> = []
        return (sectionOrder + defaults).filter { supported.contains($0) && seen.insert($0).inserted }
    }

    public func visibleSections(in scope: DashboardLayoutScope) -> [DashboardSectionID] {
        let hidden = Set(hiddenSections)
        return orderedSections(in: scope).filter { !hidden.contains($0) }
    }
}

public struct DashboardDisplayPreferences: Codable, Equatable, Sendable {
    public var enabled = false
    private var overall: DashboardLayoutPreferences?
    private var provider: DashboardLayoutPreferences?

    public init() {}

    public func layout(for scope: DashboardLayoutScope) -> DashboardLayoutPreferences {
        (scope == .overall ? overall : provider) ?? DashboardLayoutPreferences()
    }

    public mutating func setLayout(_ value: DashboardLayoutPreferences, for scope: DashboardLayoutScope) {
        let stored = value == DashboardLayoutPreferences() ? nil : value
        switch scope {
        case .overall: overall = stored
        case .provider: provider = stored
        }
    }
}
