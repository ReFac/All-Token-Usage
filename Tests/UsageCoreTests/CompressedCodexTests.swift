import Foundation
import Testing
@testable import UsageCore

@Test func readsCodexZstandardHistoryWithoutAnExternalExecutable() throws {
    // Zstandard frame containing session_meta, turn_context, and token_usage_record JSON lines.
    let frame = try #require(Data(base64Encoded: """
        KLUv/QRYzQUAEgshHIA3zQHGcRGRRKzcjU7tJiWegdqHWLiqqIMV0RCD1pqAYRbXJGAZmgAc+uGYY1IgFOstW+qqcOnzkHkeFiWe591glJ36ABaKXQYXEwqVbLfgq/CcSraD1pyM+kIX51EiwFxnHOFh4gJd9bkOPC5GyYliZNBAmGVisz9OYVK9uvgLsU4EEwBfbbwmV/BIFXhRgL1gowWGJeThQkwCjA78ZbaJMnkpITkVr8Ag0PMCIJNb0G5apqBVmliw
        """))
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".jsonl.zst")
    defer { try? FileManager.default.removeItem(at: url) }
    try frame.write(to: url)

    let records = try RustCollector.transcript(url, format: "codex")
    #expect(records.count == 1)
    let record = try #require(records.first)
    #expect(record.conversationID == "compressed-session")
    #expect(record.model == "gpt-5")
    #expect(record.tokens == TokenCounts(input: 15, output: 4, total: 19, cachedInput: 3))
}
