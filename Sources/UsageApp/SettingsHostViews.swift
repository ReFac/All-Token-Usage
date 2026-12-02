import SwiftUI
import UsageCore

struct SettingsHostPicker: View {
    @Bindable var model: UsageAppModel

    var body: some View {
        let l = model.language
        HStack(spacing: 8) {
            Picker(l.text("Host", "主机"), selection: $model.settingsHost) {
                ForEach(model.settingsHosts, id: \.self) { origin in
                    Text(origin.title(l)).lineLimit(1).tag(origin)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 246, alignment: .trailing)
            .fixedSize(horizontal: false, vertical: true)
            if model.settingsHost != .local {
                Button {
                    model.refreshHostSettings(origin: model.settingsHost)
                } label: {
                    Label(l.text("Refresh host details", "刷新主机详情"), systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
                .help(l.text("Refresh host details", "刷新主机详情"))
                .disabled(model.isRefreshing)
            }
        }
    }
}

struct SettingsHostAvailability: View {
    let model: UsageAppModel
    let origin: UsageOrigin

    var body: some View {
        let l = model.language
        let selectedHosts = model.settingsHosts.compactMap { item -> String? in
            guard case .remote(let host) = item, origin.includes(host) else { return nil }
            return host
        }
        if let message = model.checkRefreshMessage {
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
        ForEach(selectedHosts, id: \.self) { host in
            if let notice = notice(for: host, language: l) {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(host).font(.caption.weight(.semibold))
                        Text(notice).font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "externaldrive.badge.exclamationmark").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .dashboardPanel()
            }
        }
    }

    private func notice(for host: String, language: AppLanguage) -> String? {
        if model.snapshot.remoteHostSettings[host] == nil {
            return language.text("Host details are unavailable. Refresh the host or update its SSH collector.",
                                 "暂时无法读取主机详情。请刷新主机或更新其 SSH 采集器。")
        }
        if model.snapshot.remoteHostSettingsErrors[host] != nil {
            return language.text("Could not refresh this host. Showing its last reading.",
                                 "无法刷新此主机，正在显示上次读取的数据。")
        }
        return nil
    }
}

struct HostedSettingsAccountRow: View {
    let model: UsageAppModel
    let account: HostedAccount

    private var l: AppLanguage { model.language }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let name = account.label, account.canRename, model.snapshot.showsAccountNames(for: account.provider) {
                    AccountRenameButton(model: model, provider: account.provider, profileID: account.profileID, name: name)
                        .font(.subheadline.weight(.medium))
                } else {
                    Text(account.label ?? account.provider.name).font(.subheadline.weight(.medium))
                }
                Spacer(minLength: 5)
                if account.availableHosts.count > 1, let identity = account.identityKey {
                    Menu {
                        ForEach(account.availableHosts, id: \.self) { host in
                            Button {
                                model.chooseQuotaAccountHost(key: identity, origin: host)
                            } label: {
                                if host == account.host {
                                    Label(host.title(l), systemImage: "checkmark")
                                } else {
                                    Text(host.title(l))
                                }
                            }
                        }
                    } label: {
                        Label(account.host.title(l), systemImage: "externaldrive")
                            .labelStyle(.titleAndIcon)
                    }
                    .menuStyle(.borderlessButton)
                    .controlSize(.small)
                    .fixedSize()
                    .help(l.text("Choose which host reports this account", "选择此账户的用量来源主机"))
                } else {
                    Label(account.host.title(l), systemImage: "externaldrive")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let plan = account.status.planName {
                Text(plan).font(.caption).foregroundStyle(.secondary)
            }
            if !model.settings.showsCLIQuota(account.provider, on: account.host) {
                Text(l.text("Quota hidden for this host", "已隐藏此主机的配额"))
                    .font(.caption).foregroundStyle(.secondary)
            } else if account.status.windows.isEmpty {
                Text(account.status.message.map(l.accountNote)
                     ?? l.text("Account quota unavailable", "暂无账户配额数据"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                let windows = QuotaMenuData.orderedWindows(account.status, now: .now, preference: model.settings.menuBar.quotaWindowPreference)
                ForEach(windows) { window in
                    HostedSettingsQuotaBar(model: model, provider: account.provider, window: window)
                }
            }
            if let date = account.status.checkedAt {
                HStack(spacing: 4) {
                    Text(l.text("Checked", "检测于"))
                    Text(date, format: .dateTime.month(.abbreviated).day().hour().minute())
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

struct HostedSettingsQuotaBar: View {
    let model: UsageAppModel
    let provider: Provider
    let window: QuotaWindow

    var body: some View {
        let l = model.language
        let measure = model.settings.menuBar.measure
        let fraction = measure.fraction(for: window)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(l.quotaTitle(window.name)).fontWeight(.medium)
                Spacer(minLength: 2)
                Text(fraction, format: .percent.precision(.fractionLength(0...1))).monospacedDigit()
                Text(measure.title(l)).foregroundStyle(.secondary)
            }
            ProgressView(value: fraction).tint(quotaColor(window, provider: provider))
            if let reset = window.resetsAt {
                HStack(spacing: 4) {
                    Text(l.text("Resets", "重置于"))
                    Text(reset, format: .dateTime.month(.abbreviated).day().hour().minute())
                }
                .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
}
