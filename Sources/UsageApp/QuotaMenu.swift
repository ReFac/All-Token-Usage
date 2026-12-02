import AppKit
import SwiftUI
import UsageCore

struct QuotaMenuSurface: View {
    let model: UsageAppModel

    var body: some View {
        QuotaMenu(model: model)
            .environment(\.usageSurfaceStyle, model.settings.appearance(for: .menu))
            .surfaceColorScheme(model.settings.theme(for: .menu))
    }
}

struct QuotaMenu: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.appPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @State private var selection: String?
    @State private var flyout = QuotaFlyout()
    @State private var dragToken = UUID()
    @State private var dropTarget: Provider?
    @State private var isReviewingReset = false

    let model: UsageAppModel

    private var l: AppLanguage { model.language }
    private var settings: MenuBarPreferences { model.settings.menuBar }
    private var text: QuotaPresentation { QuotaPresentation(language: l) }
    private var tab: MenuBarTab { settings.showsPlanQuota ? settings.preferredTab : .tokens }

    var body: some View {
        let host = tab == .plans ? model.menuPlanHost : settings.tokenUsageHost
        VStack(spacing: 0) {
            header(host: host)
            Divider()
            if tab == .plans {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let groups = QuotaMenuData.groups(snapshot: model.snapshot, settings: model.settings, now: context.date, origin: host)
                    Group {
                        if groups.isEmpty {
                            empty(host)
                        } else {
                            contents(groups, now: context.date)
                        }
                    }
                    .onChange(of: groups.flatMap(\.rows).map(\.id)) { _, ids in
                        if let selection, !ids.contains(selection) { closeDetails() }
                    }
                }
            } else {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    MenuTokensDashboard(model: model, now: context.date, origin: host)
                }
                .id(host)
            }
            Divider()
            commands
        }
        .frame(width: 356)
        .fixedSize(horizontal: false, vertical: true)
        .usageSurface(palette.canvas, radius: 15)
        .tint(palette.accent)
        .environment(\.locale, l.locale)
        .environment(\.providerLogoStyle, model.settings.providerLogoStyle)
        .onChange(of: tab) { _, current in
            if current != .plans { closeDetails() }
        }
        .onChange(of: host) { closeDetails() }
        .onDisappear(perform: closeDetails)
        .onKeyPress(.escape) {
            if selection == nil { return .ignored }
            closeDetails()
            return .handled
        }
    }

    private func header(host: UsageOrigin) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                Image(systemName: tab == .plans ? "gauge.with.dots.needle.50percent" : "chart.bar.xaxis")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tab == .plans ? l.text("Account quota", "账户配额") : l.text("Token usage", "Token 用量"))
                        .font(.headline)
                    Text(tab == .plans ? host.title(l) + " · " + todayUsage(host) : host.title(l))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                Button { model.refresh(origin: host) } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 21, height: 20)
                }
                .buttonStyle(.borderless)
                .disabled(model.isSyncing || model.isRefreshing)
                .help(l.text("Refresh usage and quota", "刷新用量与配额"))
                .accessibilityLabel(l.text("Refresh usage and quota", "刷新用量与配额"))
                displayOptions(host: host)
                Button { openSettings(.menuBar) } label: { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(l.text("Menu bar settings", "菜单栏设置"))
                    .help(l.text("Menu bar settings", "菜单栏设置"))
            }

            if settings.showsPlanQuota {
                Picker(l.text("Menu tab", "菜单标签页"), selection: preference(\.preferredTab)) {
                    ForEach(MenuBarTab.allCases) { value in Text(value.title(l)).tag(value) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func todayUsage(_ host: UsageOrigin) -> String {
        let total = MenuBarStatusLabel.todayTokens(model, compact: true, origin: host)
        return l.text("\(total) tokens today", "今日 \(total) Token")
    }

    private func displayOptions(host: UsageOrigin) -> some View {
        let title = tab == .plans ? l.text("Plan display options", "配额显示选项") : l.text("Token display options", "用量显示选项")
        return Menu {
            Section(l.text("Host", "主机")) {
                ForEach(tab == .plans ? model.menuPlanHosts : model.menuTokenHosts, id: \.self) { origin in
                    Button {
                        if tab == .plans {
                            model.menuPlanHost = origin
                        } else {
                            model.modifySettings { $0.menuBar.tokenUsageHost = origin }
                        }
                    } label: {
                        if origin == host {
                            Label(origin.title(l), systemImage: "checkmark")
                        } else {
                            Text(origin.title(l))
                        }
                    }
                }
            }
            if tab == .plans {
                Divider()
                Picker(l.text("Sort", "排序"), selection: preference(\.order)) {
                    ForEach(MenuBarOrder.allCases, id: \.self) { order in Text(order.title(l)).tag(order) }
                }
                Picker(l.text("Quota layout", "配额布局"), selection: preference(\.density)) {
                    ForEach(MenuBarDensity.allCases, id: \.self) { density in Text(density.title(l)).tag(density) }
                }
                Divider()
                Button(l.text("Manage accounts", "管理账户")) { openSettings(.accounts) }
            }
            Divider()
            Toggle(l.text("Show floating sidebar", "显示悬浮侧栏"), isOn: Binding(
                get: { model.settings.sidebar.isVisible },
                set: { visible in model.modifySettings { $0.sidebar.isVisible = visible } }
            ))
            MenuLiveSpeedToggle(model: model)
        } label: {
            Label(title, systemImage: "slider.horizontal.3").labelStyle(.iconOnly)
        }
        .fixedSize()
        .menuStyle(.borderlessButton)
        .help(title)
    }

    private func empty(_ origin: UsageOrigin) -> some View {
        let tracked = !QuotaMenuData.trackedGroups(snapshot: model.snapshot, settings: model.settings, origin: origin).isEmpty
        return VStack(alignment: .leading, spacing: 5) {
            Text(l.text("No tracked quotas to show", "暂无可显示的跟踪配额"))
                .font(.subheadline.weight(.semibold))
            Text(tracked ? l.text("Choose providers in Menu bar settings.", "请在菜单栏设置中选择要显示的服务商。")
                : l.text("No tracked quotas were reported for \(origin.title(l)).", "\(origin.title(l)) 暂无已跟踪的配额。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }

    @ViewBuilder
    private func contents(_ groups: [QuotaMenuGroup], now: Date) -> some View {
        let detailed = settings.density == .detailed
        let rows = groups.flatMap(\.rows)
        let naturalHeight = 14 + rows.reduce(0) { $0 + (detailed ? 49 + $1.status.windows.count * 39 : 42) }
        let limit = 390
        if naturalHeight > limit {
            ScrollView { accountList(groups, now: now) }.frame(height: CGFloat(limit))
        } else {
            accountList(groups, now: now)
        }
    }

    private func accountList(_ groups: [QuotaMenuGroup], now: Date) -> some View {
        VStack(spacing: 2) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                let reorder = settings.order == .configured && groups.count > 1
                HStack(alignment: .top, spacing: 2) {
                    if reorder {
                        orderHandle(group.provider, index: index, groups: groups)
                    }
                    VStack(spacing: 1) {
                        ForEach(group.rows) { account in accountRow(account, now: now) }
                    }
                }
                .background(dropTarget == group.provider ? palette.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .dropDestination(for: String.self, isEnabled: reorder) { items, _ in
                    dropTarget = nil
                    guard let values = items.first, items.count == 1,
                          values.hasPrefix(dragPrefix), let provider = Provider(rawValue: String(values.dropFirst(dragPrefix.count))),
                          groups.contains(where: { $0.provider == provider }) else { return }
                    move(provider, toward: group.provider)
                }
                .onDropSessionUpdated { session in
                    guard reorder, session.localSession != nil else { return }
                    switch session.phase {
                    case .entering, .active: dropTarget = group.provider
                    default:
                        if dropTarget == group.provider { dropTarget = nil }
                    }
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
    }

    private var dragPrefix: String { "clis-quota-order-" + dragToken.uuidString + "/" }

    private func orderHandle(_ provider: Provider, index: Int, groups: [QuotaMenuGroup]) -> some View {
        let title = l.text("Reorder \(provider.name)", "调整 \(provider.name) 的顺序")
        return Image(systemName: "line.3.horizontal")
            .font(.system(size: 10, weight: .medium)).foregroundStyle(.tertiary)
            .frame(width: 18, height: 40)
            .contentShape(Rectangle())
            .draggable(dragPrefix + provider.rawValue)
            .help(title)
            .accessibilityLabel(title)
            .accessibilityAdjustableAction { direction in
                let target: Int
                switch direction {
                case .increment: target = index - 1
                case .decrement: target = index + 1
                @unknown default: return
                }
                if groups.indices.contains(target) { move(provider, toward: groups[target].provider) }
            }
    }

    private func move(_ provider: Provider, toward target: Provider) {
        guard provider != target else { return }
        closeDetails()
        model.modifySettings { $0.moveMenuBarProvider(provider, toward: target) }
    }

    private func accountRow(_ row: QuotaMenuAccount, now: Date) -> some View {
        let selected = selection == row.id
        return Button {
            if selected { closeDetails() }
            else { selection = row.id }
        } label: {
            if settings.density == .compact { compactRow(row, now: now, selected: selected) }
            else { detailedRow(row, now: now, selected: selected) }
        }
        .buttonStyle(.plain)
        .accountRenameMenu(model: model, provider: row.status.provider, profileID: row.profileID,
                           name: row.label ?? row.status.provider.name, enabled: row.canRename)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selected ? l.text("Hide quota details", "隐藏配额详情") : l.text("Show quota details beside the menu", "在菜单旁显示配额详情"))
        .background(selected ? palette.panel : .clear, in: RoundedRectangle(cornerRadius: 8))
        .background {
            QuotaFlyoutAnchor(flyout: flyout, present: { anchor in
                flyout.show(at: anchor, account: row, language: l, measure: .used, preference: settings.quotaWindowPreference, now: now,
                            colorScheme: colorScheme, logoStyle: model.settings.providerLogoStyle, surface: model.settings.appearance(for: .menu), close: closeDetails,
                            reset: row.host == .local ? row.codex.map { account in { beginReset(account) } } : nil,
                            activate: (row.host == .local ? row.codex : nil).flatMap { account in
                                account.isSelected ? nil : { closeDetails(); model.useCodexQuotaAccount(account) }
                            }, rename: row.canRename ? { renameAccount(row) } : nil,
                            chooseHost: accountHostChoice(row))
            }, selected: selected)
        }
    }

    private func compactRow(_ row: QuotaMenuAccount, now: Date, selected: Bool) -> some View {
        let account = row.status
        return HStack(spacing: 7) {
            ProviderMark(provider: account.provider, size: 23)
            accountName(row)
            Spacer(minLength: 3)
            if let primary = QuotaMenuData.primaryWindow(account, now: now, preference: settings.quotaWindowPreference),
               let allowance = QuotaMenuData.planWindow(account, now: now, preference: settings.quotaWindowPreference) {
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 6) {
                        ProgressView(value: MenuBarMeasure.used.fraction(for: primary))
                            .progressViewStyle(.linear).controlSize(.small)
                            .tint(quotaColor(primary, provider: account.provider))
                            .frame(width: 35).accessibilityHidden(true)
                        Text(text.percentage(primary, measure: .used))
                            .font(.subheadline.weight(.semibold).monospacedDigit()).fixedSize()
                            .help(l.quotaTitle(primary.name))
                            .accessibilityLabel(l.quotaTitle(primary.name) + " · " + MenuBarMeasure.used.title(l) + " " + text.percentage(primary, measure: .used))
                    }
                    let remaining = text.remaining(allowance)
                    let period = allowance.isFiveHour ? l.text("5h", "5 小时") : l.quotaTitle(allowance.name)
                    Text(period + " · " + remaining)
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        .help(l.quotaTitle(allowance.name) + " · " + remaining)
                }
            }
            detailArrow(selected)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .frame(minHeight: 40)
        .contentShape(Rectangle())
    }

    private func detailedRow(_ row: QuotaMenuAccount, now: Date, selected: Bool) -> some View {
        let account = row.status
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                ProviderMark(provider: account.provider, size: 23)
                accountName(row)
                Spacer(minLength: 3)
                detailArrow(selected)
            }
            let windows = QuotaMenuData.orderedWindows(account, now: now, preference: settings.quotaWindowPreference)
            ForEach(Array(windows.enumerated()), id: \.offset) { _, period in
                QuotaPeriodRow(quota: period, provider: account.provider, language: l, measure: .used, now: now)
            }
            .padding(.leading, 30)
        }
        .padding(7)
        .contentShape(Rectangle())
    }

    private func accountName(_ row: QuotaMenuAccount) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.label ?? row.status.provider.name).font(.subheadline.weight(.semibold)).lineLimit(1)
            let details = [row.label == nil ? nil : row.status.provider.name, row.status.planName,
                           model.menuPlanHost == .all ? row.host.title(l) : nil]
                .compactMap { $0 }.filter { !$0.isEmpty }
            if !details.isEmpty {
                Text(details.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .layoutPriority(1)
    }

    private func detailArrow(_ selected: Bool) -> some View {
        Image(systemName: selected ? "chevron.left.circle.fill" : "chevron.left")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(selected ? palette.accent : Color.secondary)
            .frame(width: 13)
            .accessibilityHidden(true)
    }

    private var commands: some View {
        HStack(spacing: 10) {
            command(l.text("Open dashboard", "打开仪表盘"), icon: "chart.xyaxis.line") { open(.overview) }
            Spacer(minLength: 2)
            command(l.text("Quit", "退出"), icon: "power") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
    }

    private func command(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.caption.weight(.medium))
        }
        .buttonStyle(.borderless)
    }

    private func closeDetails() {
        selection = nil
        flyout.dismiss()
    }

    private func accountHostChoice(_ row: QuotaMenuAccount) -> ((UsageOrigin) -> Void)? {
        guard model.menuPlanHost == .all, let key = row.identityKey, row.availableHosts.count > 1 else { return nil }
        return { origin in
            closeDetails()
            model.chooseQuotaAccountHost(key: key, origin: origin)
        }
    }

    private func renameAccount(_ row: QuotaMenuAccount) {
        closeDetails()
        model.renameAccount(provider: row.status.provider, profileID: row.profileID,
                            name: row.label ?? row.status.provider.name)
    }

    private func beginReset(_ account: CodexAccountQuota) {
        guard !isReviewingReset else { return }
        closeDetails()
        isReviewingReset = true
        Task {
            defer { isReviewingReset = false }
            await model.reviewCodexReset(account)
        }
    }

    private func open(_ page: DashboardPage) {
        closeDetails()
        model.page = page
        model.showDashboard(using: openWindow)
    }

    private func openSettings(_ section: SettingsPage) {
        model.settingsPage = section
        open(.settings)
    }

    private func preference<Value>(_ keyPath: WritableKeyPath<MenuBarPreferences, Value>) -> Binding<Value> {
        Binding(get: { model.settings.menuBar[keyPath: keyPath] }, set: { value in
            model.modifySettings { $0.menuBar[keyPath: keyPath] = value }
        })
    }
}
