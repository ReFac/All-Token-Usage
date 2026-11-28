import AppKit
import SwiftUI
import UsageCore

struct QuotaMenu: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.appPalette) private var palette
    @State private var compactSelection: Provider?
    @State private var collapsedDetails: Set<Provider> = []

    let model: UsageAppModel

    private var l: AppLanguage { model.language }
    private var settings: MenuBarPreferences { model.settings.menuBar }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            TimelineView(.periodic(from: .now, by: 60)) { context in
                let accounts = sortedAccounts(now: context.date)
                if accounts.isEmpty {
                    empty
                } else {
                    ViewThatFits(in: .vertical) {
                        accountList(accounts, now: context.date).fixedSize(horizontal: false, vertical: true)
                        ScrollView {
                            accountList(accounts, now: context.date)
                        }
                    }
                    .frame(maxHeight: 390)
                }
            }
            Divider()
            commands
        }
        .frame(width: 344)
        .background(palette.canvas)
        .tint(palette.accent)
        .environment(\.locale, l.locale)
        .environment(\.providerLogoStyle, model.settings.providerLogoStyle)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 9) {
                Image(systemName: "gauge.with.dots.needle.50percent")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(l.text("Account quota", "账户配额"))
                        .font(.headline)
                    Text(todayUsage)
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                if model.isRefreshing {
                    ProgressView().controlSize(.mini)
                        .accessibilityLabel(l.text("Refreshing quota", "正在刷新配额"))
                } else {
                    Button { model.refresh() } label: {
                        Image(systemName: "arrow.clockwise")
                            .frame(width: 21, height: 20)
                    }
                    .buttonStyle(.borderless)
                    .help(l.text("Refresh usage and quota", "刷新用量与配额"))
                    .accessibilityLabel(l.text("Refresh usage and quota", "刷新用量与配额"))
                }
                Menu {
                    Picker(l.text("Sort", "排序"), selection: preference(\.order)) {
                        ForEach(MenuBarOrder.allCases, id: \.self) { order in Text(order.title(l)).tag(order) }
                    }
                } label: {
                    Label(l.text("Sort", "排序"), systemImage: "arrow.up.arrow.down")
                        .font(.caption.weight(.medium))
                }
                .fixedSize()
                .menuStyle(.borderlessButton)
                .help(l.text("Sort quotas", "配额排序"))
            }

            HStack(spacing: 8) {
                Picker(l.text("Quota percentage", "配额百分比"), selection: preference(\.measure)) {
                    ForEach(MenuBarMeasure.allCases, id: \.self) { measure in Text(measure.title(l)).tag(measure) }
                }
                Picker(l.text("Quota layout", "配额布局"), selection: preference(\.density)) {
                    ForEach(MenuBarDensity.allCases, id: \.self) { density in Text(density.title(l)).tag(density) }
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var measureTitle: String {
        settings.measure.title(l)
    }

    private var todayUsage: String {
        let total = MenuBarStatusLabel.todayTokens(model, compact: false)
        return l.text("\(total) tokens today", "今日 Token · \(total)")
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(l.text("No account quotas available", "暂无账户配额"))
                .font(.subheadline.weight(.semibold))
            Text(l.text("Manage accounts or choose which providers appear here.", "管理账户或选择要在此显示的服务商。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    private func accountList(_ accounts: [AccountStatus], now: Date) -> some View {
        VStack(spacing: 2) {
            ForEach(accounts) { account in
                let expanded = isExpanded(account.provider)
                VStack(alignment: .leading, spacing: 0) {
                    Button { toggle(account.provider) } label: {
                        accountSummary(account, now: now, expanded: expanded)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(expanded ? l.text("Hide quota windows", "隐藏配额周期")
                                               : l.text("Show quota windows", "显示配额周期"))
                    if expanded { limits(account, now: now) }
                }
                .background(expanded ? palette.panel : .clear, in: RoundedRectangle(cornerRadius: 9))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
    }

    private func accountSummary(_ account: AccountStatus, now: Date, expanded: Bool) -> some View {
        HStack(spacing: 7) {
            ProviderMark(provider: account.provider, size: 23)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.provider.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if let plan = account.planName, !plan.isEmpty {
                    Text(plan)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 3)
            if let quota = primaryWindow(account, now: now) {
                if let reset = quota.resetsAt {
                    Label(reset > now ? duration(reset.timeIntervalSince(now)) : l.text("Due", "待重置"), systemImage: "clock")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(resetTime(reset, now: now))
                        .accessibilityLabel(resetTime(reset, now: now))
                }
                bar(quota, provider: account.provider)
                    .frame(width: 37)
                Text(percent(quota))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .frame(minWidth: 41, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel(measureTitle + " " + percent(quota))
            } else {
                Text(account.message == "Cursor reports unlimited account quota."
                    ? l.text("Unlimited", "不限量") : l.text("Unavailable", "不可用"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 12)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }

    private func limits(_ account: AccountStatus, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let updated = account.checkedAt {
                Text(updatedText(updated, now: now))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if account.windows.isEmpty {
                Text(account.message.map(l.accountNote) ?? l.text("No quota windows reported.", "服务商尚未提供配额周期。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(Array(account.windows.enumerated()), id: \.offset) { _, quota in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(l.quotaTitle(quota.name))
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if let reset = quota.resetsAt {
                                Text(resetTime(reset, now: now))
                                    .font(.caption2).foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Text(percent(quota))
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .frame(minWidth: 36, alignment: .trailing)
                                .accessibilityLabel(measureTitle + " " + percent(quota))
                        }
                        bar(quota, provider: account.provider)
                    }
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.top, 3)
        .padding(.bottom, 12)
    }

    private var commands: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                command(l.text("Dashboard", "面板"), icon: "chart.xyaxis.line") { open(.overview) }
                command(l.text("Sources", "数据源"), icon: "externaldrive.connected.to.line.below") { open(.sources) }
                Spacer(minLength: 2)
                command(l.text("Quit", "退出"), icon: "power") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
            HStack(spacing: 10) {
                command(l.text("Manage accounts", "管理账户"), icon: "person.crop.circle") { openSettings(.accounts) }
                command(l.text("Menu bar settings", "菜单栏设置"), icon: "gearshape") { openSettings(.menuBar) }
                Spacer(minLength: 2)
            }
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

    private func open(_ page: DashboardPage) {
        model.page = page
        openWindow(id: "dashboard")
        NSApp.activate()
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

    private func isExpanded(_ provider: Provider) -> Bool {
        settings.density == .detailed ? !collapsedDetails.contains(provider) : compactSelection == provider
    }

    private func toggle(_ provider: Provider) {
        withAnimation(.easeInOut(duration: 0.15)) {
            if settings.density == .compact {
                compactSelection = compactSelection == provider ? nil : provider
            } else if collapsedDetails.contains(provider) {
                collapsedDetails.remove(provider)
            } else {
                collapsedDetails.insert(provider)
            }
        }
    }

    private func sortedAccounts(now: Date) -> [AccountStatus] {
        let configuredOrder = Dictionary(uniqueKeysWithValues: model.settings.orderedProviders.enumerated().map { ($1, $0) })
        let selected = Set(settings.visibleProviders ?? model.settings.orderedProviders)
        return model.snapshot.accounts.filter {
            selected.contains($0.provider) && (settings.visibleProviders != nil || $0.executablePath != nil || !$0.windows.isEmpty || $0.planName != nil)
        }
            .sorted { left, right in
                switch settings.order {
                case .mostUsed:
                    let first = primaryWindow(left, now: now)?.usedPercent ?? -1
                    let second = primaryWindow(right, now: now)?.usedPercent ?? -1
                    if first != second { return first > second }
                case .nearestReset:
                    let first = nextReset(left, now: now)
                    let second = nextReset(right, now: now)
                    if first != second { return first < second }
                case .name:
                    let comparison = left.provider.name.localizedStandardCompare(right.provider.name)
                    if comparison != .orderedSame { return comparison == .orderedAscending }
                case .configured:
                    break
                }
                return configuredOrder[left.provider, default: .max] < configuredOrder[right.provider, default: .max]
            }
    }

    private func primaryWindow(_ account: AccountStatus, now: Date) -> QuotaWindow? {
        let active = account.windows.filter { $0.resetsAt.map { $0 > now } ?? true }
        return (active.isEmpty ? account.windows : active).max { $0.usedPercent < $1.usedPercent }
    }

    private func nextReset(_ account: AccountStatus, now: Date) -> Date {
        account.windows.compactMap(\.resetsAt).filter { $0 > now }.min() ?? .distantFuture
    }

    private func percent(_ quota: QuotaWindow) -> String {
        settings.measure.fraction(for: quota).formatted(.percent.precision(.fractionLength(0...1)).locale(l.locale))
    }

    private func bar(_ quota: QuotaWindow, provider: Provider) -> some View {
        GeometryReader { geometry in
            Capsule().fill(.quaternary)
                .overlay(alignment: .leading) {
                    Capsule().fill(quotaColor(quota, provider: provider))
                        .frame(width: geometry.size.width * settings.measure.fraction(for: quota))
                }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }

    private func resetTime(_ date: Date, now: Date) -> String {
        guard date > now else { return l.text("Reset due", "等待重置") }
        let interval = duration(date.timeIntervalSince(now))
        return l.text("Resets in \(interval)", "\(interval)后重置")
    }

    private func updatedText(_ date: Date, now: Date) -> String {
        let age = now.timeIntervalSince(date)
        if age < 60 { return l.text("Updated just now", "刚刚更新") }
        let interval = duration(age)
        return l.text("Updated \(interval) ago", "\(interval)前更新")
    }

    private func duration(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(1, Int(ceil(seconds / 60)))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        let days = hours / 24
        if days > 0 {
            let remainder = hours % 24
            return remainder == 0 ? l.text("\(days)d", "\(days)天")
                : l.text("\(days)d \(remainder)h", "\(days)天 \(remainder)小时")
        }
        if hours > 0 {
            return minutes == 0 ? l.text("\(hours)h", "\(hours)小时")
                : l.text("\(hours)h \(minutes)m", "\(hours)小时 \(minutes)分")
        }
        return l.text("\(minutes)m", "\(minutes)分钟")
    }
}
