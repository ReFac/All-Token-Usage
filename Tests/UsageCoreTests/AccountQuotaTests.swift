import Foundation
import Testing
@testable import UsageCore

@Test func cursorReportsSeparatePlanAndModelQuotas() {
    let periods = AccountProbe.parseCursor([
        "billingCycleStart": "2026-11-28T10:00:00Z",
        "billingCycleEnd": "2026-11-28T15:00:00Z",
        "individualUsage": [
            "plan": ["enabled": true, "autoPercentUsed": 11, "apiPercentUsed": 28, "totalPercentUsed": 33,
                     "limit": 100, "used": 96, "unit": "credits"],
            "onDemand": ["enabled": true, "limit": 200, "used": 50, "unit": "USD"],
        ],
    ])
    #expect(periods.map(\.name) == ["Cursor Models", "Other Models", "Plan", "On-demand limit"])
    #expect(periods.map(\.usedPercent) == [11, 28, 33, 25])
    #expect(periods.allSatisfy { $0.durationMinutes == 300 && $0.resetsAt != nil })
    #expect(periods[2].remainingAmount == nil)
    #expect(periods[3].remainingAmount == 150)
    #expect(periods[3].limitAmount == 200)
    #expect(periods[3].unit == "USD")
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
                                 "detail": ["limit": "400", "used": "100", "unit": "UNIT_REQUESTS"]]]
    let usages: JSONObject = ["limit_5h": ["used_ratio": 0], "limit_month_total": ["used_ratio": "0.4"],
                             "limit_month_code": ["used_ratio": "0.5"]]
    let result = CodingPlanQuotaProbe.parseKimi(["limits": limits, "usages": usages])
    #expect(result.windows.map(\.durationMinutes) == [300, 43_200])
    #expect(result.windows.map(\.name) == ["Five-hour limit", "Monthly membership credits"])
    #expect(result.windows.map(\.usedPercent) == [25, 40])
    #expect(result.windows.first?.remainingAmount == 300)
    #expect(result.windows.first?.limitAmount == 400)
    #expect(result.windows.first?.unit == "requests")
    #expect(result.windows.last?.remainingAmount == nil)
    #expect(result.planName == "Kimi Membership")
    #expect(result.message == nil)

    let legacy = CodingPlanQuotaProbe.parseKimi(["usages": ["limit_5h": ["used_ratio": 0], "limit_7d": ["used_ratio": 0.25]]])
    #expect(legacy.windows.map(\.durationMinutes) == [300, 10_080])
    #expect(legacy.message == "Kimi Code did not return shared monthly credits. View them in Kimi Membership.")
}

@Test func glmPlanLabelsFiveHourAndMonthlyMCP() {
    let parsed = CodingPlanQuotaProbe.parseGLM(["data": ["limits": [
        ["type": "TOKENS_LIMIT", "unit": 3, "number": 5, "usage": 1000, "remaining": 800, "usageUnit": "credits"],
        ["type": "TIME_LIMIT", "unit": 5, "number": 1, "percentage": 31],
    ]]])
    #expect(parsed.windows.map(\.name) == ["Five-hour limit", "MCP · Monthly limit"])
    #expect(parsed.windows.map(\.usedPercent) == [20, 31])
    #expect(parsed.windows.map(\.durationMinutes) == [300, 43_200])
    #expect(parsed.windows.first?.remainingAmount == 800 && parsed.windows.first?.limitAmount == 1000)
    #expect(parsed.windows.first?.unit == "credits")
    #expect(parsed.windows.last?.remainingAmount == nil)
}

@Test func miniMaxPlanConvertsRemainingUsageAndFiltersMissingEntitlements() {
    let now = Date(timeIntervalSince1970: 1_795_000_000)
    let rows: [JSONObject] = [["model_name": "general", "current_interval_remaining_percent": 75,
                               "current_interval_usage_count": 750, "current_interval_total_count": 1000,
                               "current_weekly_remaining_percent": 90, "weekly_remains_time": 3_600_000,
                               "current_weekly_usage_count": 0, "current_weekly_total_count": 0],
                              ["model_name": "video", "current_interval_remaining_percent": 100, "current_interval_status": 3]]
    let reading = CodingPlanQuotaProbe.parseMiniMax(["model_remains": rows], model: nil, now: now)
    #expect(reading.windows.map(\.usedPercent) == [25, 10])
    #expect(reading.windows.last?.resetsAt == now.addingTimeInterval(3600))
    #expect(reading.windows.first?.remainingAmount == 750 && reading.windows.first?.limitAmount == 1000)
    #expect(reading.windows.first?.unit == "requests")
    #expect(reading.windows.last?.remainingAmount == nil)
    #expect(CodingPlanQuotaProbe.parseMiniMax(["model_remains": rows], model: "video").windows.isEmpty)
    #expect(CodingPlanQuotaProbe.parseMiniMax(["model_remains": rows], model: "other").windows.isEmpty)
}

@Test func quotaWindowDecodesLegacyCacheAndIdentifiesClaudeGatewayWithoutCredentialData() throws {
    let old = try JSONDecoder().decode(QuotaWindow.self, from: Data("""
        {"name":"Weekly limit","usedPercent":48,"durationMinutes":10080}
        """.utf8))
    #expect(old.remainingAmount == nil && old.limitAmount == nil && old.unit == nil)
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data("{\"env\":{\"ANTHROPIC_BASE_URL\":\"https://gateway.invalid\"}}".utf8)
        .write(to: directory.appending(path: "settings.json"))
    #expect(AccountProbe.claudeUsesAPIRoute(directory: directory, environment: [:]))
    #expect(!AccountProbe.claudeUsesAPIRoute(directory: directory, environment: ["ANTHROPIC_BASE_URL": "https://api.anthropic.com"]))
}
