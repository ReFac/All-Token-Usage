import SwiftUI

struct WidgetTrend: View {
    enum PlotStyle { case line, bars }

    let points: [WidgetDayPoint]
    let style: PlotStyle
    let palette: WidgetPalette

    var body: some View {
        Canvas { context, size in
            guard !points.isEmpty, size.width > 0, size.height > 0 else { return }
            let maximum = Double(max(1, points.compactMap(\.total).max() ?? 1))
            let bottom = size.height - 2
            var baseline = Path()
            baseline.move(to: CGPoint(x: 0, y: bottom))
            baseline.addLine(to: CGPoint(x: size.width, y: bottom))
            context.stroke(baseline, with: .color(palette.track), lineWidth: 1)
            switch style {
            case .bars:
                let stride = size.width / CGFloat(points.count)
                let width = stride * 0.72
                for (index, point) in points.enumerated() {
                    guard let total = point.total, total > 0 else { continue }
                    let height = max(1, bottom * Double(total) / maximum)
                    let rect = CGRect(x: (CGFloat(index) + 0.5) * stride - width / 2,
                                      y: bottom - height, width: width, height: height)
                    let radius = min(width / 2, height, 2)
                    let outline = UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius)
                    context.fill(outline.path(in: rect),
                                 with: .color(palette.accent.opacity(index == points.count - 1 ? 1 : 0.73)))
                }
            case .line:
                let stride = (size.width - 5) / CGFloat(max(1, points.count - 1))
                let vertices = points.enumerated().compactMap { index, point -> CGPoint? in
                    guard let total = point.total else { return nil }
                    return CGPoint(x: 2.5 + CGFloat(index) * stride, y: bottom - (bottom - 4) * Double(total) / maximum)
                }
                guard let first = vertices.first, let last = vertices.last else { return }
                if vertices.count > 1 {
                    var line = Path()
                    line.addLines(vertices)
                    var area = line
                    area.addLine(to: CGPoint(x: last.x, y: bottom))
                    area.addLine(to: CGPoint(x: first.x, y: bottom))
                    area.closeSubpath()
                    context.fill(area, with: .linearGradient(
                        Gradient(colors: [palette.accent.opacity(0.24), palette.accent.opacity(0.03)]),
                        startPoint: .zero, endPoint: CGPoint(x: 0, y: bottom)))
                    context.stroke(line, with: .color(palette.accent),
                                   style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                }
                context.fill(Path(ellipseIn: CGRect(x: last.x - 2.4, y: last.y - 2.4, width: 4.8, height: 4.8)),
                             with: .color(palette.accent))
            }
        }
        .widgetAccentable()
    }
}

struct WidgetCalendar: View {
    let points: [WidgetDayPoint]
    let palette: WidgetPalette
    let language: WidgetLanguage
    var hourly = false

    var body: some View {
        Canvas { context, size in
            guard let first = points.first, size.width > 0, size.height > 12 else { return }
            let calendar = Calendar.current
            let weekday = calendar.component(.weekday, from: first.date)
            let padding = hourly ? 0 : (weekday - calendar.firstWeekday + 7) % 7
            let rows = hourly ? 4 : 7
            let columns = max(1, (points.count + padding + rows - 1) / rows)
            let gap: CGFloat = 2
            let cellHeight = min(hourly ? 28 : 16, (size.height - 12 - CGFloat(rows - 1) * gap) / CGFloat(rows))
            let columnWidth = (size.width - CGFloat(columns - 1) * gap) / CGFloat(columns)
            let cell = min(cellHeight, columnWidth)
            guard cell >= 1 else { return }
            let stride = cell + gap
            let maximum = Double(max(1, points.compactMap(\.total).max() ?? 1))
            var month: Int?
            var lastLabel: CGFloat = -32
            for (index, day) in points.enumerated() {
                let ordinal = index + padding
                let x = CGFloat(ordinal / rows) * (hourly ? columnWidth + gap : stride)
                let y = 12 + CGFloat(ordinal % rows) * stride
                let dayMonth = calendar.component(.month, from: day.date)
                if (hourly ? ordinal % rows == 0 : dayMonth != month), x - lastLabel >= 30 {
                    let monthText = hourly ? day.date.formatted(.dateTime.hour().locale(language.locale))
                        : day.date.formatted(.dateTime.month(.abbreviated).locale(language.locale))
                    context.draw(Text(monthText).font(.system(size: 8, weight: .medium)).foregroundStyle(palette.secondary),
                                 at: CGPoint(x: x, y: 0), anchor: .topLeading)
                    lastLabel = x
                    month = dayMonth
                }

                let rect = CGRect(x: x, y: y, width: hourly ? columnWidth : cell, height: cell)
                let color: Color
                if day.events == 0 { color = palette.track }
                else {
                    let intensity = pow(Double(day.total ?? 0) / maximum, 0.45)
                    color = palette.accent.opacity(0.23 + 0.77 * intensity)
                }
                context.fill(Path(roundedRect: rect, cornerRadius: min(2.4, cell * 0.23)), with: .color(color))
            }
        }
        .widgetAccentable()
    }
}
