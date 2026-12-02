import SwiftUI

struct AdaptiveCardColumns: Layout {
    let minimumCardWidth: CGFloat
    var maximumColumns: Int = .max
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
        let columns = max(1, Int(min(fit, CGFloat(min(maximumColumns, subviews.count)))))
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
