import Foundation
import Testing
@testable import UsageCore

@Test func codexPairedUsageAndModelChange() throws {
    let rollout = """
    {"type":"session_meta","payload":{"id":"thread-a","model_provider":"openai"}}
    {"type":"turn_context","payload":{"turn_id":"a","model":"gpt-6.2-sol"}}
    {"type":"token_usage_record","timestamp":"2026-11-10T01:00:00Z","payload":{"thread_id":"thread-a","turn_id":"a","response_id":"response-a","usage":{"input_tokens":20,"cached_input_tokens":5,"cache_write_input_tokens":2,"output_tokens":4,"total_tokens":24},"thread_token_usage":{"input_tokens":20,"cached_input_tokens":5,"cache_write_input_tokens":2,"output_tokens":4,"total_tokens":24}}}
    {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":20,"cached_input_tokens":5,"cache_write_input_tokens":2,"output_tokens":4,"total_tokens":24},"last_token_usage":{"input_tokens":20,"cached_input_tokens":5,"cache_write_input_tokens":2,"output_tokens":4,"total_tokens":24}}}}
    {"type":"turn_context","payload":{"turn_id":"b","model":"gpt-6.2-astra"}}
    {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":30,"cached_input_tokens":8,"cache_write_input_tokens":2,"output_tokens":10,"total_tokens":40},"last_token_usage":{"input_tokens":10,"cached_input_tokens":3,"cache_write_input_tokens":0,"output_tokens":6,"total_tokens":16}}}}
    {"type":"token_usage_record","timestamp":"2026-11-10T01:01:00Z","payload":{"thread_id":"thread-a","turn_id":"b","response_id":"response-b","usage":{"input_tokens":10,"cached_input_tokens":3,"cache_write_input_tokens":0,"output_tokens":6,"total_tokens":16}}}
    """
    let records = try withFile(rollout, extension: "jsonl") { try RustCollector.transcript($0, format: "codex") }
    #expect(records.map(\.model) == ["gpt-6.2-sol", "gpt-6.2-astra"])
    #expect(records.map { $0.tokens.resolvedTotal } == [24, 16])
    #expect(records.map { $0.tokens.cacheMiss } == [15, 7])
}

@Test func claudeRetainsFinalUsageAndCacheWriteLifetime() throws {
    let log = """
    {"type":"assistant","sessionId":"session-claude","message":{"id":"repeated","model":"claude-opus-4-6","usage":{"input_tokens":10,"cache_read_input_tokens":30,"cache_creation_input_tokens":20,"cache_creation":{"ephemeral_1h_input_tokens":5},"output_tokens":1}}}
    {"type":"assistant","sessionId":"session-claude","message":{"id":"repeated","model":"claude-opus-4-6","usage":{"input_tokens":10,"cache_read_input_tokens":30,"cache_creation_input_tokens":20,"cache_creation":{"ephemeral_1h_input_tokens":5},"output_tokens":6}}}
    """
    let records = try withFile(log, extension: "jsonl") { try RustCollector.transcript($0, format: "claude") }
    let record = try #require(records.first)
    #expect(records.count == 1)
    #expect(record.tokens.input == 60)
    #expect(record.tokens.output == 6)
    #expect(record.cacheWriteLong == 5)
    #expect(record.tokens.resolvedTotal == 66)

    let rate = OfficialRate(vendor: "anthropic", model: record.modelName, input: 5, output: 25,
                            cacheRead: Decimal(string: "0.5"), cacheWrite: Decimal(string: "6.25"), longCacheWrite: 10)
    #expect(rate.estimate(record) == Decimal(string: "0.00035875"))
}

@Test func claudePrefersSavedTitlesAndUsesStoredSummariesWithoutPromptText() throws {
    let log = """
    {"type":"summary","leafUuid":"leaf-a","summary":"Legacy summary"}
    {"type":"summary","sessionId":"c","summary":"Summary before generated title"}
    {"type":"custom-title","sessionId":"b","customTitle":"Preferred custom title"}
    {"type":"ai-title","sessionId":"b","aiTitle":"Generated later"}
    {"type":"ai-title","sessionId":"c","aiTitle":"Stored generated title"}
    {"type":"assistant","sessionId":"a","uuid":"leaf-a","message":{"id":"a1","model":"claude-test","usage":{"input_tokens":2,"output_tokens":1}}}
    {"type":"assistant","sessionId":"b","uuid":"leaf-b","message":{"id":"b1","model":"claude-test","usage":{"input_tokens":2,"output_tokens":1}}}
    {"type":"assistant","sessionId":"c","uuid":"leaf-c","message":{"id":"c1","model":"claude-test","usage":{"input_tokens":2,"output_tokens":1}}}
    {"type":"user","sessionId":"d","message":{"content":"Private prompt text"}}
    {"type":"assistant","sessionId":"d","message":{"id":"d1","model":"claude-test","usage":{"input_tokens":2,"output_tokens":1}}}
    """
    let rows = try withFile(log, extension: "jsonl") { try RustCollector.transcript($0, format: "claude") }
    let titles = Dictionary(uniqueKeysWithValues: rows.compactMap { row in row.title.map { (row.eventID, $0) } })
    #expect(titles == ["a1": "Legacy summary", "b1": "Preferred custom title", "c1": "Stored generated title"])
    #expect(rows.count == 4)
    #expect(rows.allSatisfy { $0.tokens.resolvedTotal == 3 })
}

@Test func officialTablesUseTheCorrectInputTier() throws {
    let pricing = """
    | Model | Base input tokens | 5m cache writes | 1h cache writes | Cache hits and refreshes | Output tokens |
    | Claude Haiku 5.5 (for prompts up to 100,000 tokens) | $0.10 / MTok | $0.125 / MTok | $0.20 / MTok | $0.01 / MTok | $0.50 / MTok |
    | Claude Haiku 5.5 (for prompts over 100,000 tokens) | $0.50 / MTok | $0.625 / MTok | $1 / MTok | $0.05 / MTok | $2.50 / MTok |
    """
    let rates = PricingParser.parse(pricing, vendor: "anthropic")
    #expect(rates.count == 2)
    #expect(Set(rates.map(\.minimumInput)) == [0, 100_001])
    var result = try #require(PricingFeed.sources.first { $0.id == "anthropic" })
    result.rates = rates
    var catalog = PricingCatalog()
    catalog.apply([result], attempt: Date())
    let record = UsageRecord(provider: .claude, conversationID: "a", eventID: "b", model: "claude-haiku-5-5",
                             timestamp: nil, tokens: TokenCounts(input: 200_000, output: 2, cachedInput: 100_000, cacheWrite: 0))
    #expect(catalog.estimate(record) == Decimal(string: "0.055005"))
}

@Test func googleMarkdownTiers() throws {
    let markdown = """
    \n## Gemini 3.1 Pro {% id="gemini-3.1-pro-preview" %}
      {% tabs %}
      {% tab title="Standard" %}
      {% table %}
      * Feature
      * Free Tier
      * Paid Tier, per 1M tokens in USD

      ---

      * Input price
      * Not available
      * $2.00, prompts <= 200k tokens
      $4.00, prompts > 200k tokens

      ---

      * Output price (including thinking tokens)
      * Not available
      * $12.00, prompts <= 200k tokens
      $18.00, prompts > 200k tokens

      ---

      * Context caching price
      * Not available
      * $0.20, prompts <= 200k tokens
      $0.40, prompts > 200k tokens
      {% /table %}
      {% /tab %}
    """
    let rates = PricingParser.parse(markdown, vendor: "google")
    #expect(rates.count == 2)
    let long = try #require(rates.first { $0.minimumInput == 200_001 })
    #expect(long.input == 4)
    #expect(long.output == 18)
    #expect(long.cacheRead == Decimal(string: "0.40"))
}

@Test func moonshotHydratedRates() throws {
    let page = #"rows:[[_jsx(_components.a,{children:`kimi-k3`}),`$3.00 / MTok`,`$15.00 / MTok`,`$0.30 / MTok`,`$3.00 / MTok`,`$6.00 / MTok`],[`kimi-k2.6`,`$0.95 / MTok`,`$4.00 / MTok`,`$0.16 / MTok`]]"#
    let rates = PricingParser.parse(page, vendor: "moonshot")
    #expect(rates.count == 2)
    let rate = try #require(rates.first { $0.model == "kimi-k3" })
    #expect(rate.output == 15)
    #expect(rate.cacheWrite == 3)
    #expect(rate.longCacheWrite == 6)
}

@Test func canonicalImportDeduplicatesAndKeepsOrigins() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let engine = UsageEngine(paths: AppPaths(home: directory, dataDirectory: directory), environment: [:])
    let file = directory.appending(path: "import.json")
    let event = UsageRecord(provider: .cursor, conversationID: "a", eventID: "b", model: nil, timestamp: nil,
                            tokens: TokenCounts(input: 3, output: 1, cachedInput: 0))
    try Interchange.encode([event, event.withMetadata(origin: "server")]).write(to: file)
    #expect(try await engine.importFile(file) == 2)
    #expect(try await engine.importFile(file) == 0)
    let snapshot = try await engine.load()
    #expect(ConversationUsage.group(snapshot.records).count == 2)
    let summary = UsageSummary(snapshot.records, pricing: snapshot.pricing)
    #expect(summary.total.sum == 8)
    #expect(summary.cacheHit.knownEvents == 2)
    #expect(summary.cacheWrite.missingEvents == 2)
    #expect(summary.cost.unpricedEvents == 2)
}

private func withFile<Value>(_ contents: String, extension suffix: String, _ perform: (URL) throws -> Value) throws -> Value {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + suffix)
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(contents.utf8).write(to: url)
    return try perform(url)
}

@Test func grokPrefersNativeLedgerWithoutMergingMachines() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let engine = UsageEngine(paths: AppPaths(home: directory, dataDirectory: directory), environment: [:])
    let file = directory.appending(path: "grok.json")

    func sample(_ id: String, model: String = "grok-4.7", origin: String? = nil) -> UsageRecord {
        UsageRecord(provider: .grok, conversationID: "session", eventID: id, model: model,
                    timestamp: nil, tokens: TokenCounts(total: 8), origin: origin)
    }
    let headless = sample("headless:1:total")
    let remote = sample("headless:1:total", origin: "build-host")
    try Interchange.encode([headless, remote]).write(to: file)
    #expect(try await engine.importFile(file) == 2)
    let native = sample("native-turn:1:model:grok-4.7")
    let secondaryModel = sample("native-turn:1:model:grok-4.6", model: "grok-4.6")
    try Interchange.encode([native, secondaryModel]).write(to: file)
    #expect(try await engine.importFile(file) == 2)
    let records = try await engine.load().records
    #expect(Set(records.map(\.id)) == [remote.id, native.id, secondaryModel.id])
}
