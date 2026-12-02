import SwiftUI
import UsageCore

enum DashboardSectionSpan: Equatable, Sendable {
    case automaticHalf, half, full

    init(section: DashboardSectionID, width: DashboardSectionWidth?) {
        switch width {
        case .half: self = .half
        case .full: self = .full
        case nil: self = section.defaultWidth == .half ? .automaticHalf : .full
        }
    }
}

struct DashboardSectionLayout: Layout {
    let columns: DashboardLayoutColumns
    let spacing: CGFloat
    var spans: [DashboardSectionSpan] = []

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 760
        let frames = frames(at: width, subviews: subviews)
        return CGSize(width: width, height: frames.lazy.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(at: bounds.width, subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(width: frame.width, height: nil))
        }
    }

    private func frames(at width: CGFloat, subviews: Subviews) -> [CGRect] {
        let children = subviews.indices.map { spans.indices.contains($0) ? spans[$0] : .full }
        return frames(at: width, spans: children) { index, cardWidth in
            subviews[index].sizeThatFits(ProposedViewSize(width: cardWidth, height: nil)).height
        }
    }

    func frames(at width: CGFloat, spans: [DashboardSectionSpan], height: (Int, CGFloat) -> CGFloat) -> [CGRect] {
        let columnWidth = max(0, (width - spacing) / 2)
        let minimum: CGFloat = columns == .double ? 340 : 365
        let fitsTwo = columns != .single && columnWidth >= minimum
        var left: CGFloat = 0
        var right: CGFloat = 0

        return spans.enumerated().map { index, span in
            let neighborFits = (index > 0 && spans[index - 1] != .full)
                || (index + 1 < spans.count && spans[index + 1] != .full)
            let half = fitsTwo && (span == .half || span == .automaticHalf && neighborFits)
            let cardWidth = half ? columnWidth : width
            let cardHeight = height(index, cardWidth)
            let y = half ? min(left, right) : max(left, right)
            let x = half && right < left ? columnWidth + spacing : 0
            if !half || x == 0 { left = y + cardHeight + spacing }
            if !half || x > 0 { right = y + cardHeight + spacing }
            return CGRect(x: x, y: y, width: cardWidth, height: cardHeight)
        }
    }
}
