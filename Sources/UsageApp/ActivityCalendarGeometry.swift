import SwiftUI

struct ActivityCalendarGeometry: Equatable {
    let weeks: Int
    let headerHeight: CGFloat
    let rowHeight: CGFloat
    let rowGap: CGFloat

    private let columnWidth: CGFloat
    private let columnGap: CGFloat
    private var columnStride: CGFloat { columnWidth + columnGap }
    private var rowStride: CGFloat { rowHeight + rowGap }

    init(width: CGFloat, weeks: Int, headerHeight: CGFloat, rowHeight: CGFloat, rowGap: CGFloat, maximumColumnGap: CGFloat) {
        self.weeks = max(1, weeks)
        self.headerHeight = headerHeight
        self.rowHeight = rowHeight
        self.rowGap = rowGap

        let width = max(0, width)
        let average = width / CGFloat(self.weeks)
        let gap = min(maximumColumnGap, average * 0.23)
        columnGap = gap
        columnWidth = (width - CGFloat(self.weeks - 1) * gap) / CGFloat(self.weeks)
    }

    func frame(at index: Int) -> CGRect {
        CGRect(x: CGFloat(index / 7) * columnStride, y: headerHeight + CGFloat(index % 7) * rowStride,
               width: columnWidth, height: rowHeight)
    }

    func index(at point: CGPoint) -> Int? {
        guard columnStride > 0, rowStride > 0, point.x >= 0, point.y >= headerHeight else { return nil }
        let column = Int(point.x / columnStride)
        let row = Int((point.y - headerHeight) / rowStride)
        guard column < weeks, row < 7 else { return nil }
        let index = column * 7 + row
        return frame(at: index).contains(point) ? index : nil
    }
}
