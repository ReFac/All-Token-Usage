import SwiftUI
import UsageCore

struct DashboardQuotaPanel: View {
    let model: UsageAppModel
    let origin: UsageOrigin
    let accounts: [QuotaMenuAccount]
    @Binding var measure: MenuBarMeasure
    private var language: AppLanguage { model.language }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(language.text("Coding plan quota", "编程套餐配额")).font(.headline)
                Text(origin.title(language)).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !accounts.isEmpty {
                    Picker(language.text("Quota highlight", "配额高亮"), selection: $measure) {
                        ForEach(MenuBarMeasure.allCases) { value in Text(value.title(language)).tag(value) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize().controlSize(.small)
                }
            }
            if accounts.isEmpty {
                Text(language.text("No quota windows have been reported.", "暂无已报告的配额周期。"))
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                AdaptiveCardColumns(minimumCardWidth: 273) {
                    ForEach(accounts) { account in
                        quotaCard(account)
                    }
                }
            }
        }
        .dashboardPanel()
    }

    private func quotaCard(_ row: QuotaMenuAccount) -> some View {
        let account = row.status
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProviderMark(provider: account.provider, size: 19)
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.provider.name).font(.subheadline.weight(.semibold))
                    if let name = row.label {
                        if row.canRename {
                            AccountRenameButton(model: model, provider: account.provider, profileID: row.profileID, name: name)
                                .font(.caption)
                        } else {
                            Text(name).font(.caption)
                        }
                    }
                    if origin == .all && row.availableHosts.count < 2 {
                        Text(row.host.title(language)).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if let plan = account.planName {
                    Text(plan).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(plan)
                }
            }
            if origin == .all, row.availableHosts.count > 1, let key = row.identityKey {
                QuotaAccountHostPicker(row: row, language: language) { selected in
                    model.chooseQuotaAccountHost(key: key, origin: selected)
                }
            }
            let windows = QuotaMenuData.orderedWindows(account, now: .now, preference: model.settings.menuBar.quotaWindowPreference)
            ForEach(Array(windows.enumerated()), id: \.offset) { _, quota in
                QuotaPeriodRow(quota: quota, provider: account.provider, language: language,
                               measure: measure, now: .now, showsLimit: true)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.36), in: RoundedRectangle(cornerRadius: 8))
    }
}
