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
}
