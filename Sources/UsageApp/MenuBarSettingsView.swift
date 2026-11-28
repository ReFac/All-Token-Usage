import SwiftUI
import UsageCore

struct MenuBarSettingsView: View {
    let model: UsageAppModel

    private var l: AppLanguage { model.language }
    private var nonCodexQuotaAccounts: [AccountStatus] {
        let accounts = model.settings.trackedQuotaAccounts(in: model.snapshot.accounts)
            .filter { $0.provider != .codex }
        return model.settings.orderedMenuBarProviders.compactMap { provider in
            accounts.first { $0.provider == provider }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(l.text("Menu bar appearance", "菜单栏外观")).font(.headline)
                    Spacer()
                    MenuBarStatusLabel(model: model)
                        .font(.system(.callout, design: .monospaced))
                        .padding(.vertical, 5).padding(.horizontal, 9)
                        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
                        .help(l.text("Menu bar preview", "菜单栏预览"))
                }
                Toggle(l.text("Show menu bar icon", "显示菜单栏图标"), isOn: Binding(
                    get: { model.settings.showMenuBar },
                    set: { enabled in model.modifySettings { $0.showMenuBar = enabled } }
                ))
                Toggle(l.text("Show plan quotas", "显示套餐配额"), isOn: preference(\.showsPlanQuota))
                Picker(l.text("Menu tab", "菜单标签页"), selection: preference(\.preferredTab)) {
                    ForEach(MenuBarTab.allCases) { tab in Text(tab.title(l)).tag(tab) }
                }
                .disabled(!model.settings.menuBar.showsPlanQuota)
                Picker(l.text("Status item label", "状态栏标签"), selection: preference(\.label)) {
                    ForEach(MenuBarLabelStyle.allCases, id: \.self) { label in Text(label.title(l)).tag(label) }
                }
                Toggle(l.text("Show multiple accounts in the status item", "在状态栏显示多个账户"),
                       isOn: preference(\.showsMultipleAccountLabels))
                    .disabled(!model.settings.menuBar.showsPlanQuota || model.settings.menuBar.label != .quota)
                Group {
                    Picker(l.text("Quota layout", "配额布局"), selection: preference(\.density)) {
                        ForEach(MenuBarDensity.allCases, id: \.self) { density in Text(density.title(l)).tag(density) }
                    }
                    Picker(l.text("Quota sort", "配额排序"), selection: preference(\.order)) {
                        ForEach(MenuBarOrder.allCases, id: \.self) { order in Text(order.title(l)).tag(order) }
                    }
                }
                .disabled(!model.settings.menuBar.showsPlanQuota)
            }
            .dashboardPanel()

            VStack(alignment: .leading, spacing: 10) {
                Text(l.text("Tokens tab", "用量标签页")).font(.headline)
                MenuTokenHostPicker(model: model)
                Toggle(l.text("Today, 7-day and 30-day totals", "今日、7 天和 30 天用量"), isOn: tokenSection(\.cards))
                Toggle(l.text("Activity calendar", "活动日历"), isOn: tokenSection(\.heatmap))
                Toggle(l.text("Token trend", "Token 趋势"), isOn: tokenSection(\.trend))
                Toggle(l.text("Top models", "用量最多的模型"), isOn: tokenSection(\.models))
                Picker(l.text("Trend and model period", "趋势与模型时间范围"), selection: preference(\.tokenTrendRange)) {
                    ForEach(MenuTokenTrendRange.allCases) { range in Text(range.title(l)).tag(range) }
                }
                .disabled(!model.settings.menuBar.tokenSections.trend && !model.settings.menuBar.tokenSections.models)
            }
            .dashboardPanel()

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
                Text(l.text("The menu shows providers with quota polling enabled and a reported limit. Use the handles in the menu to arrange providers in Custom order.",
                            "菜单显示已启用配额检测且已报告额度的服务商。在自定义顺序下，拖动菜单中的手柄可调整顺序。"))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(Array(model.settings.orderedMenuBarProviders.enumerated()), id: \.element) { position, provider in
                    Divider()
                    providerRow(provider, position: position)
                }
            }
            .dashboardPanel()

            if !model.snapshot.codexAccounts.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(l.text("Codex account labels", "Codex 账户标签")).font(.headline)
                    Text(l.text("Aliases distinguish your Codex accounts in the menu bar.", "使用别名在菜单栏中区分 Codex 账户。"))
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(model.snapshot.codexAccounts) { account in
                        let label = account.label == "System default" ? l.text("System default", "系统默认") : account.label
                        QuotaAliasEditor(model: model, provider: .codex, profileID: account.profileID, label: label)
                    }
                }
                .dashboardPanel()
            }
            if !nonCodexQuotaAccounts.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(l.text("Other quota account labels", "其他配额账户标签")).font(.headline)
                    ForEach(nonCodexQuotaAccounts) { account in
                        let profile = model.snapshot.activeAccountProfiles[account.provider]
                        let label = [account.provider.name, profile?.name].compactMap { $0 }.joined(separator: " · ")
                        QuotaAliasEditor(model: model, provider: account.provider, profileID: profile?.id, label: label)
                            .id(profile?.id ?? account.provider.rawValue)
                    }
                }
                .dashboardPanel()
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
                .disabled(!model.settings.menuBar.showsPlanQuota)
                .help(l.text("Show \(provider.name) quotas in the menu bar", "在菜单栏显示 \(provider.name) 配额"))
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
        let hosts = model.snapshot.remoteOrigins
        Picker(l.text("Host", "主机"), selection: Binding(
            get: { model.settings.menuBar.tokenUsageHost.available(in: hosts) },
            set: { value in model.modifySettings { $0.menuBar.tokenUsageHost = value } }
        )) {
            ForEach([UsageOrigin.all, .local] + hosts.map(UsageOrigin.remote), id: \.self) { origin in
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

private struct QuotaAliasEditor: View {
    let model: UsageAppModel
    let provider: Provider
    let profileID: String?
    let label: String
    @State private var alias = ""
    @State private var error: String?

    private var l: AppLanguage { model.language }
    private var saved: String { model.settings.quotaAccountAlias(for: provider, profileID: profileID) ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(label).lineLimit(1).frame(width: 116, alignment: .leading)
                TextField(l.text("Account alias", "账户别名"), text: $alias)
                    .labelsHidden().onSubmit(save)
                    .accessibilityLabel(l.text("Alias for \(label)", "\(label) 的别名"))
                Button(l.text("Save", "保存"), action: save)
                    .disabled(alias == saved)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
        }
        .onAppear { alias = saved }
        .onChange(of: saved) { _, value in alias = value }
    }

    private func save() {
        do {
            var draft = model.settings
            try draft.setQuotaAccountAlias(alias, for: provider, profileID: profileID)
            model.modifySettings {
                $0.codexAccountAliases = draft.codexAccountAliases
                $0.quotaAccountAliases = draft.quotaAccountAliases
            }
            alias = draft.quotaAccountAlias(for: provider, profileID: profileID) ?? ""
            error = nil
        } catch {
            self.error = l.text("Enter an account alias of up to 80 characters.", "请输入不超过 80 个字符的账户别名。")
        }
    }
}

struct MenuBarStatusLabel: View {
    let model: UsageAppModel

    private var l: AppLanguage { model.language }
    private var title: String { l.text("Token Usage", "Token 用量") }

    var body: some View {
        switch model.settings.menuBar.label {
        case .iconOnly:
            Label(title, systemImage: "chart.bar.xaxis").labelStyle(.iconOnly)
        case .tokensToday:
            Label(Self.todayTokens(model, compact: true), systemImage: "chart.bar.xaxis")
                .accessibilityLabel(l.text("Today's tokens", "今日 Token") + " " + Self.todayTokens(model, compact: false))
        case .spendToday, .spendTotal:
            let allTime = model.settings.menuBar.label == .spendTotal
            if let spend = Self.spend(model, allTime: allTime) {
                Label(spend, systemImage: "dollarsign.circle")
                    .accessibilityLabel((allTime ? l.text("Total estimated token spend", "累计估算 Token 成本") : l.text("Today's estimated token spend", "今日估算 Token 成本")) + " " + spend)
            } else {
                Label(title, systemImage: "chart.bar.xaxis").labelStyle(.iconOnly)
            }
        case .quota:
            if let quotaLabels {
                Label(quotaLabels.visible, systemImage: "gauge.with.dots.needle.50percent")
                    .accessibilityLabel(l.text("Account quota", "账户配额") + ", " + quotaLabels.accessible)
            } else {
                Label(title, systemImage: "chart.bar.xaxis").labelStyle(.iconOnly)
            }
        }
    }

    private var quotaLabels: (visible: String, accessible: String)? {
        let now = Date()
        let groups = QuotaMenuData.groups(snapshot: model.snapshot, settings: model.settings, now: now)
        let accounts = QuotaMenuData.statusAccounts(groups, showingMultiple: model.settings.menuBar.showsMultipleAccountLabels)
        let maxName = accounts.count > 1 ? 13 : 16
        let labels = accounts.compactMap { account -> (String, String)? in
            guard let window = QuotaMenuData.primaryWindow(account.status, now: now) else { return nil }
            let name = account.label ?? account.status.provider.name
            let short = name.count > maxName ? String(name.prefix(maxName - 1)) + "…" : name
            let usage = QuotaPresentation(language: l).percentage(window, measure: .used)
            return (short + " " + usage, name + " " + l.text("used", "已用") + " " + usage)
        }
        guard !labels.isEmpty else { return nil }
        return (labels.map(\.0).joined(separator: " · "), labels.map(\.1).joined(separator: ", "))
    }

    static func todayTokens(_ model: UsageAppModel, compact: Bool) -> String {
        let calendar = Calendar.current
        var total: Int64 = 0
        var known = false
        var partial = false
        for record in model.snapshot.records where record.timestamp.map(calendar.isDateInToday) == true {
            guard let count = record.tokens.resolvedTotal else {
                partial = true
                continue
            }
            let (sum, overflow) = total.addingReportingOverflow(count)
            if overflow { return "—" }
            total = sum
            known = true
        }
        guard known else { return "—" }
        let style = IntegerFormatStyle<Int64>.number.locale(model.language.locale)
        return total.formatted(compact ? style.notation(.compactName) : style) + (partial ? " +" : "")
    }

    static func spend(_ model: UsageAppModel, allTime: Bool) -> String? {
        let estimate = model.statusCost(allTime: allTime)
        guard estimate.pricedEvents > 0 else { return nil }
        let amount = estimate.estimatedUSD.formatted(
            .currency(code: "USD").precision(.fractionLength(2...6)).locale(model.language.locale)
        )
        return "≈" + amount + (estimate.unpricedEvents > 0 ? "+" : "")
    }
}

extension MenuBarLabelStyle {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .iconOnly: l.text("Icon only", "仅图标")
        case .tokensToday: l.text("Today's tokens", "今日 Token")
        case .spendToday: l.text("Today's estimated spend", "今日估算成本")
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
