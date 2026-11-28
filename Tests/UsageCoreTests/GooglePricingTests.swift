import Foundation
import Testing
@testable import UsageCore

@Test func escapedGooglePricingSwitchesOnThePublishedDate() throws {
    let page = """

    ## Gemini 4 Carbon {% id=&quot;gemini-4-carbon&quot; %}

    {% tab title=&quot;Standard&quot; %}
    {% table %}
      * Feature
      * Free Tier
      * Paid Tier, per 1M tokens in USD

      ---

      * Input price
      * Not available
      * $2.00 through November 30, 2026.
      $4.00 starting December 1, 2026.

      ---

      * Output price (including thinking tokens)
      * Not available
      * $10.00 through November 30, 2026.
      $20.00 starting December 1, 2026.

      ---

      * Context caching price
      * Not available
      * $0.10 through November 30, 2026.
      $0.20 starting December 1, 2026.
    {% /table %}
    {% /tab %}

    ## Gemini Flash Image {% id=&quot;gemini-2.5-flash-image&quot; %}

    {% table %}
      * Feature
      * Free Tier
      * Paid Tier, per 1M tokens in USD

      ---

      * Input price
      * Not available
      * $0.30 (text / image)

      ---

      * Output price
      * Not available
      * $0.039 per image
    {% /table %}
    """
    let first = try Date("2026-12-01T07:59:59Z", strategy: .iso8601)
    let second = try Date("2026-12-01T08:00:00Z", strategy: .iso8601)
    let before = PricingParser.parse(page, vendor: "google", asOf: first)
    let after = PricingParser.parse(page, vendor: "google", asOf: second)

    #expect(before.map(\.model) == ["gemini-4-carbon"])
    #expect(after.map(\.model) == ["gemini-4-carbon"])
    let beforeRate = try #require(before.first)
    let afterRate = try #require(after.first)
    #expect(beforeRate.input == 2)
    #expect(beforeRate.output == 10)
    #expect(beforeRate.cacheRead == Decimal(string: "0.10"))
    #expect(afterRate.input == 4)
    #expect(afterRate.output == 20)
    #expect(afterRate.cacheRead == Decimal(string: "0.20"))
}

@Test func miniMaxPricingUsesStandardDiscountsAndThePublishedInputThreshold() throws {
    let markdown = """
    ## LLM
    | **MiniMax-Example** | $3 | $8 | $1 |
    > [tab] Standard
    > | **MiniMax-Example** > 512k input tokens | ~~$6~~ $5 | ~~$14~~ $10 | $2 |
    > [tab] Priority
    > | **MiniMax-Example** | $100 | $200 | $50 |
    ## Image
    | **MiniMax-Image** | $3 | $4 | $5 |
    """
    let rates = PricingParser.parse(markdown, vendor: "minimax")
    #expect(rates.count == 2)
    let standard = try #require(rates.first { $0.minimumInput == 0 })
    #expect(standard.model == "minimax-example" && standard.input == 3)
    let extended = try #require(rates.first { $0.minimumInput == 512_001 })
    #expect(extended.input == 5 && extended.output == 10 && extended.cacheRead == 2)
}
