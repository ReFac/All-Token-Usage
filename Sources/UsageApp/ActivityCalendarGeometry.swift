import SwiftUI

struct ActivityCalendarGeometry: Equatable {
    let weeks: Int
    let headerHeight: CGFloat
    let rowHeight: CGFloat
    let rowGap: CGFloat
    var height: CGFloat { headerHeight + 7 * rowHeight + 6 * rowGap }

    private let columnWidth: CGFloat
    private let columnGap: CGFloat
    private var columnStride: CGFloat { columnWidth + columnGap }
    private var rowStride: CGFloat { rowHeight + rowGap }

    init(width: CGFloat, weeks: Int, headerHeight: CGFloat, rowHeight: CGFloat, rowGap: CGFloat,
         maximumColumnGap: CGFloat, square: Bool = false) {
        self.weeks = max(1, weeks)
        self.headerHeight = headerHeight
        let width = max(0, width)
        let average = width / CGFloat(self.weeks)
        let gap = min(maximumColumnGap, average * 0.23)
        let cell = (width - CGFloat(self.weeks - 1) * gap) / CGFloat(self.weeks)
        columnGap = gap
        columnWidth = cell
        self.rowHeight = square ? cell : rowHeight
        self.rowGap = square ? gap : rowGap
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

enum ActivityCalendarSpan {
    static let weekdayWidth: CGFloat = 16
    static let tileSize: CGFloat = 13
    static let gap: CGFloat = 3

    static func firstVisibleDay(width: CGFloat, earliest: Date, today: Date, calendar: Calendar) -> Date {
        let weeks = max(1, Int((max(0, width) + gap) / (tileSize + gap)))
        guard let currentWeek = calendar.dateInterval(of: .weekOfYear, for: today)?.start,
              let first = calendar.date(byAdding: .weekOfYear, value: 1 - weeks, to: currentWeek)
        else { return earliest }
        return max(earliest, first)
    }
}
