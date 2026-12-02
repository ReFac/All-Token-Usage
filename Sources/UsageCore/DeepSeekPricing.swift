import Foundation

/// Prices for the published off-peak tariff. Minutes are measured from midnight UTC.
public struct OffPeakPrice: Codable, Equatable, Sendable {
    public struct Window: Codable, Equatable, Sendable {
        public let start: Int
        public let end: Int
    }

    public let input: Decimal
    public let output: Decimal
    public let cacheRead: Decimal
    public let peakUTC: [Window]
}
