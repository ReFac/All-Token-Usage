import Foundation

/// Token abbreviations use the same units in every interface language.
public enum TokenCountDisplay {
    private static let locale = Locale(identifier: "en_US_POSIX")
    private static let integer = IntegerFormatStyle<Int64>.number.notation(.compactName).locale(locale)
    private static let floatingPoint = FloatingPointFormatStyle<Double>.number.notation(.compactName).locale(locale)

    public static func compact(_ count: Int64) -> String { count.formatted(integer) }
    public static func compact(_ count: Double) -> String { count.formatted(floatingPoint) }
}
