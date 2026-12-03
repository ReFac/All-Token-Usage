import Foundation
import Testing
import WidgetData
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

@Test func liveOutputUsesParentTitlesWithinEachDevice() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let encodedID = "01a21dd5-9062-7d40-aa91-527dba9dae15"
    let records = [
        UsageRecord(provider: .codex, conversationID: "child", eventID: "turn", model: "test",
                    timestamp: now, tokens: TokenCounts(output: 90), title: "Worker", origin: "remote",
                    parentConversationID: "intermediate", parentTitle: "Intermediate worker"),
        UsageRecord(provider: .codex, conversationID: "child", eventID: "turn", model: "test",
                    timestamp: now, tokens: TokenCounts(output: 60), title: "Local task"),
        UsageRecord(provider: .codex, conversationID: encodedID, eventID: "turn", model: "test",
                    timestamp: now, tokens: TokenCounts(output: 30), title: encodedID),
    ]
    let inventory = [
        ConversationInventoryEntry(provider: .codex, conversationID: "intermediate", title: nil, project: nil,
                                   timestamp: nil, source: nil, origin: "remote", parentConversationID: "root"),
        ConversationInventoryEntry(provider: .codex, conversationID: "root", title: "Remote parent task", project: nil,
                                   timestamp: nil, source: nil, origin: "remote"),
        ConversationInventoryEntry(provider: .codex, conversationID: "root", title: "Other device", project: nil,
                                   timestamp: nil, source: nil),
    ]
    var observer = LiveOutputSpeed.Observer()
    let reading = observer.sample(records, at: now, interval: 15, inventory: inventory)
    #expect(reading.sessions.map(\.title) == ["Remote parent task", "Local task", nil])
    #expect(reading.sessions.first?.rootKey.conversationID == "root")
    #expect(reading.families.count == 3)
    #expect(reading.families.first?.title == "Remote parent task")
    #expect(reading.families.first?.hasChildren == true)
    #expect(reading.families.first?.tokensPerSecond == 3)
    #expect(reading.families.first?.members.map(\.title) == ["Worker"])
    #expect(reading.matching(origin: .local).families.allSatisfy { !$0.hasChildren })
    #expect(reading.tokensPerSecond == 6)
}

@Test func widgetOutputSpeedKeepsOnlyScopedCountsAndExpires() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let records = [
        UsageRecord(provider: .codex, conversationID: "private", eventID: "a", model: nil, timestamp: now,
                    tokens: TokenCounts(output: 27), title: "private"),
        UsageRecord(provider: .codex, conversationID: "private", eventID: "b", model: nil, timestamp: now,
                    tokens: TokenCounts(output: 33)),
        UsageRecord(provider: .claude, conversationID: "private", eventID: "c", model: nil, timestamp: now,
                    tokens: TokenCounts(output: 150), origin: "build"),
    ]
    var observer = LiveOutputSpeed.Observer()
    let reading = observer.sample(records, at: now, interval: 15)
    let widget = reading.widgetReading()
    #expect(widget.output.count == 2)
    #expect(reading.matching(origin: .local).tokensPerSecond == 2)
    #expect(widget.rate(provider: nil, host: "all", at: now) == 7)
    #expect(widget.rate(provider: "codex", host: "local", at: now) == 2)
    #expect(widget.rate(provider: "claude", host: "remote:build", at: now) == 5)
    #expect(widget.rate(provider: "codex", host: "remote:build", at: now) == nil)
    #expect(widget.rate(provider: nil, host: "all", at: widget.expiresAt) == nil)
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try widget.write(to: directory)
    #expect(try WidgetSpeedSnapshot.load(from: directory) == widget)
    let contents = try String(contentsOf: directory.appending(path: WidgetSpeedSnapshot.filename), encoding: .utf8)
    #expect(!contents.contains("private"))
}

@Test func adaptiveSpeedDefaultsAndMixedHostWindows() {
    let gib = HostPerformance.gibibyte
    #expect(HostPerformance.defaults(memory: 4 * gib + 1).polling == 900)
    #expect(HostPerformance.defaults(memory: 4 * gib).speed == 30)
    #expect(HostPerformance.defaults(memory: 2 * gib).polling == 1_800)
    #expect(HostPerformance.defaults(memory: 2 * gib - 1).speed == 60)
    #expect(HostPerformance.defaults(memory: gib).polling == 2_700)
    #expect([15, 30, 31, 60, 61, 120, 121, 240, 241, 600].map(LiveOutputSpeed.window(for:))
            == [30, 30, 60, 60, 120, 120, 240, 240, 600, 600])

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let records = [
        UsageRecord(provider: .codex, conversationID: "local", eventID: "a", model: nil,
                    timestamp: now, tokens: TokenCounts(output: 30)),
        UsageRecord(provider: .claude, conversationID: "archive", eventID: "b", model: nil,
                    timestamp: now.addingTimeInterval(-200), tokens: TokenCounts(output: 480), origin: "slow"),
        UsageRecord(provider: .codex, conversationID: "expired", eventID: "c", model: nil,
                    timestamp: now.addingTimeInterval(-31), tokens: TokenCounts(output: 90)),
    ]
    var observer = LiveOutputSpeed.Observer()
    let reading = observer.sample(records, at: now, interval: 15, originIntervals: ["slow": 180])
    #expect(reading.averagingWindows == [30, 240])
    #expect(reading.tokensPerSecond == 3)
    #expect(reading.matching(origin: .remote("slow")).tokensPerSecond == 2)
    let widget = reading.widgetReading()
    #expect(widget.rate(provider: nil, host: "all", at: now) == 3)
    #expect(widget.rate(provider: nil, host: "remote:slow", at: now) == 2)
}

@Test func speedUsesRecordedOutputAndMinuteBoundaries() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    func row(_ id: String, _ output: Int64?, _ offset: Double?) -> UsageRecord {
        UsageRecord(provider: .codex, conversationID: "c", eventID: id, model: nil,
                    timestamp: offset.map(start.addingTimeInterval), tokens: TokenCounts(input: 5_000, output: output))
    }
    let measured = OutputTokenSpeed([row("a", 180, 1), row("b", 20, 59), row("c", 100, 120),
                                    row("older-peak", 900, -3480), row("hour-start", 400, -3420),
                                    row("missing-output", nil, 10), row("missing-time", 3, nil), row("zero", 0, 61)])
    #expect(measured.activeMinutes == 4)
    #expect(measured.average == 400)
    #expect(measured.peak?.start == start.addingTimeInterval(-3480))
    #expect(measured.peak?.tokens == 900)
    #expect(measured.latestHour.count == 60)
    #expect(measured.latestHourPeak == measured.latestHour.first)
    #expect(measured.latestHourPeak?.tokens == 400)
    #expect(measured.latestHour.suffix(3).map(\.tokens) == [200, 0, 100])
    #expect(measured.missingEvents == 2)
    let empty = OutputTokenSpeed([row("unknown", nil, nil)])
    #expect(empty.average == nil)
    #expect(empty.latestHourPeak == nil)
}
