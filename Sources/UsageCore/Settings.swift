import Foundation

public enum AppLanguage: String, CaseIterable, Codable, Sendable, Identifiable {
    case system, english, simplifiedChinese

    public var id: String { rawValue }

    public var locale: Locale { Locale(identifier: isChinese ? "zh_CN" : "en_US") }

    public var isChinese: Bool {
        switch self {
        case .system:
            guard let language = Locale.preferredLanguages.first?.lowercased() else { return false }
            if language.contains("hant") || ["zh-tw", "zh-hk", "zh-mo"].contains(language) { return false }
            return language == "zh" || language.hasPrefix("zh-")
        case .english: return false
        case .simplifiedChinese: return true
        }
    }

    public func text(_ english: String, _ chinese: String) -> String { isChinese ? chinese : english }
}

public enum DisplayTheme: String, CaseIterable, Codable, Sendable, Identifiable {
    case system, light, dark, glass

    // Glass was previously saved as a theme. The color picker only exposes color schemes.
    public static let colorThemes: [Self] = [.system, .light, .dark]

    public var id: String { rawValue }

    public var prefersDark: Bool? {
        switch self {
        case .system, .glass: nil
        case .light: false
        case .dark: true
        }
    }
}

public enum ProviderLogoStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case official, monochrome
    public var id: Self { self }
}

public enum AppIconStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case dark, light
    public var id: Self { self }
}

public enum MenuBarLabelStyle: String, CaseIterable, Codable, Sendable, Identifiable {
    case iconOnly, spendTotal, quota
    public var id: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: value) ?? .quota
    }
}

public enum MenuBarTextLayout: String, CaseIterable, Codable, Identifiable, Sendable {
    case single, double
    public var id: Self { self }

    public func rows<Item>(_ items: [Item]) -> [ArraySlice<Item>] {
        guard !items.isEmpty else { return [] }
        guard self == .double, items.count > 1 else { return [items[...]] }
        let split = (items.count + 1) / 2
        return [items.prefix(split), items.dropFirst(split)]
    }

    public static func quotaColumns<Item>(_ items: [Item]) -> [ArraySlice<Item>] {
        stride(from: 0, to: items.count, by: 2).map { index in
            items[index..<Swift.min(index + 2, items.count)]
        }
    }
}

public enum MenuBarDensity: String, CaseIterable, Codable, Sendable, Identifiable {
    case compact, detailed
    public var id: String { rawValue }
}

public enum MenuBarMeasure: String, CaseIterable, Codable, Sendable, Identifiable {
    case used, remaining
    public var id: String { rawValue }
}

public enum QuotaWindowPreference: String, CaseIterable, Codable, Sendable, Identifiable {
    case fiveHour, other
    public var id: Self { self }
}

public enum MenuBarOrder: String, CaseIterable, Codable, Sendable, Identifiable {
    case configured, mostUsed, nearestReset, name
    public var id: String { rawValue }
}

public enum MenuBarTab: String, CaseIterable, Codable, Sendable, Identifiable {
    case plans, tokens
    public var id: String { rawValue }
}

public enum MenuTokenTrendRange: String, CaseIterable, Codable, Sendable, Identifiable {
    case last24h, week, month
    public var id: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = switch value {
        case "day": .last24h
        case "total": .month
        default: Self(rawValue: value) ?? .week
        }
    }
}

public struct MenuTokenSections: Codable, Equatable, Sendable {
    public var cards = true
    public var heatmap = true
    public var trend = true
    public var models = true

    public init() {}
}

public enum SidebarHandleSize: String, Codable, CaseIterable, Sendable {
    case small, medium, large
}

public enum SidebarEdge: String, Codable, CaseIterable, Sendable {
    case left, right
}

public struct SidebarPreferences: Codable, Equatable, Sendable {
    public var isVisible = false
    private var autoHide: Bool?
    public var autoHides: Bool {
        get { autoHide ?? false }
        set { autoHide = newValue }
    }
    public var handleSize: SidebarHandleSize?
    public var edge: SidebarEdge?
    public var display: String?
    public var origin: UsageOrigin = .local
    public var quotaProviders: [Provider] = [.codex, .claude, .antigravity, .cursor]
    public var showsTokens = true
    public var showsCost = true
    public var showsConversations = true
    public var showsSpeed = true

    public init() {}
}

public enum ClaudeSwitchPreference: String, CaseIterable, Codable, Sendable, Identifiable {
    case ask, nextLaunch
    public var id: String { rawValue }
}

public struct MenuBarPreferences: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case visibleProviders, statusQuotaProviders, customOrder, showPlanQuota, showStatusQuota, showMultipleAccountLabels, showLiveSpeed, menuTab, tokenTrend,
             tokenDisplay, tokenHost, label, density, measure, order, textLayout
        case savedQuotaWindowPreference = "quotaWindowPreference"
    }

    public var visibleProviders: [Provider]?
    public var statusQuotaProviders: [Provider]?
    public var customOrder: [Provider]?
    private var showPlanQuota: Bool?
    private var showStatusQuota: Bool?
    private var showMultipleAccountLabels: Bool?
    private var showLiveSpeed: Bool?
    private var menuTab: MenuBarTab?
    private var tokenTrend: MenuTokenTrendRange?
    private var tokenDisplay: MenuTokenSections?
    private var tokenHost: UsageOrigin?
    private var textLayout: MenuBarTextLayout?
    public var statusTextLayout: MenuBarTextLayout {
        get { textLayout ?? .single }
        set { textLayout = newValue }
    }
    private var savedQuotaWindowPreference: String?
    public var quotaWindowPreference: QuotaWindowPreference {
        get { savedQuotaWindowPreference.flatMap(QuotaWindowPreference.init(rawValue:)) ?? .fiveHour }
        set { savedQuotaWindowPreference = newValue.rawValue }
    }
    public var showsPlanQuota: Bool {
        get { showPlanQuota ?? true }
        set {
            // Older settings used this key for both surfaces. Keep the old
            // menu bar value before changing the popover preference.
            if newValue != showsPlanQuota && showStatusQuota == nil { showStatusQuota = showsStatusQuota }
            showPlanQuota = newValue
        }
    }
    public var showsStatusQuota: Bool {
        get { showStatusQuota ?? showsPlanQuota }
        set { showStatusQuota = newValue }
    }
    public var showsMultipleAccountLabels: Bool {
        get { showMultipleAccountLabels ?? false }
        set { showMultipleAccountLabels = newValue }
    }
    public var showsLiveSpeed: Bool {
        get { showLiveSpeed ?? false }
        set { showLiveSpeed = newValue ? true : nil }
    }
    public var label: MenuBarLabelStyle = .quota
    public var density: MenuBarDensity = .compact
    public var measure: MenuBarMeasure = .used
    public var order: MenuBarOrder = .configured

    public var preferredTab: MenuBarTab {
        get { menuTab ?? .plans }
        set { menuTab = newValue }
    }
    public var tokenTrendRange: MenuTokenTrendRange {
        get { tokenTrend ?? .week }
        set { tokenTrend = newValue }
    }
    public var tokenSections: MenuTokenSections {
        get { tokenDisplay ?? MenuTokenSections() }
        set { tokenDisplay = newValue }
    }
    public var tokenUsageHost: UsageOrigin {
        get { tokenHost ?? .all }
        set { tokenHost = newValue == .all ? nil : newValue }
    }

    public init() {}
}

public enum PollingKind: String, Sendable {
    case usage, quota
}

public enum HostPerformance {
    public static let gibibyte: UInt64 = 1_073_741_824
    public static let standardPollingSeconds = 900
    public static let standardSpeedSeconds = 15
    public static let local = defaults(memory: ProcessInfo.processInfo.physicalMemory)

    public static func defaults(memory: UInt64) -> (polling: Int, speed: Int) {
        switch memory {
        case 1..<(2 * gibibyte): (2700, 60)
        case (2 * gibibyte)...(4 * gibibyte): (1800, 30)
        default: (standardPollingSeconds, standardSpeedSeconds)
        }
    }
}

public struct PollingSettings: Codable, Equatable, Sendable {
    public static let allowedSeconds = 15...86_400
    public static let defaultIntervalSeconds = HostPerformance.local.polling
    public var usageSeconds: Int?
    public var quotaSeconds: Int?

    public init(
        usageSeconds: Int? = PollingSettings.defaultIntervalSeconds,
        quotaSeconds: Int? = PollingSettings.defaultIntervalSeconds
    ) {
        self.usageSeconds = usageSeconds
        self.quotaSeconds = quotaSeconds
    }
}

public struct RemoteHost: Codable, Hashable, Identifiable, Sendable {
    public var id: String { destination }
    public let destination: String

    public init(destination: String) throws {
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^(?:[A-Za-z0-9_.-]+@)?(?:[A-Za-z0-9][A-Za-z0-9_.-]*|\[[0-9a-fA-F:]+\])$"#, options: .regularExpression) != nil else {
            throw UsageError.invalidData("Enter an SSH alias or user@host.")
        }
        self.destination = trimmed
    }
}

public enum UsageWindow: String, CaseIterable, Codable, Identifiable, Sendable {
    case all, today, last24h, week, month, custom

    public var requiresHourlyChart: Bool { self == .today || self == .last24h }

    public var id: Self { self }
}

public struct DashboardFilters: Codable, Equatable, Sendable {
    public var window: UsageWindow = .all
    public var customRange: DateInterval?
    public var origin: UsageOrigin = .all

    public init() {}
}

public struct AppSettings: Codable, Equatable, Sendable {
    public static let activityCalendarMonthRange = 3...12
    public static let defaultActivityCalendarMonths = 5

    public var language: AppLanguage = .english
    public var theme: DisplayTheme?
    public var menuTheme: DisplayTheme?
    public var sidebarTheme: DisplayTheme?
    public var widgetTheme: DisplayTheme?
    public var surfaceAppearance: [String: SurfaceAppearance]?
    private var calendarMonths: Int?
    private var menuCalendarMonths: Int?
    public var activityCalendarMonths: Int {
        get { Self.validCalendarMonths(calendarMonths) ?? Self.defaultActivityCalendarMonths }
        set {
            guard Self.activityCalendarMonthRange.contains(newValue), newValue != activityCalendarMonths else { return }
            if Self.validCalendarMonths(menuCalendarMonths) == nil { menuCalendarMonths = menuActivityCalendarMonths }
            calendarMonths = newValue
        }
    }
    public var menuActivityCalendarMonths: Int {
        get { Self.validCalendarMonths(menuCalendarMonths) ?? activityCalendarMonths }
        set {
            guard Self.activityCalendarMonthRange.contains(newValue) else { return }
            menuCalendarMonths = newValue
        }
    }
    private static func validCalendarMonths(_ value: Int?) -> Int? {
        value.flatMap { activityCalendarMonthRange.contains($0) ? $0 : nil }
    }
    private var logoStyle: ProviderLogoStyle?
    public var providerLogoStyle: ProviderLogoStyle {
        get { logoStyle ?? .official }
        set { logoStyle = newValue }
    }
    private var appIcon: AppIconStyle?
    public var appIconStyle: AppIconStyle {
        get { appIcon ?? .light }
        set { appIcon = newValue }
    }
    public var showMenuBar = true
    public var showDock = true
    public var refreshPricesAutomatically = true
    public var updateManifestURL: URL?
    public var installUpdatesAutomatically: Bool?
    public var providerOrder: [Provider]?
    public var menuBarOptions: MenuBarPreferences?
    public var sidebarOptions: SidebarPreferences?
    public var sidebar: SidebarPreferences {
        get { sidebarOptions ?? SidebarPreferences() }
        set { sidebarOptions = newValue }
    }
    public var dashboardOptions: DashboardDisplayPreferences?
    public var dashboardFilters: DashboardFilters?
    public var claudeSwitchPreference: ClaudeSwitchPreference?
    public var polling: [String: PollingSettings] = [:]
    public var liveSpeedSeconds: Int?
    public var liveSpeedInterval: Int { liveSpeedSeconds ?? LiveOutputSpeed.defaultInterval }
    public var sourceOptions: [String: SourcePreference]?
    public var codexAccountAliases: [String: String]?
    public var quotaAccountAliases: [String: [String: String]]?
    public var hostViewOrigins: [String: UsageOrigin]?
    public var quotaAccountHostPreferences: [String: UsageOrigin]?
    public var hostCLISwitches: [String: HostCLISwitches]?
    public var modelUsageColumns: [String]?
    public var remoteHosts: [RemoteHost] = []

    public init() {}

    public var automaticUpdatesEnabled: Bool { installUpdatesAutomatically ?? true }
    public var orderedProviders: [Provider] {
        var seen: Set<Provider> = []
        return ((providerOrder ?? []) + Provider.allCases).filter { seen.insert($0).inserted }
    }

    public mutating func applyVisibleProviderOrder(_ visibleOrder: [Provider]) {
        let visible = Set(visibleOrder)
        guard visible.count == visibleOrder.count else { return }
        let order = orderedProviders
        guard order.filter(visible.contains) != visibleOrder else { return }
        var reordered = visibleOrder.makeIterator()
        providerOrder = order.map { provider in
            visible.contains(provider) ? reordered.next() ?? provider : provider
        }
    }

    public var orderedMenuBarProviders: [Provider] {
        var seen: Set<Provider> = []
        return ((menuBar.customOrder ?? []) + Provider.allCases).filter { seen.insert($0).inserted }
    }

    public mutating func moveMenuBarProvider(_ provider: Provider, toward target: Provider) {
        guard provider != target else { return }
        var order = orderedMenuBarProviders
        guard let current = order.firstIndex(of: provider), let destination = order.firstIndex(of: target) else { return }
        order.remove(at: current)
        order.insert(provider, at: destination)
        menuBar.customOrder = order
        menuBar.order = .configured
    }
    /// Last reported plan windows for providers with quota tracking enabled, in display order.
    public func trackedQuotaAccounts(in accounts: [AccountStatus]) -> [AccountStatus] {
        let byProvider = Dictionary(accounts.map { ($0.provider, $0) }, uniquingKeysWith: { first, _ in first })
        return orderedProviders.compactMap { provider in
            guard sourcePreference(for: provider).mode != .removed, polling(for: provider).quotaSeconds != nil,
                  let account = byProvider[provider],
                  !account.windows.isEmpty else { return nil }
            return account
        }
    }

    public var menuBar: MenuBarPreferences {
        get { menuBarOptions ?? MenuBarPreferences() }
        set { menuBarOptions = newValue }
    }
    public var dashboardDisplay: DashboardDisplayPreferences {
        get { dashboardOptions ?? DashboardDisplayPreferences() }
        set { dashboardOptions = newValue }
    }

    public func polling(for provider: Provider) -> PollingSettings {
        polling[provider.rawValue] ?? PollingSettings()
    }

    public mutating func setPolling(_ settings: PollingSettings, for provider: Provider) {
        polling[provider.rawValue] = settings
    }

    public mutating func setPollingInterval(_ seconds: Int?, kind: PollingKind, for provider: Provider? = nil) {
        let providers = provider.map { [$0] } ?? (kind == .usage ? Provider.usageProviders : Provider.allCases)
        for provider in providers {
            let previous = polling(for: provider)
            var updated = previous
            switch kind {
            case .usage: updated.usageSeconds = seconds
            case .quota: updated.quotaSeconds = seconds
            }
            if updated != previous { setPolling(updated, for: provider) }
        }
    }

    func validate() throws {
        if let liveSpeedSeconds, !LiveOutputSpeed.allowedIntervals.contains(liveSpeedSeconds) {
            throw UsageError.invalidData("Enter 0.25–10 minutes for live output updates.")
        }
        for option in (sourceOptions ?? [:]).values {
            if let path = option.path { _ = try Self.validSourcePath(path) }
        }
        for settings in polling.values {
            for interval in [settings.usageSeconds, settings.quotaSeconds].compactMap({ $0 }) {
                guard PollingSettings.allowedSeconds.contains(interval) else {
                    throw UsageError.invalidData(PollingInterval.inputHint(.english))
                }
            }
        }
        if let updateManifestURL, !updateManifestURL.isHTTPS {
            throw UsageError.invalidData("The update feed must be an HTTPS URL.")
        }
        for host in remoteHosts { _ = try RemoteHost(destination: host.destination) }
        for selection in (hostViewOrigins ?? [:]).values {
            if case .remote(let host) = selection { _ = try RemoteHost(destination: host) }
        }
        for selection in (quotaAccountHostPreferences ?? [:]).values {
            if case .remote(let host) = selection { _ = try RemoteHost(destination: host) }
        }
    }
}

extension URL {
    var isHTTPS: Bool { scheme?.lowercased() == "https" && host != nil && user == nil && password == nil }
}

public struct AppPaths: Sendable {
    public let home: URL
    public let dataDirectory: URL
    public let terminalExecutable: URL

    public init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        dataDirectory: URL? = nil
    ) {
        self.home = home
        self.dataDirectory = dataDirectory ?? home.appending(path: "Library/Application Support/CLI Token Usage")
        terminalExecutable = home.appending(path: ".local/bin/token-usage")
    }
}
