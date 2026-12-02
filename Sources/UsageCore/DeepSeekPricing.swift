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

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()
    private static let beijing: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return calendar
    }()

    // State Council notices published for 2026 and 2027. DeepSeek keeps weekends off-peak,
    // including weekends that are designated working days in the notices.
    static let holidays = [
        20260101...20260103, 20260215...20260223, 20260404...20260406,
        20260501...20260505, 20260619...20260621, 20260925...20260927, 20261001...20261007,
        20270101...20270103, 20270205...20270213, 20270403...20270405,
        20270501...20270505, 20270609...20270609, 20270915...20270915, 20271001...20271007,
    ]

    func applies(at date: Date?) -> Bool {
        // The V4 API introduced peak/off-peak pricing on 2026-08-16 16:00 UTC.
        guard let date, date.timeIntervalSince1970 >= 1_786_896_000,
              !peakUTC.isEmpty, peakUTC.allSatisfy({ 0 <= $0.start && $0.start < $0.end && $0.end <= 1440 })
        else { return false }
        let utc = Self.utc.dateComponents([.weekday, .hour, .minute], from: date)
        guard let weekday = utc.weekday, let hour = utc.hour, let minute = utc.minute else { return false }
        let minuteOfDay = hour * 60 + minute
        if !(2...6).contains(weekday) || !peakUTC.contains(where: { ($0.start..<$0.end).contains(minuteOfDay) }) {
            return true
        }
        let local = Self.beijing.dateComponents([.year, .month, .day], from: date)
        guard let year = local.year, let month = local.month, let day = local.day else { return false }
        let key = year * 10_000 + month * 100 + day
        return Self.holidays.contains { $0.contains(key) }
    }
}
