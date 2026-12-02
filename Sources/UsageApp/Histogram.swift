import SwiftUI

enum Histogram {
    static func bar(left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat) -> CGRect {
        let span = max(0, right - left)
        let gap = min(8, span * 0.27)
        return CGRect(x: left + gap / 2, y: top, width: span - gap, height: max(0, bottom - top))
    }

    static func outline(_ bar: CGRect) -> Path {
        let radius = min(5, bar.width * 0.24, bar.height)
        return UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius).path(in: bar)
    }
}
