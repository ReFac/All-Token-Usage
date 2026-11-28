import SwiftUI
import UsageCore

struct DashboardQuotaPanel: View {
    let model: UsageAppModel
    let accounts: [QuotaMenuAccount]
    @Binding var measure: MenuBarMeasure
    private var language: AppLanguage { model.language }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(language.text("Coding plan quota", "编程套餐配额")).font(.headline)
                Text(language.text("This Mac", "本机")).font(.caption).foregroundStyle(.secondary)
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
                QuotaCardColumns {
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
                }
                Spacer(minLength: 0)
                if let plan = account.planName {
                    Text(plan).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(plan)
                }
            }
            ForEach(Array(account.windows.enumerated()), id: \.offset) { _, quota in
                QuotaPeriodRow(quota: quota, provider: account.provider, language: language,
                               measure: measure, now: .now, showsLimit: true)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.36), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct QuotaCardColumns: Layout {
    private let minimumCardWidth: CGFloat = 273
    private let spacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? minimumCardWidth
        let layout = arrange(width: width, subviews: subviews)
        return CGSize(width: width, height: layout.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrange(width: bounds.width, subviews: subviews)
        let cardProposal = ProposedViewSize(width: layout.cardWidth, height: nil)
        for (subview, position) in zip(subviews, layout.positions) {
            subview.place(at: CGPoint(x: bounds.minX + position.x, y: bounds.minY + position.y),
                          anchor: .topLeading, proposal: cardProposal)
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (height: CGFloat, cardWidth: CGFloat, positions: [CGPoint]) {
        let fit = (max(0, width) + spacing) / (minimumCardWidth + spacing)
        let columns = max(1, Int(min(fit, CGFloat(subviews.count))))
        let cardWidth = (width - CGFloat(columns - 1) * spacing) / CGFloat(columns)
        let proposal = ProposedViewSize(width: cardWidth, height: nil)
        var heights = Array(repeating: CGFloat.zero, count: columns)
        var positions: [CGPoint] = []
        for card in subviews {
            let column = heights.indices.min { heights[$0] < heights[$1] } ?? 0
            positions.append(CGPoint(x: CGFloat(column) * (cardWidth + spacing), y: heights[column]))
            heights[column] += card.sizeThatFits(proposal).height + spacing
        }
        return (max(0, (heights.max() ?? 0) - spacing), cardWidth, positions)
    }
}
