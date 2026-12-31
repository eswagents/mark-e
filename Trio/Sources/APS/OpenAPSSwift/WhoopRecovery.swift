import Foundation

// MARK: - Overnight recovery

/// Last night's recovery signals, read once a day from Apple Health, which is where the
/// WHOOP app writes them.
///
/// Nothing here changes insulin. See `WhoopRecovery.percent(for:now:calendar:)` for why.
/// Every field is optional because a night can be missing any of them: the strap was off
/// the wrist, charging, or WHOOP had not finished writing when the app looked.
struct WhoopRecovery: Codable, Equatable {
    /// When the main sleep ended. This is the night the numbers describe.
    var night: Date
    /// When the app read them. Used for freshness, which `night` cannot give on its own:
    /// a reading taken three days late still describes the night it describes.
    var readAt: Date
    /// Beats per minute.
    var restingHeartRate: Double?
    /// Breaths per minute.
    var respiratoryRate: Double?
    /// A fraction, not a percentage: 0.96 means 96%.
    var oxygenSaturation: Double?
    /// Time actually asleep, not time in bed.
    var sleepHours: Double?

    // MARK: Plausibility

    /// Ranges outside which a value is treated as missing rather than believed.
    ///
    /// These are not clinical limits. They are wide enough that a real reading never
    /// trips them, and narrow enough to catch a unit mix-up or a garbage sample, which
    /// is the failure these guard against. A value outside its range is dropped, not
    /// clamped: a wrong number is worse than no number.
    static let plausibleRestingHeartRate = 30.0 ... 120.0
    static let plausibleRespiratoryRate = 6.0 ... 30.0
    static let plausibleOxygenSaturation = 0.70 ... 1.0
    static let plausibleSleepHours = 0.0 ... 16.0

    /// Returns the value if it is plausible, else nil. Call this on every reading before storing it.
    static func plausible(_ value: Double?, in range: ClosedRange<Double>) -> Double? {
        guard let value, value.isFinite, range.contains(value) else { return nil }
        return value
    }

    /// The same reading with every implausible field dropped.
    var checked: WhoopRecovery {
        WhoopRecovery(
            night: night,
            readAt: readAt,
            restingHeartRate: Self.plausible(restingHeartRate, in: Self.plausibleRestingHeartRate),
            respiratoryRate: Self.plausible(respiratoryRate, in: Self.plausibleRespiratoryRate),
            oxygenSaturation: Self.plausible(oxygenSaturation, in: Self.plausibleOxygenSaturation),
            sleepHours: Self.plausible(sleepHours, in: Self.plausibleSleepHours)
        )
    }

    /// Whether anything at all survived the plausibility check.
    var hasAnyValue: Bool {
        restingHeartRate != nil || respiratoryRate != nil || oxygenSaturation != nil || sleepHours != nil
    }

    // MARK: Freshness

    /// The hour by which this morning's reading must exist. Past it, with nothing fresh,
    /// insulin is left alone rather than carried over from an older night.
    static let deadlineHour = 12

    /// Whether this reading describes the night that just ended and was read today.
    ///
    /// Both halves are needed. A reading from this morning that describes a night three
    /// days ago is stale data WHOOP wrote late; a reading of last night taken a week later
    /// is a stale read. Either way it says nothing about today.
    func isFresh(now: Date, calendar: Calendar = .current) -> Bool {
        guard readAt <= now else { return false } // a reading from the future is a clock fault
        return calendar.isDate(readAt, inSameDayAs: now) && calendar.isDate(night, inSameDayAs: now)
    }

    /// Plain words for why a reading is not being used, or nil when it is fresh and usable.
    ///
    /// `nil` recovery before the deadline is "not read yet", which is normal at 6am and not
    /// a fault. After the deadline it is a miss, and the app says so.
    static func staleReason(for recovery: WhoopRecovery?, now: Date, calendar: Calendar = .current) -> String? {
        let pastDeadline = calendar.component(.hour, from: now) >= deadlineHour
        guard let recovery else {
            return pastDeadline
                ? "No recovery from last night. Check that WHOOP has finished syncing to Apple Health."
                : "Last night's recovery has not been read yet."
        }
        guard recovery.isFresh(now: now, calendar: calendar) else {
            return "Last night's recovery is out of date, so it is being ignored."
        }
        guard recovery.checked.hasAnyValue else {
            return "Last night's recovery came back with nothing usable in it."
        }
        return nil
    }

    // MARK: Dosing

    /// 100 means insulin is unchanged.
    static let neutralPercent = 100

    /// Whether a recovery-driven change to insulin has been approved. It has not.
    ///
    /// Two reasons it is still false. Evan has not approved a direction, size or cap, which
    /// is a dosing number and his call. And mark-e's own W4 report measured recovery making
    /// glucose prediction *worse* over 140 days, 26.2 against 24.5 mean absolute error, so
    /// there is no evidence yet that a factor in either direction would help.
    ///
    /// Flipping this to true is not enough to ship a factor: `percent` has no curve to apply.
    /// Both have to change together, with tests, after Evan approves the numbers.
    static let approvedForDosing = false

    /// What recovery does to insulin: nothing, always, for every input.
    ///
    /// The arguments are real and the freshness rules above are live, so the display and the
    /// fail-safes can be tested now and the curve dropped in later without rewiring anything.
    static func percent(
        for recovery: WhoopRecovery?,
        now: Date,
        calendar: Calendar = .current
    ) -> Int {
        guard approvedForDosing else { return neutralPercent }
        guard let recovery, recovery.isFresh(now: now, calendar: calendar), recovery.checked.hasAnyValue else {
            return neutralPercent
        }
        // No approved curve. Reaching here means `approvedForDosing` was flipped without one.
        return neutralPercent
    }
}
