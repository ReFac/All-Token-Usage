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

@Test func openCodePlanParsesCurrentAndConsoleMeters() {
    let date = "2026-11-29T09:00:00.000Z"
    let current = CodingPlanQuotaProbe.parseOpenCode([
        "usage": ["rolling": ["percent": 30, "resetsAt": date], "monthly": ["percent": 90]],
    ])
    #expect(current.windows.map(\.durationMinutes) == [300, 43_200])
    #expect(current.windows.map(\.usedPercent) == [30, 90])
    #expect(current.windows.first?.resetsAt == JSONFields.date(date))

    let console = CodingPlanQuotaProbe.parseOpenCode([
        "access": ["meters": ["fiveHour": ["usedMicroCents": "125", "limitMicroCents": "500"]]],
    ])
    #expect(console.windows.map(\.usedPercent) == [25])
}

@Test func kimiReportsSharedMonthlyPoolAndOnlyAvailableRateWindows() {
    let limits: [JSONObject] = [["window": ["duration": 300, "timeUnit": "TIME_UNIT_MINUTE"],
                                 "detail": ["limit": "400", "used": "100"]]]
    let usages: JSONObject = ["limit_5h": ["used_ratio": 0], "limit_month_total": ["used_ratio": "0.4"],
                             "limit_month_code": ["used_ratio": "0.5"]]
    let result = CodingPlanQuotaProbe.parseKimi(["limits": limits, "usages": usages])
    #expect(result.windows.map(\.durationMinutes) == [300, 43_200])
    #expect(result.windows.map(\.name) == ["Five-hour limit", "Monthly membership credits"])
    #expect(result.windows.map(\.usedPercent) == [25, 40])
    #expect(result.planName == "Kimi Membership")
    #expect(result.message == nil)

    let legacy = CodingPlanQuotaProbe.parseKimi(["usages": ["limit_5h": ["used_ratio": 0], "limit_7d": ["used_ratio": 0.25]]])
    #expect(legacy.windows.map(\.durationMinutes) == [300, 10_080])
    #expect(legacy.message == "Kimi Code did not return shared monthly credits. View them in Kimi Membership.")
}

@Test func glmPlanLabelsFiveHourAndMonthlyMCP() {
    let parsed = CodingPlanQuotaProbe.parseGLM(["data": ["limits": [
        ["type": "TOKENS_LIMIT", "unit": 3, "number": 5, "usage": 1000, "remaining": 800],
        ["type": "TIME_LIMIT", "unit": 5, "number": 1, "percentage": 31],
    ]]])
    #expect(parsed.windows.map(\.name) == ["Five-hour limit", "MCP · Monthly limit"])
    #expect(parsed.windows.map(\.usedPercent) == [20, 31])
    #expect(parsed.windows.map(\.durationMinutes) == [300, 43_200])
}

@Test func miniMaxPlanConvertsRemainingUsageAndFiltersMissingEntitlements() {
    let now = Date(timeIntervalSince1970: 1_795_000_000)
    let rows: [JSONObject] = [["model_name": "general", "current_interval_remaining_percent": 75,
                               "current_weekly_remaining_percent": 90, "weekly_remains_time": 3_600_000],
                              ["model_name": "video", "current_interval_remaining_percent": 100, "current_interval_status": 3]]
    let reading = CodingPlanQuotaProbe.parseMiniMax(["model_remains": rows], model: nil, now: now)
    #expect(reading.windows.map(\.usedPercent) == [25, 10])
    #expect(reading.windows.last?.resetsAt == now.addingTimeInterval(3600))
    #expect(CodingPlanQuotaProbe.parseMiniMax(["model_remains": rows], model: "video").windows.isEmpty)
    #expect(CodingPlanQuotaProbe.parseMiniMax(["model_remains": rows], model: "other").windows.isEmpty)
}
