import Foundation
import Testing

@testable import Trio

@Suite("WHOOP overnight recovery") struct WhoopRecoveryTests {
    /// Fixed clock, so "today" never depends on when the suite runs.
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func reading(
        night: Date,
        readAt: Date,
        restingHeartRate: Double? = 52,
        respiratoryRate: Double? = 14.5,
        oxygenSaturation: Double? = 0.96,
        sleepHours: Double? = 7.2
    ) -> WhoopRecovery {
        WhoopRecovery(
            night: night,
            readAt: readAt,
            restingHeartRate: restingHeartRate,
            respiratoryRate: respiratoryRate,
            oxygenSaturation: oxygenSaturation,
            sleepHours: sleepHours
        )
    }

    // MARK: Dosing

    @Test("Recovery never changes insulin while no factor is approved") func recoveryChangesNoInsulin() {
        #expect(WhoopRecovery.approvedForDosing == false)

        let now = date(30, 7)
        let fresh = reading(night: date(30, 6), readAt: now)
        #expect(WhoopRecovery.percent(for: fresh, now: now, calendar: calendar) == 100)
        #expect(WhoopRecovery.percent(for: nil, now: now, calendar: calendar) == 100)

        // A terrible night and a perfect one both leave insulin alone.
        let bad = reading(
            night: date(30, 6),
            readAt: now,
            restingHeartRate: 95,
            respiratoryRate: 22,
            oxygenSaturation: 0.88,
            sleepHours: 3
        )
        let good = reading(
            night: date(30, 6),
            readAt: now,
            restingHeartRate: 42,
            respiratoryRate: 12,
            oxygenSaturation: 0.99,
            sleepHours: 9
        )
        #expect(WhoopRecovery.percent(for: bad, now: now, calendar: calendar) == 100)
        #expect(WhoopRecovery.percent(for: good, now: now, calendar: calendar) == 100)
    }

    // MARK: Freshness

    @Test("Only this morning's reading of last night counts as fresh") func freshnessNeedsBothHalves() {
        let now = date(30, 9)

        #expect(reading(night: date(30, 6), readAt: date(30, 7)).isFresh(now: now, calendar: calendar))
        // Read today, but describing a night WHOOP wrote days late.
        #expect(!reading(night: date(27, 6), readAt: date(30, 7)).isFresh(now: now, calendar: calendar))
        // Last night, but the app has not looked since before it.
        #expect(!reading(night: date(30, 6), readAt: date(28, 7)).isFresh(now: now, calendar: calendar))
        // A clock fault that puts the read ahead of now.
        #expect(!reading(night: date(30, 6), readAt: date(30, 11)).isFresh(now: date(30, 10), calendar: calendar))
    }

    @Test("Nothing by noon is reported as a miss, not as silence") func deadlineReportsAMiss() {
        let beforeNoon = date(30, 9)
        let afterNoon = date(30, 13)

        let early = WhoopRecovery.staleReason(for: nil, now: beforeNoon, calendar: calendar)
        #expect(early?.contains("not been read yet") == true)

        let late = WhoopRecovery.staleReason(for: nil, now: afterNoon, calendar: calendar)
        #expect(late?.contains("No recovery from last night") == true)

        // Either way insulin is unchanged, which is the part that matters.
        #expect(WhoopRecovery.percent(for: nil, now: afterNoon, calendar: calendar) == 100)
    }

    @Test("A fresh, usable reading has nothing to explain away") func freshReadingHasNoStaleReason() {
        let now = date(30, 8)
        let fresh = reading(night: date(30, 6), readAt: date(30, 7))
        #expect(WhoopRecovery.staleReason(for: fresh, now: now, calendar: calendar) == nil)
    }

    @Test("A stale reading is named as stale, whatever the hour") func staleReadingIsNamed() {
        let now = date(30, 8)
        let old = reading(night: date(27, 6), readAt: date(27, 7))
        #expect(WhoopRecovery.staleReason(for: old, now: now, calendar: calendar)?.contains("out of date") == true)
    }

    // MARK: Plausibility

    @Test("Implausible values are dropped, not clamped") func implausibleValuesAreDropped() {
        let now = date(30, 7)
        // Resting HR of 0 (strap off), SpO2 given as 96 instead of 0.96, 30 hours of sleep.
        let junk = reading(
            night: date(30, 6),
            readAt: now,
            restingHeartRate: 0,
            respiratoryRate: 14.5,
            oxygenSaturation: 96,
            sleepHours: 30
        ).checked

        #expect(junk.restingHeartRate == nil)
        #expect(junk.oxygenSaturation == nil)
        #expect(junk.sleepHours == nil)
        #expect(junk.respiratoryRate == 14.5) // the one good value is kept
        #expect(junk.hasAnyValue)
    }

    @Test("A reading with nothing usable left is reported, not shown as data") func emptyReadingIsReported() {
        let now = date(30, 13)
        let empty = reading(
            night: date(30, 6),
            readAt: date(30, 7),
            restingHeartRate: 0,
            respiratoryRate: 0,
            oxygenSaturation: 0,
            sleepHours: nil
        )
        #expect(!empty.checked.hasAnyValue)
        #expect(WhoopRecovery.staleReason(for: empty, now: now, calendar: calendar)?.contains("nothing usable") == true)
        #expect(WhoopRecovery.percent(for: empty, now: now, calendar: calendar) == 100)
    }

    @Test("Not-a-number never passes the plausibility check") func nanIsNotPlausible() {
        #expect(WhoopRecovery.plausible(Double.nan, in: WhoopRecovery.plausibleRestingHeartRate) == nil)
        #expect(WhoopRecovery.plausible(Double.infinity, in: WhoopRecovery.plausibleSleepHours) == nil)
        #expect(WhoopRecovery.plausible(nil, in: WhoopRecovery.plausibleRespiratoryRate) == nil)
        #expect(WhoopRecovery.plausible(52, in: WhoopRecovery.plausibleRestingHeartRate) == 52)
    }

    @Test("A reading survives a round trip through storage") func readingRoundTrips() throws {
        let original = reading(night: date(30, 6), readAt: date(30, 7))
        let data = try JSONEncoder().encode(original)
        let back = try JSONDecoder().decode(WhoopRecovery.self, from: data)
        #expect(back == original)
    }

    // MARK: Main sleep

    private func span(_ startDay: Int, _ startHour: Int, _ endDay: Int, _ endHour: Int) -> DateInterval {
        DateInterval(start: date(startDay, startHour), end: date(endDay, endHour))
    }

    @Test("Two nights in the window are not added together") func twoNightsAreNotSummed() {
        let spans = [span(28, 23, 29, 7), span(29, 23, 30, 6)]
        let sleep = WhoopRecovery.mainSleep(from: spans, now: date(30, 8), calendar: calendar)
        #expect(sleep?.hours == 7)
        #expect(sleep?.start == date(29, 23))
        #expect(sleep?.end == date(30, 6))
    }

    @Test("Before tonight's sleep has synced, yesterday's night is not returned") func olderNightIsNotReturned() {
        #expect(WhoopRecovery.mainSleep(from: [span(28, 23, 29, 7)], now: date(30, 6), calendar: calendar) == nil)
        #expect(WhoopRecovery.mainSleep(from: [], now: date(30, 6), calendar: calendar) == nil)
    }

    @Test("A later nap does not replace the night") func napDoesNotReplaceNight() {
        let sleep = WhoopRecovery.mainSleep(
            from: [span(29, 23, 30, 6), span(30, 14, 30, 15)],
            now: date(30, 16),
            calendar: calendar
        )
        #expect(sleep?.hours == 7)
        #expect(sleep?.end == date(30, 6))
    }

    @Test("Time awake in the night is left out without splitting the night") func wakingDoesNotSplitNight() {
        let sleep = WhoopRecovery.mainSleep(from: [span(30, 3, 30, 7), span(29, 22, 30, 1)], now: date(30, 8), calendar: calendar)
        #expect(sleep?.hours == 7)
        #expect(sleep?.start == date(29, 22))
    }

    @Test("Overlapping records of the same sleep are counted once") func overlapIsCountedOnce() {
        let sleep = WhoopRecovery.mainSleep(
            from: [span(29, 23, 30, 6), span(30, 0, 30, 5), span(30, 5, 30, 7)],
            now: date(30, 8),
            calendar: calendar
        )
        #expect(sleep?.hours == 8)
    }

    // MARK: The Mac mini

    /// Exactly what West's `/api/health/recovery` sends. The night ended Dec 30, 06:00 Berlin time.
    private func macNight(
        end: String = "2026-12-30T05:00:00.120Z",
        state: String = "SCORED",
        score: String = "41"
    ) throws -> WhoopMacAnswer {
        let json = """
        {"night":"\(end)","scoreState":"\(state)",
         "values":{"recoveryScore":\(score),"hrvMs":62.5,"restingHeartRate":55,"respiratoryRate":15.2,
                   "oxygenPercent":96,"skinTempC":33.4,"sleepHours":7.1},
         "normal":{"recoveryScore":60,"hrvMs":80,"restingHeartRate":50,"respiratoryRate":15,
                   "oxygenPercent":95,"skinTempC":33,"sleepHours":null}}
        """
        return try .night(WhoopAPIV2.decoder().decode(WhoopMacRecovery.self, from: Data(json.utf8)))
    }

    @Test("A scored night from the Mac is used, in the app's own units") func scoredNightIsUsed() throws {
        let now = date(30, 8)
        let answer = try macNight()
        let reading = try #require(answer.reading(now: now, calendar: calendar))
        #expect(reading.source == .whoop)
        #expect(reading.recoveryScore == 41)
        #expect(reading.hrvMS == 62.5)
        #expect(reading.oxygenSaturation == 0.96)
        #expect(reading.skinTempCelsius == 33.4)
        #expect(reading.usual?.recoveryScore == 60)
        #expect(reading.usual?.oxygenSaturation == 0.95)
        #expect(reading.usual?.sleepHours == nil)
        #expect(reading.isFresh(now: now, calendar: calendar))
        #expect(answer.isFinal(now: now, calendar: calendar))
        #expect(answer.note(now: now, calendar: calendar) == nil)
    }

    @Test("Recovery from the Mac changes no insulin either") func macRecoveryChangesNoInsulin() throws {
        let now = date(30, 8)
        for score in ["1", "41", "99"] {
            let reading = try macNight(score: score).reading(now: now, calendar: calendar)
            #expect(WhoopRecovery.percent(for: reading, now: now, calendar: calendar) == 100)
        }
    }

    @Test("A score still pending is not used, and the app keeps asking") func pendingIsNotUsed() throws {
        let now = date(30, 8)
        let answer = try macNight(state: "PENDING_SCORE", score: "null")
        #expect(answer.reading(now: now, calendar: calendar) == nil)
        #expect(!answer.isFinal(now: now, calendar: calendar))
        #expect(answer.note(now: now, calendar: calendar)?.contains("still scoring") == true)
    }

    @Test("An older night from the Mac is never shown as last night") func olderMacNightIsRefused() throws {
        let now = date(31, 8)
        let answer = try macNight()
        #expect(answer.reading(now: now, calendar: calendar) == nil)
        #expect(!answer.isFinal(now: now, calendar: calendar))
        #expect(answer.note(now: now, calendar: calendar)?.contains("not finished") == true)
    }

    @Test("A night WHOOP could not score stops the asking and says so") func unscorableIsFinal() throws {
        let now = date(30, 8)
        let answer = try macNight(state: "UNSCORABLE", score: "null")
        #expect(answer.reading(now: now, calendar: calendar) == nil)
        #expect(answer.isFinal(now: now, calendar: calendar))
        #expect(answer.note(now: now, calendar: calendar)?.contains("could not score") == true)
    }

    @Test("An unreachable Mac is asked again, and one never set up is not") func macFailures() {
        let now = date(30, 8)
        for answer in [WhoopMacAnswer.unreachable, .failed] {
            #expect(answer.reading(now: now, calendar: calendar) == nil)
            #expect(!answer.isFinal(now: now, calendar: calendar))
            #expect(answer.note(now: now, calendar: calendar) != nil)
        }
        #expect(WhoopMacAnswer.notSetUp.isFinal(now: now, calendar: calendar))
        #expect(WhoopMacAnswer.unreachable.note(now: now, calendar: calendar)?.contains("Tailscale") == true)
    }

    @Test("An implausible WHOOP value is dropped and the rest kept") func implausibleMacValueIsDropped() throws {
        let reading = try macNight(score: "410").reading(now: date(30, 8), calendar: calendar)
        #expect(reading?.recoveryScore == nil)
        #expect(reading?.hrvMS == 62.5)
    }

    @Test("A reading saved before this version still loads") func olderSavedReadingLoads() throws {
        let saved = #"{"night":820000000,"readAt":820003600,"restingHeartRate":52}"#
        let reading = try JSONDecoder().decode(WhoopRecovery.self, from: Data(saved.utf8))
        #expect(reading.restingHeartRate == 52)
        #expect(reading.source == nil)
        #expect(reading.recoveryScore == nil)
    }

    @Test("The Mac's address must be https") func macAddress() {
        let expected = URL(string: "https://mac.example.ts.net/api/health/recovery")
        #expect(WhoopMacAnswer.url(from: " mac.example.ts.net ") == expected)
        #expect(WhoopMacAnswer.url(from: "https://mac.example.ts.net/") == expected)
        #expect(WhoopMacAnswer.url(from: "http://mac.example.ts.net") == nil)
        #expect(WhoopMacAnswer.url(from: "") == nil)
        #expect(WhoopMacAnswer.url(from: "not an address") == nil)
    }

    @Test("Each value is compared with the usual one at the precision shown") func comparedWithUsual() {
        #expect(WhoopRecovery.comparison(41, usual: 60) == "19 below usual")
        #expect(WhoopRecovery.comparison(55.4, usual: 50) == "5 above usual")
        #expect(WhoopRecovery.comparison(50.2, usual: 49.9) == "Same as usual")
        #expect(WhoopRecovery.comparison(7.1, usual: 7.6, digits: 1) == "0.5 below usual")
        #expect(WhoopRecovery.comparison(41, usual: nil) == nil)
        #expect(WhoopRecovery.comparison(nil, usual: 60) == nil)
    }
}
