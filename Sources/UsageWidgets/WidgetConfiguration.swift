import AppIntents
import Foundation
import WidgetKit

enum WidgetPeriod: String, AppEnum {
    case today, last24h, week, month, halfYear

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Period"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .today: "Today", .last24h: "Last 24 hours", .week: "7 days", .month: "30 days", .halfYear: "6 months",
    ]

    var hourly: Bool { self == .today || self == .last24h }

    func hourlyInterval(ending date: Date, calendar: Calendar = .current) -> DateInterval? {
        switch self {
        case .today: calendar.dateInterval(of: .day, for: date)
        case .last24h: DateInterval(start: date.addingTimeInterval(-86400), end: date)
        default: nil
        }
    }

    func range(ending date: Date, calendar: Calendar = .current) -> ClosedRange<Date> {
        let end = self == .last24h ? date : calendar.startOfDay(for: date)
        let start: Date? = switch self {
        case .last24h: date.addingTimeInterval(-86400)
        case .today: end
        case .week: calendar.date(byAdding: .day, value: -6, to: end)
        case .month: calendar.date(byAdding: .day, value: -29, to: end)
        case .halfYear: calendar.date(byAdding: .month, value: -6, to: end)
        }
        return (start ?? end)...end
    }

    func title(_ language: WidgetLanguage) -> String {
        switch self {
        case .last24h: language.text("Last 24 hours", "最近 24 小时")
        case .today: language.text("Today", "今天")
        case .week: language.text("Last 7 days", "最近 7 天")
        case .month: language.text("Last 30 days", "最近 30 天")
        case .halfYear: language.text("Last 6 months", "最近 6 个月")
        }
    }
}

enum WidgetAccent: String, AppEnum {
    case blue, mint, orange, purple, pink

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Accent"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .blue: "Blue", .mint: "Mint", .orange: "Orange", .purple: "Purple", .pink: "Pink",
    ]
}

enum WidgetAppearance: String, AppEnum {
    // Keep the existing identifier for widget instances that inherit the app's widget setting.
    case system, followSystem, light, dark

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Theme"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .system: "Use widget default", .followSystem: "Follow system", .light: "Light", .dark: "Dark",
    ]
}

struct WidgetProviderEntity: AppEntity {
    var id: String

    static let all = Self(id: "*")
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "CLI"
    static let defaultQuery = WidgetProviders()

    var providerID: String? { id == Self.all.id ? nil : id }

    var displayRepresentation: DisplayRepresentation {
        if self.id == Self.all.id { return .init(title: "All CLIs") }
        return .init(title: "\(widgetProviderName(id))")
    }
}

struct WidgetProviders: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [WidgetProviderEntity] {
        identifiers.map(WidgetProviderEntity.init(id:))
    }

    func suggestedEntities() async throws -> [WidgetProviderEntity] {
        var names = Set(["codex", "claude", "antigravity", "grok", "cursor", "opencode", "zcode", "kimi", "devin", "minimax"])
        if let data = WidgetSnapshotReader.read() {
            names.formUnion(data.days.map(\.provider))
            names.formUnion(data.quotaAccounts(for: "all").map(\.provider))
        }
        return [.all] + names.sorted { widgetProviderName($0).localizedStandardCompare(widgetProviderName($1)) == .orderedAscending }
            .map(WidgetProviderEntity.init(id:))
    }

    func defaultResult() async -> WidgetProviderEntity? { .all }
}

struct WidgetHostEntity: AppEntity {
    let id: String

    static let local = Self(id: "local")
    static let all = Self(id: "all")
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Host"
    static let defaultQuery = WidgetHosts()

    var displayRepresentation: DisplayRepresentation {
        switch id {
        case "local": .init(title: "This Mac")
        case "all": .init(title: "All hosts")
        default: .init(title: "\(String(id.dropFirst("remote:".count)))")
        }
    }

    func title(_ language: WidgetLanguage) -> String {
        switch id {
        case "local": language.text("This Mac", "本机")
        case "all": language.text("All hosts", "所有主机")
        default: String(id.dropFirst("remote:".count))
        }
    }
}

struct WidgetHosts: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [WidgetHostEntity] {
        identifiers.filter { $0 == "local" || $0 == "all" || $0.hasPrefix("remote:") }.map(WidgetHostEntity.init(id:))
    }

    func suggestedEntities() async throws -> [WidgetHostEntity] {
        [.local, .all] + (WidgetSnapshotReader.read()?.remoteHosts ?? []).map { WidgetHostEntity(id: "remote:" + $0) }
    }

    func defaultResult() async -> WidgetHostEntity? { .local }
}

enum WidgetMaterial: String, AppEnum {
    case app, standard, glass, clearGlass
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Material"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .app: "Use widget default material", .standard: "Standard", .glass: "Liquid Glass", .clearGlass: "Clear Glass",
    ]
}

protocol WidgetOptions: WidgetConfigurationIntent {
    var period: WidgetPeriod { get }
    var provider: WidgetProviderEntity? { get }
    var host: WidgetHostEntity? { get }
    var accent: WidgetAccent { get }
    var appearance: WidgetAppearance { get }
    var material: WidgetMaterial { get }
}

struct UsageConfiguration: WidgetOptions {
    static let title: LocalizedStringResource = "Token usage"
    static let description: IntentDescription = "Choose the date range, CLI, host, and appearance."

    @Parameter(title: "Period", default: .week) var period: WidgetPeriod
    @Parameter(title: "CLI") var provider: WidgetProviderEntity?
    @Parameter(title: "Host") var host: WidgetHostEntity?
    @Parameter(title: "Accent", default: .blue) var accent: WidgetAccent
    @Parameter(title: "Theme", default: .system) var appearance: WidgetAppearance
    @Parameter(title: "Material", default: .app) var material: WidgetMaterial

    static var parameterSummary: some ParameterSummary {
        Summary {
            \.$period
            \.$provider
            \.$host
            \.$appearance
            \.$material
            \.$accent
        }
    }
}

struct ActivityConfiguration: WidgetOptions {
    static let title: LocalizedStringResource = "Activity calendar"
    static let description: IntentDescription = "Choose the calendar range, CLI, host, and appearance."

    @Parameter(title: "Period", default: .halfYear) var period: WidgetPeriod
    @Parameter(title: "CLI") var provider: WidgetProviderEntity?
    @Parameter(title: "Host") var host: WidgetHostEntity?
    @Parameter(title: "Accent", default: .blue) var accent: WidgetAccent
    @Parameter(title: "Theme", default: .system) var appearance: WidgetAppearance
    @Parameter(title: "Material", default: .app) var material: WidgetMaterial
}

enum QuotaWidgetLayout: String, AppEnum {
    case automatic, compact, detailed

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Quota layout"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .automatic: "Automatic", .compact: "Compact", .detailed: "Detailed",
    ]
}

struct QuotaConfiguration: WidgetOptions {
    static let title: LocalizedStringResource = "Plan quota"
    static let description: IntentDescription = "Choose the CLI, host, and appearance for reported account quotas."

    var period: WidgetPeriod { .week }
    @Parameter(title: "Quota layout", default: .automatic) var quotaLayout: QuotaWidgetLayout
    @Parameter(title: "CLI") var provider: WidgetProviderEntity?
    @Parameter(title: "Host") var host: WidgetHostEntity?
    @Parameter(title: "Accent", default: .blue) var accent: WidgetAccent
    @Parameter(title: "Theme", default: .system) var appearance: WidgetAppearance
    @Parameter(title: "Material", default: .app) var material: WidgetMaterial
}

struct OutputSpeedConfiguration: WidgetOptions {
    static let title: LocalizedStringResource = "Output token speed"
    static let description: IntentDescription = "Choose the CLI, host, and appearance for output speed."

    var period: WidgetPeriod { .today }
    @Parameter(title: "CLI") var provider: WidgetProviderEntity?
    @Parameter(title: "Host") var host: WidgetHostEntity?
    @Parameter(title: "Accent", default: .blue) var accent: WidgetAccent
    @Parameter(title: "Theme", default: .system) var appearance: WidgetAppearance
    @Parameter(title: "Material", default: .app) var material: WidgetMaterial
}

struct WidgetLanguage {
    let chinese: Bool

    init(locale: Locale = .current) {
        let identifier = locale.identifier.replacingOccurrences(of: "_", with: "-").lowercased()
        chinese = identifier == "zh" || identifier.hasPrefix("zh-hans") ||
            identifier.hasPrefix("zh-cn") || identifier.hasPrefix("zh-sg")
    }

    var locale: Locale { Locale(identifier: chinese ? "zh-Hans" : "en") }
    func text(_ english: String, _ simplifiedChinese: String) -> String {
        chinese ? simplifiedChinese : english
    }
}

func widgetProviderName(_ id: String) -> String {
    switch id {
    case "codex": "Codex"
    case "claude": "Claude Code"
    case "antigravity": "Antigravity"
    case "grok": "Grok Build CLI"
    case "cursor": "Grok Build"
    case "opencode": "OpenCode"
    case "zcode": "ZCode"
    case "kimi": "KIMI"
    case "devin": "Devin"
    case "minimax": "MiniMax"
    default: id
    }
}
