import Foundation
import Testing
@testable import UsageCore

@Test func deepSeekPricesUseTheTariffInEffectAtTheUsageTimestamp() throws {
    let page = """
        <table>
        <tr><th>MODEL</th><th>deepseek-flash</th></tr>
        <tr><td>MODEL VERSION</td><td>deepseek-v4-flash</td></tr>
        <tr><td>PRICING (1M TOKENS)</td><td>INPUT (CACHE HIT)</td><td>Peak</td><td>$0.08</td></tr>
        <tr><td>Off-peak</td><td>$0.04</td></tr>
        <tr><td>INPUT (CACHE MISS)</td><td>Peak</td><td>$0.30</td></tr>
        <tr><td>Off-peak</td><td>$0.15</td></tr>
        <tr><td>OUTPUT</td><td>Peak</td><td>$0.60</td></tr>
        <tr><td>Off-peak</td><td>$0.30</td></tr>
        </table>
        <p>Peak hours are 01:00–04:00 and 06:00–10:00 UTC, Monday through Friday, excluding Chinese public holidays.</p>
        """
    let rates = PricingParser.parse(page, vendor: "deepseek")
    let version = try #require(rates.first { $0.model == "deepseek-v4-flash" })
    let offPeak = try #require(version.offPeak)
    #expect(offPeak.cacheRead == Decimal(string: "0.04"))
    #expect(offPeak.peakUTC == [.init(start: 60, end: 240), .init(start: 360, end: 600)])
    let formatter = ISO8601DateFormatter()
    let full = try #require(Decimal(string: "0.79"))
    let reduced = try #require(Decimal(string: "0.395"))
    for (stamp, expected) in [
        ("2026-11-23T00:59:59Z", reduced),
        ("2026-11-23T01:00:00Z", full),
        ("2026-11-23T12:00:00+08:00", reduced),
        ("2026-11-23T06:00:00Z", full),
        ("2026-11-23T10:00:00Z", reduced),
        ("2026-11-22T02:00:00Z", reduced),
        ("2026-10-01T02:00:00Z", reduced),
        ("2027-02-08T02:00:00Z", reduced),
        ("2026-08-16T15:59:59Z", full),
    ] {
        let date = try #require(formatter.date(from: stamp))
        let record = UsageRecord(provider: .dsh, conversationID: "demo", eventID: stamp, model: version.model,
                                 timestamp: date,
                                 tokens: TokenCounts(input: 1_000_000, output: 1_000_000, cachedInput: 500_000),
                                 source: nil)
        #expect(version.estimate(record) == expected)
    }
}
