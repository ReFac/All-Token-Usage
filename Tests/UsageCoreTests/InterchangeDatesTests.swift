import Foundation
import Testing
import UsageCore

@Test func interchangePreservesFullTimestampAndFraction() throws {
    let date = Date(timeIntervalSince1970: 1000.125)
    let source = UsageRecord(
        provider: .kimi, conversationID: "fixture", eventID: "event", model: "test", timestamp: date,
        tokens: TokenCounts(input: 3, output: 2)
    )
    let data = try Interchange.encode([source])
    #expect(String(decoding: data, as: UTF8.self).contains("1970-01-01T00:16:40.125Z"))
    let records = try Interchange.decode(data)
    #expect(records.first?.timestamp == date)
}
