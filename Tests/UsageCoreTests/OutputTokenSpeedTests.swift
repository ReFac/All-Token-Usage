import Foundation
import Testing
@testable import UsageCore

@Test func menuSpeedIsOptInAndSumsConcurrentSessions() throws {
    let legacy = try JSONDecoder().decode(MenuBarPreferences.self, from: JSONEncoder().encode(MenuBarPreferences()))
    #expect(!legacy.showsLiveSpeed)
    var enabled = legacy
    enabled.showsLiveSpeed = true
    let saved = try JSONDecoder().decode(MenuBarPreferences.self, from: JSONEncoder().encode(enabled))
    #expect(saved.showsLiveSpeed)
    #expect(saved.label == legacy.label)

    let now = Date()
    func row(_ provider: Provider, _ id: String, _ output: Int64) -> UsageRecord {
        UsageRecord(provider: provider, conversationID: id, eventID: "event", model: "model",
                    timestamp: now, tokens: TokenCounts(output: output))
    }
    var observer = LiveOutputSpeed.Observer()
    let sample = observer.sample([row(.codex, "one", 60), row(.codex, "two", 90), row(.claude, "three", 60)],
                                 at: now, interval: 15)
    #expect(sample.tokensPerSecond == 7)
}

@Test func liveOutputIgnoresHistoryAndOnlyCountsNewReportedTokens() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func row(_ id: String, _ amount: Int64, _ seconds: TimeInterval) -> UsageRecord {
        UsageRecord(provider: .codex, conversationID: "working", eventID: id, model: "test",
                    timestamp: now.addingTimeInterval(seconds), tokens: TokenCounts(output: amount))
    }
    var observer = LiveOutputSpeed.Observer()
    let initial = observer.sample([row("stale", 5_000, -90), row("ongoing", 30, -2), row("ongoing", 50, -2),
                                   row("future", 20, 60)], at: now, interval: 15)
    #expect(initial.sessions.map(\.output) == [50])
    let updated = observer.sample([row("stale", 5_000, -90), row("ongoing", 80, -2), row("reply", 10, 10)],
                                  at: now.addingTimeInterval(15), interval: 15)
    #expect(updated.sessions.map(\.output) == [90])
    #expect(updated.tokensPerSecond == 3)
    let expired = observer.sample([row("ongoing", 80, -2), row("reply", 10, 10)],
                                  at: now.addingTimeInterval(46), interval: 15)
    #expect(expired.sessions.isEmpty)
}

@Test func speedUsesRecordedOutputAndMinuteBoundaries() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    func row(_ id: String, _ output: Int64?, _ offset: Double?) -> UsageRecord {
        UsageRecord(provider: .codex, conversationID: "c", eventID: id, model: nil,
                    timestamp: offset.map(start.addingTimeInterval), tokens: TokenCounts(input: 5_000, output: output))
    }
    let measured = OutputTokenSpeed([row("a", 180, 1), row("b", 20, 59), row("c", 100, 120),
                                    row("missing-output", nil, 10), row("missing-time", 3, nil), row("zero", 0, 61)])
    #expect(measured.activeMinutes == 2)
    #expect(measured.average == 150)
    #expect(measured.peak?.start == start)
    #expect(measured.peak?.tokens == 200)
    #expect(measured.latestHour.count == 60)
    #expect(measured.latestHour.suffix(3).map(\.tokens) == [200, 0, 100])
    #expect(measured.missingEvents == 2)
    #expect(OutputTokenSpeed([row("unknown", nil, nil)]).average == nil)
}
