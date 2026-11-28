import SwiftUI
import UsageCore

struct DashboardQuotaPanel: View {
    let accounts: [AccountStatus]
    let language: AppLanguage

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(language.text("Coding plan quota remaining", "编程套餐剩余配额")).font(.headline)
                Spacer()
                Text(language.text("This Mac", "本机")).font(.caption).foregroundStyle(.secondary)
            }
            if accounts.isEmpty {
                Text(language.text("No quota windows have been reported.", "暂无已报告的配额周期。"))
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 273), alignment: .topLeading)], alignment: .leading, spacing: 12) {
                    ForEach(accounts) { account in
                        quotaCard(account)
                    }
                }
            }
        }
        .dashboardPanel()
    }

    private func quotaCard(_ account: AccountStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProviderMark(provider: account.provider, size: 19)
                Text(account.provider.name).font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                if let plan = account.planName {
                    Text(plan).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(plan)
                }
            }
            ForEach(Array(account.windows.enumerated()), id: \.offset) { _, quota in
                quotaRow(quota, provider: account.provider)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.36), in: RoundedRectangle(cornerRadius: 8))
    }

    private func quotaRow(_ quota: QuotaWindow, provider: Provider) -> some View {
        let name = language.quotaTitle(quota.name)
        let percent = (quota.remainingPercent / 100).formatted(.percent.precision(.fractionLength(0...1)).locale(language.locale))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(name).font(.caption.weight(.medium)).lineLimit(1).help(name)
                Spacer(minLength: 4)
                Text(percent).font(.caption.monospacedDigit().weight(.semibold))
                    .accessibilityLabel(language.text("\(percent) remaining", "剩余 \(percent)"))
            }
            ProgressView(value: quota.remainingPercent, total: 100)
                .tint(providerColor(provider)).accessibilityHidden(true)
            if let amount = quota.remainingAmount, amount.isFinite, amount >= 0 {
                let text = absoluteAmount(amount, limit: quota.limitAmount, unit: quota.unit)
                Text(language.text("\(text) remaining", "剩余 \(text)"))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let reset = quota.resetsAt {
                let date = reset.formatted(.dateTime.month(.abbreviated).day().hour().minute().locale(language.locale))
                Text(language.text("Resets \(date)", "\(date) 重置"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func absoluteAmount(_ amount: Double, limit: Double?, unit: String?) -> String {
        let number = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...3)).locale(language.locale)
        let total = limit.flatMap { $0.isFinite && $0 > 0 ? $0.formatted(number) : nil }
        let counts = [amount.formatted(number), total].compactMap { $0 }.joined(separator: " / ")
        let suffix: String? = switch unit?.lowercased() {
        case "requests": language.text("requests", "次请求")
        case "tokens": "Token"
        case "credits": language.text("credits", "额度")
        default: unit
        }
        return [counts, suffix].compactMap { $0 }.joined(separator: " ")
    }
}
