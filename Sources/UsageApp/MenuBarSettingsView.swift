import SwiftUI
import UsageCore
import WidgetData

struct MenuBarSettingsView: View {
    let model: UsageAppModel

    private var l: AppLanguage { model.language }
    private var prefs: MenuBarPreferences { model.settings.menuBar }
    private var statusUsesQuota: Bool { prefs.label == .quota && prefs.showsStatusQuota }
    private var usesQuota: Bool { prefs.showsPlanQuota || statusUsesQuota }
    private var namedProviders: [Provider] {
        model.settings.orderedMenuBarProviders.filter { model.snapshot.showsAccountNames(for: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(l.text("Menu bar appearance", "菜单栏外观")).font(.headline)
                    Spacer()
                    MenuBarStatusLabel(model: model)
                        .padding(.vertical, 5).padding(.horizontal, 9)
                        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
                        .help(l.text("Menu bar preview", "菜单栏预览"))
                }
                Toggle(l.text("Show menu bar icon", "显示菜单栏图标"), isOn: Binding(
                    get: { model.settings.showMenuBar },
                    set: { enabled in model.modifySettings { $0.showMenuBar = enabled } }
                ))
                Picker(l.text("Status item label", "状态栏标签"), selection: statusLabel) {
                    ForEach(MenuBarLabelStyle.allCases, id: \.self) { label in Text(label.title(l)).tag(label) }
                }
                Picker(l.text("Text beside the icon", "图标旁文字布局"), selection: preference(\.statusTextLayout)) {
                    Text(l.text("Single line", "单行")).tag(MenuBarTextLayout.single)
                    Text(l.text("Two lines", "双行")).tag(MenuBarTextLayout.double)
                }
                .help(l.text("Multiple account quotas are always stacked in pairs.", "同时显示多个账户配额时，每两个叠成一列。"))
                if statusUsesQuota { statusQuotaChoices }
                MenuLiveSpeedToggle(model: model)

                Divider()

                Toggle(l.text("Show plan quotas in the popover", "在弹出菜单中显示套餐配额"), isOn: preference(\.showsPlanQuota))
                Picker(l.text("Popover tab", "弹出菜单标签页"), selection: preference(\.preferredTab)) {
                    ForEach(MenuBarTab.allCases) { tab in Text(tab.title(l)).tag(tab) }
                }
                .disabled(!prefs.showsPlanQuota)
                Picker(l.text("Quota layout", "配额布局"), selection: preference(\.density)) {
                    ForEach(MenuBarDensity.allCases, id: \.self) { density in Text(density.title(l)).tag(density) }
                }
                .disabled(!prefs.showsPlanQuota)

                Divider()
                HStack {
                    let title = l.text("Preferred quota window", "优先显示的配额周期")
                    Text(title)
                    Spacer()
                    Picker(title, selection: preference(\.quotaWindowPreference)) {
                        Text(l.text("5 hours", "5 小时")).tag(QuotaWindowPreference.fiveHour)
                        Text(l.text("Other periods", "其他周期")).tag(QuotaWindowPreference.other)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 210)
                }
                .help(l.text("Applies to the menu bar, dashboard and quota widget. If the preferred period is unavailable, another reported limit is shown.",
                             "适用于菜单栏、仪表盘和配额小组件。没有所选周期时，会显示其他可用的配额。"))
                Group {
                    Picker(l.text("Quota host", "配额主机"), selection: Binding(
                        get: { model.menuPlanHost }, set: { model.menuPlanHost = $0 }
                    )) {
                        ForEach(model.menuPlanHosts, id: \.self) { origin in Text(origin.title(l)).tag(origin) }
                    }
                    Picker(l.text("Quota sort", "配额排序"), selection: preference(\.order)) {
                        ForEach(MenuBarOrder.allCases, id: \.self) { order in Text(order.title(l)).tag(order) }
                    }
                }
                .disabled(!usesQuota)
            }
            .dashboardPanel().id(SettingsLocation.menu)

            VStack(alignment: .leading, spacing: 10) {
                Text(l.text("Tokens tab", "用量标签页")).font(.headline)
                MenuTokenHostPicker(model: model)
                Toggle(l.text("Today, 7-day and 30-day totals", "今日、7 天和 30 天用量"), isOn: tokenSection(\.cards))
                Toggle(l.text("Activity calendar", "活动日历"), isOn: tokenSection(\.heatmap))
                ActivityCalendarSpanPicker(model: model, menuBar: true).disabled(!prefs.tokenSections.heatmap)
                Toggle(l.text("Token trend", "Token 趋势"), isOn: tokenSection(\.trend))
                Toggle(l.text("Top models", "用量最多的模型"), isOn: tokenSection(\.models))
                Picker(l.text("Trend and model period", "趋势与模型时间范围"), selection: preference(\.tokenTrendRange)) {
                    ForEach(MenuTokenTrendRange.allCases) { range in Text(range.title(l)).tag(range) }
                }
                .disabled(!model.settings.menuBar.tokenSections.trend && !model.settings.menuBar.tokenSections.models)
            }
            .dashboardPanel().id(SettingsLocation.menuTokens)

            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Text(l.text("Provider visibility and order", "服务商显示与顺序")).font(.headline)
                    Spacer()
                    Button(l.text("Reset", "恢复默认")) {
                        model.modifySettings {
                            $0.menuBar.customOrder = nil
                            $0.menuBar.visibleProviders = nil
                        }
                    }
                    .disabled(model.settings.menuBar.customOrder == nil && model.settings.menuBar.visibleProviders == nil)
                }
                Text(l.text("Visibility applies to the popover. The sort order also applies to labels beside the icon.",
                            "显示开关用于弹出菜单。排序也适用于图标旁的配额。"))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(Array(model.settings.orderedMenuBarProviders.enumerated()), id: \.element) { position, provider in
                    Divider()
                    providerRow(provider, position: position)
                }
            }
            .dashboardPanel().id(SettingsLocation.menuProviders)

            if !namedProviders.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(l.text("Account display names", "账户显示名称")).font(.headline)
                    ForEach(namedProviders) { provider in
                        ForEach(model.snapshot.accountIdentities[provider] ?? []) { account in
                            HStack(spacing: 8) {
                                ProviderMark(provider: provider)
                                Text(provider.name).foregroundStyle(.secondary)
                                AccountRenameButton(
                                    model: model, provider: provider, profileID: account.profileID,
                                    name: model.snapshot.accountTitle(
                                        for: provider, profileID: account.profileID, settings: model.settings, language: l
                                    )
                                )
                            }
                        }
                    }
                }
                .dashboardPanel()
            }
        }
    }

    private var statusQuotaChoices: some View {
        let providers = model.settings.orderedMenuBarProviders.filter(SourceCatalog.quotaProviders.contains)
        let selected = prefs.statusQuotaProviders ?? QuotaMenuData.statusGroups(
            snapshot: model.snapshot, settings: model.settings, now: .now, origin: model.menuPlanHost
        ).map(\.provider)
        return VStack(alignment: .leading, spacing: 8) {
            Text(l.text("Quotas beside the icon", "图标旁显示的配额")).font(.subheadline.weight(.medium))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 12, alignment: .leading)], spacing: 6) {
                ForEach(providers) { provider in
                    Toggle(SourceCatalog.statusQuotaName(for: provider), isOn: Binding(
                        get: { model.settings.menuBar.statusQuotaProviders?.contains(provider) ?? selected.contains(provider) },
                        set: { visible in
                            model.modifySettings { settings in
                                var checked = Set(settings.menuBar.statusQuotaProviders ?? selected)
                                if visible { checked.insert(provider) } else { checked.remove(provider) }
                                settings.menuBar.statusQuotaProviders = settings.orderedMenuBarProviders.filter(checked.contains)
                            }
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .help(provider.name)
                }
            }
        }
    }

    private func providerRow(_ provider: Provider, position: Int) -> some View {
        HStack(spacing: 9) {
            ProviderMark(provider: provider)
            Text(provider.name).fontWeight(.medium)
            Spacer()
            Toggle(l.text("Show \(provider.name) quotas", "显示 \(provider.name) 配额"), isOn: visibility(provider))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                .disabled(!prefs.showsPlanQuota)
                .help(l.text("Show \(provider.name) quotas in the popover", "在弹出菜单中显示 \(provider.name) 配额"))
            moveButton(provider, position: position, change: -1)
            moveButton(provider, position: position, change: 1)
        }
    }

    private func moveButton(_ provider: Provider, position: Int, change: Int) -> some View {
        let target = position + change
        let title = change < 0 ? l.text("Move \(provider.name) up", "向上移 \(provider.name)")
            : l.text("Move \(provider.name) down", "向下移 \(provider.name)")
        return Button {
            model.modifySettings { settings in
                let providers = settings.orderedMenuBarProviders
                guard providers.indices.contains(target) else { return }
                settings.moveMenuBarProvider(provider, toward: providers[target])
            }
        } label: {
            Label(title, systemImage: change < 0 ? "chevron.up" : "chevron.down").labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help(title)
        .disabled(!model.settings.orderedMenuBarProviders.indices.contains(target))
    }

    private var statusLabel: Binding<MenuBarLabelStyle> {
        Binding(get: { prefs.label == .quota && !prefs.showsStatusQuota ? .iconOnly : prefs.label }, set: { label in
            model.modifySettings {
                $0.menuBar.label = label
                if label == .quota { $0.menuBar.showsStatusQuota = true }
            }
        })
    }

    private func preference<Value>(_ path: WritableKeyPath<MenuBarPreferences, Value>) -> Binding<Value> {
        Binding(get: { model.settings.menuBar[keyPath: path] }, set: { value in
            model.modifySettings { $0.menuBar[keyPath: path] = value }
        })
    }

    private func visibility(_ provider: Provider) -> Binding<Bool> {
        Binding(get: { model.settings.menuBar.visibleProviders?.contains(provider) ?? true }, set: { visible in
            model.modifySettings { settings in
                var selected = Set(settings.menuBar.visibleProviders ?? settings.orderedProviders)
                if visible { selected.insert(provider) }
                else { selected.remove(provider) }
                settings.menuBar.visibleProviders = settings.orderedProviders.filter(selected.contains)
            }
        })
    }

    private func tokenSection(_ key: WritableKeyPath<MenuTokenSections, Bool>) -> Binding<Bool> {
        Binding(get: { model.settings.menuBar.tokenSections[keyPath: key] }, set: { value in
            model.modifySettings { $0.menuBar.tokenSections[keyPath: key] = value }
        })
    }
}

struct MenuTokenHostPicker: View {
    let model: UsageAppModel

    var body: some View {
        let l = model.language
        Picker(l.text("Host", "主机"), selection: Binding(
            get: { model.settings.menuBar.tokenUsageHost },
            set: { value in model.modifySettings { $0.menuBar.tokenUsageHost = value } }
        )) {
            ForEach(model.menuTokenHosts, id: \.self) { origin in
                Text(origin.title(l)).tag(origin)
            }
        }
    }
}

extension MenuBarTab {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .plans: l.text("Plans", "套餐")
        case .tokens: l.text("Tokens", "用量")
        }
    }
}

struct MenuBarStatusLabel: View {
    let model: UsageAppModel
    @State private var spend: (SpendKey, CostSummary)?

    private struct Segment {
        let text: String
        let detail: String
    }

    private struct SpendKey: Equatable {
        let revision: Int
        let origin: UsageOrigin
        let exclusions: UsageSourceExclusions
    }

    private var l: AppLanguage { model.language }
    private var prefs: MenuBarPreferences { model.settings.menuBar }

    var body: some View {
        let key = spendKey
        let quotas = prefs.label == .quota ? quotaSegments : []
        let paired = quotas.count > 1
        let compact = paired || prefs.statusTextLayout == .double
        HStack(spacing: 5) {
            Image(nsImage: AppIconAsset.menuBarImage)
                .renderingMode(.template)
                .accessibilityLabel(l.text("Token Usage", "Token 用量"))
            HStack(spacing: 8) {
                if paired {
                    ForEach(Array(MenuBarTextLayout.quotaColumns(quotas).enumerated()), id: \.offset) { _, column in
                        statusColumn(Array(column))
                    }
                    if let speedSegment { statusLine(speedSegment) }
                } else {
                    let items = quotas + [spendSegment, speedSegment].compactMap { $0 }
                    statusColumn(prefs.statusTextLayout.rows(items).map { line in
                        Segment(text: line.map(\.text).joined(separator: " · "),
                                detail: line.map(\.detail).joined(separator: ", "))
                    })
                }
            }
            .font(.system(size: compact ? 9 : 12).monospacedDigit())
        }
        .accessibilityElement(children: .combine)
        .task(id: key) {
            guard let key else { spend = nil; return }
            let snapshot = model.snapshot
            let work = Task.detached(priority: .utility) {
                snapshot.estimatedSpend(origin: key.origin, exclusions: key.exclusions, interval: nil)
            }
            let total = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { spend = (key, total) }
        }
    }

    private func statusColumn(_ lines: [Segment]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                statusLine(line)
            }
        }
    }

    private func statusLine(_ line: Segment) -> some View {
        Text(line.text)
            .lineLimit(1)
            .fixedSize()
            .accessibilityLabel(line.detail)
            .help(line.detail)
    }

    private var spendSegment: Segment? {
        guard let spend, spend.0 == spendKey, spend.1.pricedEvents > 0 else { return nil }
        let amount = spend.1.formatted(locale: l.locale)
        return Segment(text: amount, detail: l.text("Total estimated token spend", "累计估算 Token 成本") + " " + amount)
    }

    private var speedSegment: Segment? {
        guard prefs.showsLiveSpeed, let speed = model.menuOutputSpeed else { return nil }
        let total = speed.tokensPerSecond.formatted(.number.grouping(.never).precision(.fractionLength(1)).locale(l.locale))
        return Segment(text: total + "/s", detail: l.text("Live CLI output \(total) tokens per second", "CLI 实时输出每秒 \(total) 个 Token"))
    }

    private var quotaSegments: [Segment] {
        let now = Date()
        let groups = QuotaMenuData.statusGroups(snapshot: model.snapshot, settings: model.settings, now: now, origin: model.menuPlanHost)
        let presentation = QuotaPresentation(language: l)
        return groups.compactMap { group in
            guard let account = group.preferred,
                  let window = QuotaMenuData.primaryWindow(account.status, now: now, preference: prefs.quotaWindowPreference)
            else { return nil }
            let detail = [group.provider.name, account.label, model.menuPlanHost == .all ? account.host.title(l) : nil,
                          l.quotaTitle(window.name), l.text("used", "已用") + " " + presentation.percentage(window, measure: .used)]
            return Segment(text: presentation.statusLabel(group.provider, window: window),
                           detail: detail.compactMap { $0 }.joined(separator: " · "))
        }
    }

    private var spendKey: SpendKey? {
        guard prefs.label == .spendTotal else { return nil }
        return SpendKey(revision: model.snapshot.usageRevision ?? model.tokenMenuRevision,
                        origin: prefs.tokenUsageHost,
                        exclusions: UsageSourceExclusions(snapshot: model.snapshot, settings: model.settings))
    }

    static func todayTokens(_ model: UsageAppModel, compact: Bool, origin: UsageOrigin = .all) -> String {
        let total = model.snapshot.todayTokens(origin: origin, settings: model.settings)
        guard total.knownEvents > 0, !total.overflowed else { return "—" }
        let count = compact ? TokenCountDisplay.compact(total.sum) : total.sum.formatted(.number.locale(model.language.locale))
        return count + (total.missingEvents > 0 ? " +" : "")
    }
}

struct MenuLiveSpeedToggle: View {
    let model: UsageAppModel

    var body: some View {
        let l = model.language
        Toggle(l.text("Show live CLI output speed in menu bar", "在菜单栏显示 CLI 实时输出速度"),
               isOn: Binding(get: { model.settings.menuBar.showsLiveSpeed },
                             set: { value in model.modifySettings { $0.menuBar.showsLiveSpeed = value } }))
            .help(l.text("Uses the Tokens tab’s host and the live output update interval.",
                         "使用「用量」标签页所选主机及实时输出更新间隔。"))
    }
}

extension MenuBarLabelStyle {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .iconOnly: l.text("Icon only", "仅图标")
        case .spendTotal: l.text("Total estimated spend", "累计估算成本")
        case .quota: l.text("Account quota", "账户配额")
        }
    }
}

extension MenuBarDensity {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .compact: l.text("Compact", "精简")
        case .detailed: l.text("Detailed", "详细")
        }
    }
}

extension MenuBarMeasure {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .used: l.text("Used", "已用")
        case .remaining: l.text("Remaining", "剩余")
        }
    }
}

extension MenuBarOrder {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .configured: l.text("Custom order", "自定义顺序")
        case .mostUsed: l.text("Most used", "已用比例最高")
        case .nearestReset: l.text("Next reset", "最早重置")
        case .name: l.text("Name", "名称")
        }
    }
}
