import Foundation

public enum PollingInterval {
    public static func format(minutesFrom seconds: Int) -> String {
        let (minutes, remainder) = seconds.quotientAndRemainder(dividingBy: 60)
        if remainder == 0 { return String(minutes) }
        if remainder % 3 == 0 {
            let decimal = Decimal(seconds) / 60
            return NSDecimalNumber(decimal: decimal).stringValue
        }
        return String(format: "%d\"%02d", minutes, remainder)
    }

    public static func parse(minutes text: String) -> Int? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "[“”″＂]", with: "\"", options: .regularExpression)
            .replacingOccurrences(of: "[‘’′＇]", with: "'", options: .regularExpression)
        if value.contains("\"") || value.contains("'") {
            return parseMinutesAndSeconds(value)
        }

        guard value.range(of: #"^(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)$"#, options: .regularExpression) != nil,
              let minutes = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
              minutes >= Decimal(PollingSettings.allowedSeconds.lowerBound) / 60,
              minutes <= Decimal(PollingSettings.allowedSeconds.upperBound) / 60
        else { return nil }
        var seconds = minutes * 60
        var rounded = Decimal()
        NSDecimalRound(&rounded, &seconds, 0, .plain)
        let wholeSeconds = NSDecimalNumber(decimal: rounded).intValue
        return PollingSettings.allowedSeconds.contains(wholeSeconds) ? wholeSeconds : nil
    }

    public static func inputHint(_ language: AppLanguage) -> String {
        language.text(
            "Enter 0.25–1,440 minutes. For 4 minutes 30 seconds, enter 4.5 or 4\"30.",
            "请输入 0.25 至 1,440 分钟。4 分 30 秒可输入 4.5 或 4\"30。"
        )
    }

    private static func parseMinutesAndSeconds(_ value: String) -> Int? {
        let pieces = value.split(omittingEmptySubsequences: false) { $0 == "\"" || $0 == "'" }
        guard pieces.count == 2 || (pieces.count == 3 && pieces[2].isEmpty) else { return nil }
        let minuteText = pieces[0].trimmingCharacters(in: .whitespaces)
        let secondText = pieces[1].trimmingCharacters(in: .whitespaces)
        guard let minutes = Int(minuteText), (0...(PollingSettings.allowedSeconds.upperBound / 60)).contains(minutes),
              let seconds = Int(secondText), (0..<60).contains(seconds)
        else { return nil }
        let wholeSeconds = minutes * 60 + seconds
        return PollingSettings.allowedSeconds.contains(wholeSeconds) ? wholeSeconds : nil
    }
}
