import Foundation

/// Each detailed group uses one slot for its heading and one per window.
public struct WidgetQuotaList {
    public struct Group {
        public let account: UsageWidgetAccount
        public let windows: [UsageWidgetWindow]
    }

    public let groups: [Group]
    public let hiddenCount: Int

    public init(accounts: [UsageWidgetAccount], now: Date, slots: Int, detailed: Bool) {
        let tracked = accounts.filter { !$0.windows.isEmpty }
        let accountSlots = max(1, detailed ? slots / 2 : slots)
        let visible = tracked.prefix(accountSlots)
        var counts = Array(repeating: 1, count: visible.count)
        if detailed {
            var spareSlots = slots - 2 * visible.count
            while spareSlots > 0 {
                let previous = spareSlots
                for index in counts.indices where spareSlots > 0 && counts[index] < visible[index].windows.count {
                    counts[index] += 1
                    spareSlots -= 1
                }
                if previous == spareSlots { break }
            }
        }
        groups = zip(visible, counts).map { account, count in
            // Preserve the preferred period order when a window expires between app snapshots.
            let ordered = account.windows.sorted {
                ($0.resetsAt ?? .distantFuture) > now && ($1.resetsAt ?? .distantFuture) <= now
            }
            return Group(account: account, windows: Array(ordered.prefix(count)))
        }
        hiddenCount = detailed ? tracked.reduce(0) { $0 + $1.windows.count } - counts.reduce(0, +) : tracked.count - visible.count
    }
}
