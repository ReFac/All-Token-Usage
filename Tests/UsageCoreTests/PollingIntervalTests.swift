import Testing
import UsageCore

@Test func pollingIntervalsAcceptDecimalAndMinuteSecondInput() {
    for value in ["4.5", "4\"30", "4'30\"", "4′30″", "4“30", "4’30”", " 4\" 30 "] {
        #expect(PollingInterval.parse(minutes: value) == 270)
    }
    #expect(PollingInterval.parse(minutes: ".25") == 15)
    #expect(PollingInterval.parse(minutes: "4.51") == 271)
    #expect(PollingInterval.parse(minutes: "1440") == 86_400)
}

@Test func pollingIntervalsRejectInvalidRangesAndRoundTripStoredSeconds() {
    for value in ["", "off", "0.249", "0\"14", "4\"60", "1440\"01", "1440.01", "-3", "4e2", "4'o9"] {
        #expect(PollingInterval.parse(minutes: value) == nil)
    }
    #expect(PollingInterval.format(minutesFrom: 60) == "1")
    #expect(PollingInterval.format(minutesFrom: 270) == "4.5")
    #expect(PollingInterval.format(minutesFrom: 271) == "4\"31")
    for seconds in [15, 16, 59, 60, 61, 89, 270, 271, 330, 86_399, 86_400] {
        let formatted = PollingInterval.format(minutesFrom: seconds)
        #expect(PollingInterval.parse(minutes: formatted) == seconds)
    }
}
