import Foundation
import Testing
@testable import UsageCore

@Test func cursorReportsSeparatePlanAndModelQuotas() {
    let periods = AccountProbe.parseCursor([
        "billingCycleStart": "2026-11-28T10:00:00Z",
        "billingCycleEnd": "2026-11-28T15:00:00Z",
        "individualUsage": [
            "plan": ["enabled": true, "autoPercentUsed": 11, "apiPercentUsed": 28, "totalPercentUsed": 33],
            "onDemand": ["enabled": true, "limit": 200, "used": 50],
        ],
    ])
    #expect(periods.map(\.name) == ["Cursor Models", "Other Models", "Plan", "On-demand limit"])
    #expect(periods.map(\.usedPercent) == [11, 28, 33, 25])
    #expect(periods.allSatisfy { $0.durationMinutes == 300 && $0.resetsAt != nil })
}

@Test func codexPreservesBothFiveHourAndWeeklyWindows() {
    let fiveHour = ["usedPercent": 18, "windowDurationMins": 300, "resetsAt": 1_800_018_000]
    let weekly = ["usedPercent": 35, "windowDurationMins": 10_080, "resetsAt": 1_800_604_800]
    let periods = AccountProbe.parseCodex([
        "rateLimits": ["limitId": "codex", "primary": fiveHour, "secondary": weekly],
        "rateLimitsByLimitId": ["codex": ["limitId": "codex", "primary": weekly]],
    ])
    #expect(Set(periods.map(\.name)) == ["Five-hour limit", "Weekly limit"])
    #expect(Set(periods.compactMap(\.durationMinutes)) == [300, 10_080])
}
