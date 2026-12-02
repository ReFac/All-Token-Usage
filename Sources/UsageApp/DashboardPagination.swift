import SwiftUI
import UsageCore

struct DashboardPagination {
    static let pageSize = 10
    let pages: Int
    let index: Int
    let range: Range<Int>

    init(count: Int, selected: Int) {
        let size = Self.pageSize
        pages = max(1, (count + size - 1) / size)
        index = min(max(0, selected), pages - 1)
        range = (index * size)..<min((index + 1) * size, count)
    }
}

struct DashboardPageControls: View {
    let pagination: DashboardPagination
    @Binding var page: Int
    let language: AppLanguage

    var body: some View {
        let current = pagination.index + 1
        let total = pagination.pages
        HStack(spacing: 6) {
            Button(language.text("Previous page", "上一页"), systemImage: "chevron.left") {
                page = pagination.index - 1
            }
            .disabled(current == 1)
            Text(language.text("Page \(current) of \(total)", "第 \(current) / \(total) 页"))
                .foregroundStyle(.secondary).monospacedDigit().fixedSize()
            Button(language.text("Next page", "下一页"), systemImage: "chevron.right") {
                page = pagination.index + 1
            }
            .disabled(current == total)
        }
        .font(.caption)
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }
}

func displayedOrder<T: Comparable>(_ left: T?, _ right: T?, descending: Bool) -> ComparisonResult {
    switch (left, right) {
    case (nil, nil): .orderedSame
    case (nil, _): .orderedDescending
    case (_, nil): .orderedAscending
    case let (left?, right?):
        if left == right { .orderedSame }
        else if descending ? left > right : left < right { .orderedAscending }
        else { .orderedDescending }
    }
}
