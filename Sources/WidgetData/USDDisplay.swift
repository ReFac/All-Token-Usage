import Foundation

public enum USDDisplay {
    public static func format(_ amount: Decimal, locale: Locale) -> String {
        amount.formatted(.currency(code: "USD").presentation(.narrow).precision(.fractionLength(2))
            .rounded(rule: .toNearestOrAwayFromZero).locale(locale))
    }

    public static func format(_ amount: Double, locale: Locale) -> String {
        amount.formatted(.currency(code: "USD").presentation(.narrow).precision(.fractionLength(2))
            .rounded(rule: .toNearestOrAwayFromZero).locale(locale))
    }
}
