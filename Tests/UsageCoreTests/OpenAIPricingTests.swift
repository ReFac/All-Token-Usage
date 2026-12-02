import Foundation
import Testing
@testable import UsageCore

@Test func openAIStandardPricingAppliesLongContextRatesToTheWholeRequest() throws {
    let page = """
    # Pricing
    ### Standard pricing data
    | Model | Short context input | Short context output | Short context cached input | Short context 30m write | Short context 12h write | Long context input | Long context output | Long context cached input | Long context 30m write | Long context 12h write |
    | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
    | gpt-6.2-astra | $8.00 | $40.00 | $0.40 | $10.00 | $20.00 | $16.00 | $60.00 | $0.80 | $20.00 | $40.00 |
    | gpt-6.2-sol | $2.00 | $10.00 | $0.10 | $2.50 | $5.00 | $4.00 | $15.00 | $0.20 | $5.00 | $10.00 |
    | gpt-5.4 (<272K context length) | $2.50 | $15.00 | $0.25 | - | - | $5.00 | $22.50 | $0.50 | - | - |

    | Model | Input | Output | Cached input |
    | --- | --- | --- | --- |
    | gpt-5.4-mini | $0.75 | $4.50 | $0.075 |

    ### Batch pricing data
    | Model | Input | Output | Cached input |
    | gpt-6.2-sol | $1.00 | $5.00 | $0.05 |
    | batch-only | $1.00 | $5.00 | $0.05 |

    Short context: ≤272K input tokens. Long context: >272K input tokens.

    ### Grouped Pricing Table data
    | Category | Model | Input | Output | Cached input | 30m write | 12h write |
    | Codex | gpt-5.3-codex | $1.75 | $14.00 | $0.175 | - | - |
    """
    let rates = PricingParser.parse(page, vendor: "openai")
    #expect(rates.count == 8)
    #expect(rates.first { $0.model == "gpt-5.4" && $0.minimumInput == 272_001 }?.output == Decimal(string: "22.5"))
    #expect(rates.first { $0.model == "gpt-6.2-astra" && $0.minimumInput == 272_001 }?.output == 60)

    var source = try #require(PricingFeed.sources.first { $0.id == "openai" })
    source.rates = rates
    var catalog = PricingCatalog()
    catalog.apply([source], attempt: Date())

    func request(_ input: Int64) -> UsageRecord {
        UsageRecord(provider: .codex, conversationID: "one", eventID: "request-\(input)", model: "gpt-6.2-sol",
                    timestamp: nil, tokens: TokenCounts(input: input, output: 2_000, cachedInput: 200_000, cacheWrite: 10_000),
                    cacheWriteLong: 5_000)
    }

    let pricing = RecordPricing(catalog, records: [request(272_000), request(272_001)])
    #expect(pricing.estimate(request(272_000)) == Decimal(string: "0.2015"))
    #expect(pricing.estimate(request(272_001)) == Decimal(string: "0.393004"))
}
