import SwiftUI
import WidgetKit

enum WidgetSnapshotReader {
    static func read() -> UsageWidgetSnapshot? {
        try? UsageWidgetSnapshot.load(from: UsageWidgetSnapshot.storageDirectory())
    }
}

struct UsageWidgetEntry: TimelineEntry {
    let date: Date
    let period: WidgetPeriod
    let provider: String?
    let host: WidgetHostEntity
    let accent: WidgetAccent
    let appearance: WidgetAppearance
    let data: UsageWidgetSnapshot?
    let isPlaceholder: Bool
    var material: WidgetMaterial = .app
    var quotaLayout: QuotaWidgetLayout = .automatic
}

struct UsageTimelineProvider<Options: WidgetOptions>: AppIntentTimelineProvider {
    typealias Intent = Options

    func placeholder(in context: Context) -> UsageWidgetEntry {
        entry(.init(), data: nil, placeholder: true)
    }

    func snapshot(for configuration: Options, in context: Context) async -> UsageWidgetEntry {
        entry(configuration, data: context.isPreview ? nil : WidgetSnapshotReader.read(), placeholder: context.isPreview)
    }

    func timeline(for configuration: Options, in context: Context) async -> Timeline<UsageWidgetEntry> {
        let value = entry(configuration, data: WidgetSnapshotReader.read(), placeholder: false)
        let nextDay = Calendar.current.nextDate(after: value.date, matching: DateComponents(hour: 0), matchingPolicy: .nextTime)
        var nextRefresh = nextDay ?? value.date.addingTimeInterval(3_600)
        if Options.self == QuotaConfiguration.self {
            let expiration = value.data?.quotaAccounts(for: value.host.id).filter { value.provider == nil || $0.provider == value.provider }
                .flatMap(\.windows).compactMap(\.resetsAt).filter { $0 > value.date }.min()
            if let expiration { nextRefresh = min(nextRefresh, expiration) }
        }
        return Timeline(entries: [value], policy: .after(nextRefresh))
    }

    private func entry(_ config: Options, data: UsageWidgetSnapshot?, placeholder: Bool) -> UsageWidgetEntry {
        UsageWidgetEntry(date: Date(), period: config.period, provider: config.provider?.providerID, host: config.host ?? .local, accent: config.accent,
                         appearance: config.appearance, data: data, isPlaceholder: placeholder, material: config.material,
                         quotaLayout: (config as? QuotaConfiguration)?.quotaLayout ?? .automatic)
    }
}

@main
struct UsageWidgets: WidgetBundle {
    var body: some Widget {
        TokenTotalsWidget()
        ActivityCalendarWidget()
        UsageOverviewWidget()
        TopModelsWidget()
        AccountQuotaWidget()
    }
}

struct TokenTotalsWidget: Widget {
    var body: some WidgetConfiguration { usageConfiguration(for: .totals) }
}

struct UsageOverviewWidget: Widget {
    var body: some WidgetConfiguration { usageConfiguration(for: .overview) }
}

struct TopModelsWidget: Widget {
    var body: some WidgetConfiguration { usageConfiguration(for: .models) }
}

@MainActor
private func usageConfiguration(for layout: WidgetLayout) -> some WidgetConfiguration {
    AppIntentConfiguration(kind: layout.identifier, intent: UsageConfiguration.self, provider: UsageTimelineProvider<UsageConfiguration>()) {
        UsageWidgetView(entry: $0, layout: layout)
    }
    .configurationDisplayName(layout.title)
    .description(layout.description)
    .supportedFamilies(layout.families)
}

struct ActivityCalendarWidget: Widget {
    private let layout = WidgetLayout.activity

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: layout.identifier, intent: ActivityConfiguration.self, provider: UsageTimelineProvider<ActivityConfiguration>()) {
            UsageWidgetView(entry: $0, layout: layout)
        }
        .configurationDisplayName(layout.title)
        .description(layout.description)
        .supportedFamilies(layout.families)
    }
}

struct AccountQuotaWidget: Widget {
    private let layout = WidgetLayout.quota

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: layout.identifier, intent: QuotaConfiguration.self, provider: UsageTimelineProvider<QuotaConfiguration>()) {
            UsageWidgetView(entry: $0, layout: layout)
        }
        .configurationDisplayName(layout.title)
        .description(layout.description)
        .supportedFamilies(layout.families)
    }
}

enum WidgetLayout: String {
    case totals, activity, overview, models, quota

    var identifier: String { self == .quota ? UsageWidgetSnapshot.quotaKind : "io.github.clis-token-usage.widgets." + rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .totals: "Token totals"
        case .activity: "Activity calendar"
        case .overview: "Usage overview"
        case .models: "Top models"
        case .quota: "Plan quota"
        }
    }

    var description: LocalizedStringResource {
        switch self {
        case .totals: "See token totals and measured cost with a daily trend."
        case .activity: "See active days and token usage on a calendar."
        case .overview: "See daily token usage, estimated costs, and the model mix."
        case .models: "See the most-used models for your selected period."
        case .quota: "See reported plan allowances and their reset times."
        }
    }

    var families: [WidgetFamily] {
        switch self {
        case .totals, .models: [.systemSmall, .systemMedium]
        case .activity: [.systemMedium, .systemLarge]
        case .overview: [.systemMedium, .systemLarge, .systemExtraLarge]
        case .quota: [.systemSmall, .systemMedium, .systemLarge]
        }
    }

    func deepLink(provider: String?, host: WidgetHostEntity) -> URL? {
        var components = URLComponents()
        components.scheme = "clis-token-usage"
        components.host = self == .quota ? "quota" : "dashboard"
        var items = [URLQueryItem(name: "host", value: host.id)]
        if let provider { items.append(URLQueryItem(name: "provider", value: provider)) }
        components.queryItems = items
        return components.url
    }
}
