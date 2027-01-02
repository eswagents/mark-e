import Foundation

// MARK: - Bluetooth message

/// One standard Bluetooth Heart Rate Measurement (characteristic 2A37).
struct HeartRateReading: Equatable {
    let bpm: Int
    /// Time between beats. Empty when the strap does not send it.
    let beatSeconds: [Double]

    init(bpm: Int, beatSeconds: [Double] = []) {
        self.bpm = bpm
        self.beatSeconds = beatSeconds
    }

    init?(_ data: Data) {
        let bytes = [UInt8](data)
        func word(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }

        guard let flags = bytes.first else { return nil }
        // Contact sensing is supported but the strap is off the skin.
        guard flags & 0x06 != 0x04 else { return nil }

        let isWide = flags & 0x01 != 0
        var next = isWide ? 3 : 2
        guard bytes.count >= next else { return nil }
        let bpm = isWide ? word(1) : Int(bytes[1])
        guard (25 ... 250).contains(bpm) else { return nil }

        if flags & 0x08 != 0 { next += 2 }
        guard next <= bytes.count else { return nil }
        var beats: [Double] = []
        if flags & 0x10 != 0 {
            guard next < bytes.count, (bytes.count - next).isMultiple(of: 2) else { return nil }
            while next + 1 < bytes.count {
                beats.append(Double(word(next)) / 1024)
                next += 2
            }
        }
        guard next == bytes.count else { return nil }
        self.init(bpm: bpm, beatSeconds: beats)
    }
}

/// A heart rate message `HeartRateReading` refused, kept so a silent strap and an ignored one look different.
struct WhoopIgnoredMessage: Equatable {
    enum Reason: String {
        case offSkin = "Off the skin"
        case zero = "0 bpm"
        case unreadable = "Unreadable"
    }

    let reason: Reason
    let bytes: String

    init(_ data: Data) {
        let raw = [UInt8](data)
        let flags = raw.first ?? 0
        let bpm = raw.dropFirst().prefix(flags & 0x01 == 0 ? 1 : 2)
        bytes = raw.map { String(format: "%02X", $0) }.joined(separator: " ")
        if flags & 0x06 == 0x04 {
            reason = .offSkin
        } else if !bpm.isEmpty, bpm.allSatisfy({ $0 == 0 }) {
            reason = .zero
        } else {
            reason = .unreadable
        }
    }
}

// MARK: - Rules

/// Decides when heart rate has been high long enough to ask what the user is doing.
struct WhoopEffort {
    static let highHeartRate = 120.0
    static let minutesNeeded = 10

    /// The last finished minute, for the load score.
    private(set) var finishedMinute: Double?
    private var minute: Int?
    private var beats: [Int] = []
    private var lastBeat: Date?
    private var highMinutes = 0
    private var lowMinutes = 0
    private var asked = false

    /// Returns true when the question should be asked.
    mutating func add(bpm: Int, at date: Date) -> Bool {
        finishedMinute = nil
        if let lastBeat, !(0 ... 60).contains(date.timeIntervalSince(lastBeat)) {
            beats = []
            minute = nil
            highMinutes = 0
            lowMinutes = 0
            asked = false
        }
        lastBeat = date

        let thisMinute = Int(date.timeIntervalSince1970 / 60)
        defer {
            minute = thisMinute
            beats.append(bpm)
        }
        guard let minute, minute != thisMinute, !beats.isEmpty else { return false }

        let average = Double(beats.reduce(0, +)) / Double(beats.count)
        finishedMinute = average
        beats = []
        if average >= Self.highHeartRate {
            highMinutes += 1
            lowMinutes = 0
        } else {
            lowMinutes += 1
            highMinutes = 0
        }
        if lowMinutes >= Self.minutesNeeded { asked = false }
        guard highMinutes >= Self.minutesNeeded, !asked else { return false }
        asked = true
        return true
    }
}

/// Published formulas run on the user's own heart rate. These are not WHOOP's scores.
enum WhoopScore {
    /// Edwards training load: 1 to 5 points per minute by percent of maximum heart rate.
    static func loadPerMinute(bpm: Double, maxHeartRate: Int) -> Int {
        guard maxHeartRate > 0 else { return 0 }
        return min(5, max(0, Int(bpm * 100 / Double(maxHeartRate)) / 10 - 4))
    }

    /// RMSSD in milliseconds. Skips impossible beats and jumps over 20%, which are missed or extra beats.
    static func rmssd(_ beatSeconds: [Double]) -> Double? {
        let squares = zip(beatSeconds, beatSeconds.dropFirst()).compactMap { a, b -> Double? in
            guard (0.3 ... 2).contains(a), (0.3 ... 2).contains(b), abs(a - b) <= 0.2 * a else { return nil }
            return (a - b) * (a - b)
        }
        guard squares.count >= 60 else { return nil }
        return (squares.reduce(0, +) / Double(squares.count)).squareRoot() * 1000
    }
}

/// One line per Trio loop, kept on the phone, to compare later with real glucose and insulin.
struct WhoopLog {
    static let header = "time,average_heart_rate,load_today,hrv_ms,answer\n"
    var url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("whoop-log.csv")

    static func line(date: Date, bpms: [Int], load: Int, hrv: Double?, answer: String?) -> String? {
        guard !bpms.isEmpty else { return nil }
        let average = Int((Double(bpms.reduce(0, +)) / Double(bpms.count)).rounded())
        return "\(date.ISO8601Format()),\(average),\(load),\(hrv.map { String(Int($0.rounded())) } ?? ""),\(answer ?? "")\n"
    }

    func append(_ line: String) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Readable while the phone is locked, because loops run in the background.
            try Data(Self.header.utf8).write(to: url, options: .completeFileProtectionUntilFirstUserAuthentication)
        }
        var mutable = url
        var fresh = url
        fresh.removeCachedResourceValue(forKey: .isExcludedFromBackupKey)
        if (try? fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) != true {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutable.setResourceValues(values)
        }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data(line.utf8))
    }
}

enum WhoopAnswer: String, CaseIterable, Identifiable {
    case cardio = "Cardio"
    case lifting = "Lifting"
    case neither = "Neither"

    var id: String { rawValue }
}

// MARK: - How much of the learned cut a session earns

/// Replaying Evan's own WHOOP export against his Nightscout glucose on 2026-12-30, over 309
/// time-of-day matched pairs, found the large post-workout low risk comes from clustered sessions
/// rather than from every session. Taken on their own, walks showed +7.4 points with a confidence
/// interval straddling zero, strength showed +21.1 and barely cleared it, and the export held no
/// running or cycling at all. So a blanket cut after every session is not supported by his data:
/// repeat sessions earn the whole learned cut, isolated walks earn none, and anything unmeasured
/// earns a reduced cut that the screen must label as untested.
///
/// Re-running that replay on 2027-01-01 against a symmetric prior-six-hours baseline, split at the
/// change in his daily insulin total, narrowed it further: in the later, higher-insulin regime a
/// session with nothing else near it added almost nothing to the chance of going low, while
/// clustered sessions still doubled the severe lows in both regimes. So clustering is what earns
/// the whole cut, and a session on its own is halved whatever it was.
enum WhoopCutPolicy {
    /// Sessions ending this close together count as one cluster.
    static let clusterWindow: TimeInterval = 6 * 3600
    /// Cardio and unlabelled sessions get this share, because nothing in his history measured them.
    static let unvalidatedShare = 0.5
    /// A measured session with no other inside `clusterWindow` gets this share, because on its own
    /// it barely moved the chance of going low once his daily insulin total rose.
    static let isolatedShare = 0.5

    static func isRepeatInCluster(endingAt end: Date, priorEnds: [Date]) -> Bool {
        priorEnds.contains { $0 < end && end.timeIntervalSince($0) <= clusterWindow }
    }

    /// The share of the learned cut this session earns, 0 to 1.
    static func share(label: WhoopActivityLabel, isRepeatInCluster: Bool) -> Double {
        switch label {
        case .dismissed: return 0
        case .lifting: return isRepeatInCluster ? 1 : isolatedShare
        // Clustering is where the evidence was strongest, so a repeat earns the cut whatever it was.
        case .walk: return isRepeatInCluster ? 1 : 0
        case .cardio,
             .other,
             .unknown: return isRepeatInCluster ? 1 : unvalidatedShare
        }
    }

    /// True when the cut rests on no replay evidence, so the screen must not imply otherwise.
    static func isUnvalidated(label: WhoopActivityLabel) -> Bool {
        switch label {
        case .cardio,
             .other,
             .unknown: return true
        case .dismissed,
             .lifting,
             .walk: return false
        }
    }

    static func cut(from learned: Int, label: WhoopActivityLabel, isRepeatInCluster: Bool) -> Int {
        let scaled = Double(max(0, learned)) * share(label: label, isRepeatInCluster: isRepeatInCluster)
        return Int(scaled.rounded())
    }

    /// Plain words for the WHOOP screen: what was done, and how sure it is.
    static func reason(label: WhoopActivityLabel, isRepeatInCluster: Bool, cut: Int) -> String {
        let fade = "Fading back to normal over \(Int(WhoopInsulinScale.fadeHours)) hours."
        guard cut > 0 else {
            switch label {
            case .dismissed:
                return "No change, because you said this was not a workout."
            case .walk:
                return "No change after a walk on its own. In your own history, walks by themselves did not raise the chance of going low."
            default:
                return "No change, because the learned cut is currently zero."
            }
        }
        if isRepeatInCluster {
            return "Second session within \(Int(clusterWindow / 3600)) hours, which is where your own history showed the clearest risk of going low. Using the full cut. \(fade)"
        }
        if isUnvalidated(label: label) {
            return "Using half the usual cut, and treating this as untested: your WHOOP history had no sessions of this kind to learn from. \(fade)"
        }
        if share(label: label, isRepeatInCluster: isRepeatInCluster) < 1 {
            return "A workout on its own, so half the usual cut. In your own history the clear risk of going low came from back-to-back sessions rather than from a single one. \(fade)"
        }
        return "After your workout. \(fade)"
    }
}

// MARK: - Saying the gym is coming, before it starts

/// A reactive cut cannot take back insulin already delivered, so Evan asked for a way to say a
/// session is coming. It deliberately reuses the WHOOP Gym target and its name, so every guard in
/// `WhoopGymLock` and the enactment gate applies to it with no new unguarded path.
///
/// The risk this carries is the opposite of the usual one: if the session never happens, the target
/// has been holding insulin back for nothing. So waiting is bounded in two independent ways. The
/// temp target's own duration expires it even if the app never runs again, and `expiry` cancels it
/// once the session is clearly not coming.
enum WhoopPreGym {
    /// How long ahead "in about an hour" is taken to mean.
    static let lead: TimeInterval = 60 * 60
    /// Waiting this much past the lead means the session is not coming after all.
    static let grace: TimeInterval = 30 * 60
    /// The temp target's own duration, matching lead plus grace, so an app that never wakes still
    /// stops holding insulin back at the same moment `expiry` would have cancelled it.
    static var minutes: Decimal { Decimal((lead + grace) / 60) }

    /// Why an early gym target should be given up on, in plain words, or nil to leave it running.
    static func expiry(startedAt: Date, now: Date, workoutStarted: Bool) -> String? {
        // Once a session is under way the ordinary WHOOP flow owns the target.
        guard !workoutStarted else { return nil }
        guard now.timeIntervalSince(startedAt) > lead + grace else { return nil }
        return "No workout started within \(Int((lead + grace) / 60)) minutes, so the early gym target was cancelled."
    }
}

// MARK: - Expressing the cut as a temp target

/// The percentage route cannot work in Evan's real setup. `WhoopInsulinScale.allowed` refuses it
/// under Logarithmic dynamic ISF, which is Trio's default and what he actually runs, because an
/// override below 100% there divides sensitivity and *raises* insulin.
///
/// A high temp target has no such problem. `DetermineBasal.calculateSensitivityRatio` applies
/// `ratio = c / (c + target - 100)`, with `c = halfBasalExerciseTarget - 100`, whenever a temp
/// target above 100 is set and `highTemptargetRaisesSensitivity` is on. That branch sets the ratio
/// outright and skips autosens, and the dynamic-ISF adjustment below it only touches targets below
/// 100, so the same target produces the same reduction in every dynamic ISF mode.
///
/// Inverting that formula gives the target for a wanted cut:
/// `target = 100 + c * (cut / (1 - cut))`.
enum WhoopTargetCut {
    static let normalTarget = 100.0
    /// Trio rounds the ratio it derives to two decimals, so the cut lands on whole percents.
    static let ratioScale = 100.0
    /// Well inside anything clinically sensible; a bigger cut is refused rather than aimed for.
    static let maxTarget = 160.0

    /// How far above normal a target must sit before it is trusted to reduce insulin.
    ///
    /// Replaying the real algorithm on the logarithmic dynamic ISF scenario, a target of 101,
    /// one mg/dL above normal, came back asking for *more* insulin than no target at all
    /// (0.40 to 0.41 units) with "High temp target raises sensitivity" on. Every target of 102
    /// or more reduced it, across all 30 cuts the learner can reach and both settings of that
    /// preference. One mg/dL is below the resolution at which Trio's rounded sensitivity ratio
    /// moves monotonically, so the sign is not dependable there. Cuts that small are worth
    /// nothing anyway, so they are refused rather than delivered backwards.
    static let minimumMargin = 2.0

    /// Why the temp-target route cannot reduce insulin right now, in plain words, or nil.
    static func blockReason(highTemptargetRaisesSensitivity: Bool, halfBasalTarget: Double) -> String? {
        guard highTemptargetRaisesSensitivity else {
            return "A higher target will not reduce insulin until \"High temp target raises sensitivity\" is on in Preferences."
        }
        guard halfBasalTarget > normalTarget else {
            return "Half basal exercise target must be above \(Int(normalTarget)) for a higher target to reduce insulin."
        }
        return nil
    }

    /// The whole temp target that lands nearest this cut.
    /// `nil` when there is nothing to do or the settings cannot reach it.
    ///
    /// Trio rounds the ratio it derives to two decimals, so whole targets map onto whole percents
    /// unevenly: where `halfBasalExerciseTarget` is close to 100 the span `c` is small and one extra
    /// mg/dL can move the cut several points. Rounding the target up therefore overshot badly on
    /// those settings, asking for 5% and delivering 9%. So both neighbours are measured and the
    /// nearer one wins, with ties going to the smaller cut.
    static func target(forCutPercent cut: Int, halfBasalTarget: Double) -> Double? {
        guard cut > 0, cut < 100, halfBasalTarget > normalTarget else { return nil }
        let share = Double(cut) / 100
        let exact = normalTarget + (halfBasalTarget - normalTarget) * share / (1 - share)
        guard exact <= maxTarget else { return nil }
        let wanted = Double(cut)
        return [exact.rounded(.down), exact.rounded(.up)]
            .filter { $0 > normalTarget && $0 <= maxTarget }
            .min { a, b in
                let da = abs(cutPercent(forTarget: a, halfBasalTarget: halfBasalTarget) - wanted)
                let db = abs(cutPercent(forTarget: b, halfBasalTarget: halfBasalTarget) - wanted)
                return da == db ? a < b : da < db
            }
    }

    /// The cut a target actually produces, the way `calculateSensitivityRatio` will compute it.
    /// This is what the screen must show, because rounding and the ceiling both move it.
    static func cutPercent(forTarget target: Double, halfBasalTarget: Double) -> Double {
        guard target > normalTarget, halfBasalTarget > normalTarget else { return 0 }
        let c = halfBasalTarget - normalTarget
        let ratio = (c / (c + target - normalTarget) * ratioScale).rounded() / ratioScale
        return max(0, (1 - ratio) * 100)
    }

    /// The largest cut these settings can reach, for a screen that must not promise more.
    static func largestCut(halfBasalTarget: Double) -> Double {
        cutPercent(forTarget: maxTarget, halfBasalTarget: halfBasalTarget)
    }
}

// MARK: - Choosing how to deliver the cut

/// Which route a post-workout cut can take, and why it sometimes cannot take one at all.
enum WhoopCutRoute: Equatable {
    /// The percentage override, which is only correct where `WhoopInsulinScale.allowed` says so.
    case percentage(Int)
    /// A temp target, with the cut it will really deliver after Trio's own rounding.
    case target(Decimal, delivers: Double)
    /// Nothing can be done, in plain words.
    case blocked(String)

    /// Picks the route for a cut this size under these settings.
    ///
    /// The percentage keeps priority wherever it is allowed, so Sigmoid behaves exactly as before
    /// and the evidence being gathered on it stays comparable. The temp target is only reached
    /// where the percentage is refused, which in practice means Logarithmic, where until now the
    /// cut simply did nothing.
    static func route(cut: Int, mock: Bool, uploading: Bool, preferences: Preferences?) -> WhoopCutRoute {
        guard cut > 0 else { return .blocked("No cut was learned for this session.") }
        if WhoopInsulinScale.allowed(mock: mock, uploading: uploading, preferences: preferences) {
            return .percentage(cut)
        }
        // The locks come first: without them the temp target would be the unguarded path the
        // percentage route is not.
        guard mock else { return .blocked("Insulin is unchanged. WHOOP only works with the Pump Simulator.") }
        guard !uploading else {
            return .blocked("Insulin is unchanged. Turn off Nightscout upload first, so a real Trio cannot pick this up.")
        }
        guard let preferences else { return .blocked("Settings could not be read, so insulin is unchanged.") }
        let halfBasal = Double(truncating: preferences.halfBasalExerciseTarget as NSNumber)
        if let reason = WhoopTargetCut.blockReason(
            highTemptargetRaisesSensitivity: preferences.highTemptargetRaisesSensitivity,
            halfBasalTarget: halfBasal
        ) {
            return .blocked(reason)
        }
        guard let target = WhoopTargetCut.target(forCutPercent: cut, halfBasalTarget: halfBasal) else {
            let most = Int(WhoopTargetCut.largestCut(halfBasalTarget: halfBasal).rounded())
            return .blocked("A \(cut)% cut needs a target these settings cannot reach. The most they allow is \(most)%.")
        }
        // A target barely above normal does not reliably reduce insulin here; see `minimumMargin`.
        guard target >= WhoopTargetCut.normalTarget + WhoopTargetCut.minimumMargin else {
            return .blocked(
                "A \(cut)% cut is too small to deliver as a target. It would need \(Int(target)) mg/dL, "
                    + "which is close enough to normal that it can raise insulin instead of lowering it."
            )
        }
        return .target(
            Decimal(target),
            delivers: WhoopTargetCut.cutPercent(forTarget: target, halfBasalTarget: halfBasal)
        )
    }
}

// MARK: - The balanced trade

/// Evan set this trade on 2026-12-30: a change to the cut counts only if it reduces lows and adds
/// no more than about five points of time above 180 mg/dL. It lives here rather than in the W4
/// harness because that harness scores forecast error (mean absolute error, missed lows) and has
/// no measure of time above range at all, so it cannot answer this question.
///
/// Both shares are percentages, 0 to 100. `lowShare` is the share of post-workout windows that
/// contained at least one low; `highShare` is the share of readings above 180 in those windows.
/// This is a plain comparison, not a significance test: with few windows the difference can easily
/// be chance, which is what `minimumWindows` guards against.
enum WhoopBalancedGate {
    /// The most time above 180 a change may add, in percentage points.
    static let maxAddedHighPoints = 5.0
    /// Below this many windows on each side, the comparison is not worth acting on.
    static let minimumWindows = 20

    struct Outcome: Equatable {
        let windows: Int
        let lowSharePercent: Double
        let highSharePercent: Double
    }

    enum Verdict: Equatable {
        case keep
        case reject(String)

        var isKeep: Bool { self == .keep }
    }

    static func verdict(
        candidate: Outcome,
        baseline: Outcome,
        minimumWindows: Int = minimumWindows
    ) -> Verdict {
        let fewest = min(candidate.windows, baseline.windows)
        guard fewest >= minimumWindows else {
            return .reject("Not enough windows to judge yet: \(fewest) of \(minimumWindows).")
        }
        let lowsRemoved = baseline.lowSharePercent - candidate.lowSharePercent
        guard lowsRemoved > 0 else {
            return .reject("Did not reduce lows: \(share(candidate.lowSharePercent)) against \(share(baseline.lowSharePercent)).")
        }
        let added = candidate.highSharePercent - baseline.highSharePercent
        guard added <= maxAddedHighPoints else {
            return .reject(
                "Added \(points(added)) above 180, over the \(points(maxAddedHighPoints)) limit, for \(points(lowsRemoved)) fewer lows."
            )
        }
        return .keep
    }

    private static func share(_ value: Double) -> String {
        String(format: "%.1f%%", value)
    }

    private static func points(_ value: Double) -> String {
        String(format: "%.1f points", value)
    }
}

// MARK: - Gym target safety lock

/// Why WHOOP may not change insulin right now, in plain words, or nil when it may.
///
/// This lives in the algorithm sources rather than the app target so the safety rules are
/// covered by the fast test suite and do not need a simulator to verify. `WhoopGymTarget`
/// in the app wraps these, reading the live pump and upload settings.
enum WhoopGymLock {
    /// Another Trio on the same Nightscout can import temp targets and run them on a real pump.
    static func reason(hasSimulatedPump: Bool, uploadsToNightscout: Bool) -> String? {
        guard hasSimulatedPump else { return "Insulin is unchanged. WHOOP only works with the Pump Simulator." }
        guard !uploadsToNightscout else {
            return "Insulin is unchanged. Turn off Nightscout upload first, so a real Trio cannot pick this up."
        }
        return nil
    }

    /// Why a determination must not be enacted while our target is running.
    ///
    /// A running target keeps shaping every dose, so the lock is re-asked at enactment and not
    /// only when the target started. Cancelling in `refresh` alone is too late, because that
    /// runs after a loop has already succeeded.
    static func enactmentBlockReason(
        gymRunning: Bool,
        hasSimulatedPump: Bool,
        uploadsToNightscout: Bool
    ) -> String? {
        guard gymRunning,
              let reason = reason(hasSimulatedPump: hasSimulatedPump, uploadsToNightscout: uploadsToNightscout)
        else { return nil }
        return "WHOOP Gym determination blocked before enactment. " + reason
    }
}

// MARK: - Insulin percentage

/// WHOOP's insulin percentage, shared with the algorithm through UserDefaults because
/// `OpenAPS` is built without the app's resolver. 100 means no change.
struct WhoopInsulinScale: Codable, Equatable {
    static func allowed(mock: Bool, uploading: Bool, preferences: Preferences?) -> Bool {
        guard mock, !uploading, let preferences else { return false }
        // Paired replay showed a higher requested basal with logarithmic dynamic ISF.
        return !preferences.useNewFormula || preferences.sigmoid
    }

    static func combined(active: Bool, user: Decimal, whoop: Int) -> Decimal {
        (active ? user : 100) * Decimal(whoop) / 100
    }

    /// Whether the combined percentage should scale ISF and CR as well as basal.
    ///
    /// The two percentages are multiplied into one number, so one flag has to govern both. Evan's
    /// most-used override is NoSMB, which leaves its own percentage at 100 and turns ISF and CR
    /// scaling off. Reading that flag alone quietly reduced WHOOP's cut to basal only whenever
    /// NoSMB was on. Where the user's own percentage is neutral, nothing of theirs rides on the
    /// flag, so WHOOP's cut keeps scaling everything; where it is not, their setting governs and
    /// `basalOnlyNote` says what that costs.
    static func scalesIsfAndCr(
        whoopActive: Bool,
        overrideActive: Bool,
        userPercentage: Decimal,
        overrideIsfAndCr: Bool
    ) -> Bool {
        guard whoopActive else { return overrideActive ? overrideIsfAndCr : false }
        guard overrideActive else { return true }
        return userPercentage == 100 ? true : overrideIsfAndCr
    }

    /// Plain words for when the user's own override holds WHOOP's cut to basal only, else nil.
    static func basalOnlyNote(
        whoopActive: Bool,
        overrideActive: Bool,
        userPercentage: Decimal,
        overrideIsfAndCr: Bool
    ) -> String? {
        guard whoopActive, overrideActive, !overrideIsfAndCr, userPercentage != 100 else { return nil }
        return "Your own override is set not to scale ISF and carb ratio, so WHOOP's cut is reaching basal only. Corrections are unchanged."
    }

    /// Re-checks pump, upload, and dynamic-ISF safety right before enacting a determination that WHOOP scaled.
    static func enactmentBlockReason(
        usedWhoopScale: Bool,
        hasSimulatedPump: Bool,
        uploadsToNightscout: Bool,
        preferences: Preferences?
    ) -> String? {
        guard usedWhoopScale else { return nil }
        guard hasSimulatedPump else {
            return "WHOOP-scaled determination blocked before enactment: pump is no longer the Pump Simulator."
        }
        guard !uploadsToNightscout else {
            return "WHOOP-scaled determination blocked before enactment: Nightscout upload is enabled."
        }
        guard allowed(mock: true, uploading: false, preferences: preferences) else {
            return "WHOOP-scaled determination blocked before enactment: algorithm preferences disallow scaling."
        }
        return nil
    }

    static let lowest = 70
    static let highest = 100
    static let key = "whoop.scale"
    /// When the service last confirmed a fake pump with upload off.
    static let confirmedKey = "whoop.scaleConfirmedAt"
    /// The confirmation must be newer than this. Trio loops every 5 minutes.
    static let confirmedWithin: TimeInterval = 660

    /// How long the cut lasts before insulin is back to normal.
    ///
    /// Evan set this on 2026-12-30, replacing a six-hour fade. That six hours came from
    /// endurance-exercise research into overnight lows after afternoon aerobic work. He lifts:
    /// 60 to 75 minutes of resistance training, where glycogen depletion is smaller, so a cut
    /// still running five hours later was correcting for something that had passed, and
    /// stacking with autosens while it did.
    static let fadeHours: Double = 3

    /// The full cut is held for this long, then fades to nothing by `fadeHours`.
    ///
    /// Holding it flat first puts the deepest reduction in the window where insulin
    /// sensitivity after resistance training is highest, rather than spending it in the first
    /// minutes and arriving under-strength later. Evan chose the 90-minute hold on 2026-12-30.
    static let holdHours: Double = 1.5

    /// How long after a workout the learner keeps reading glucose to size the next cut.
    ///
    /// Deliberately longer than `fadeHours`. The measured result behind the cut size, lows
    /// after a workout falling from 40% to 23% on 119 held-out workouts, was scored on a
    /// six-hour look-back, and a low at hour four is exactly what the cut exists to prevent.
    /// Shortening this to match the fade would stop counting those lows and quietly shrink
    /// the cut. Evan kept it at six hours on 2026-12-30.
    static let observationHours: Double = 6

    /// Percent of normal insulin, 70 to 100.
    var percent: Int
    /// The workout this followed.
    var workoutEnd: Date
    var reason: String

    /// When the learner stops reading glucose for this workout. Not when the cut ends.
    var end: Date { workoutEnd.addingTimeInterval(Self.observationHours * 3600) }

    /// When insulin is back to normal.
    var fadeEnd: Date { workoutEnd.addingTimeInterval(Self.fadeHours * 3600) }

    /// The full cut for the first `holdHours`, then straight down to none by `fadeHours`,
    /// so insulin is never switched back on in one step.
    func percent(at now: Date) -> Int {
        guard now >= workoutEnd, now < fadeEnd else { return 100 }
        let points = Double(100 - min(Self.highest, max(Self.lowest, percent)))
        let elapsed = now.timeIntervalSince(workoutEnd) / 3600
        let remaining = elapsed <= Self.holdHours
            ? 1
            : (Self.fadeHours - elapsed) / (Self.fadeHours - Self.holdHours)
        return 100 - Int((points * max(0, min(1, remaining))).rounded())
    }

    /// What the algorithm should use now.
    ///
    /// The algorithm runs where the pump and settings cannot be read, so it trusts nothing by itself:
    /// without a fresh confirmation from `WhoopService` it returns 100 and insulin is untouched.
    /// A stored cut therefore survives a restart but stays asleep until the service confirms again.
    /// Evan's master switch: whether WHOOP may change insulin at all.
    static let enabledKey = "whoop.adjustmentsEnabled"

    /// Whether WHOOP is allowed to change insulin.
    ///
    /// Read by the algorithm itself, not only by the app, so that turning it off stops a cut
    /// that is already stored and running rather than only preventing the next one. Absent
    /// means on, so an existing install behaves as before after an update.
    static func adjustmentsEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) == nil || defaults.bool(forKey: enabledKey)
    }

    static func current(_ defaults: UserDefaults = .standard, now: Date = Date()) -> Int {
        guard adjustmentsEnabled(defaults) else { return 100 }
        guard let confirmed = defaults.object(forKey: confirmedKey) as? Date,
              now.timeIntervalSince(confirmed) < confirmedWithin,
              now >= confirmed,
              let data = defaults.data(forKey: key),
              let scale = try? JSONDecoder().decode(Self.self, from: data) else { return 100 }
        return min(highest, max(lowest, scale.percent(at: now)))
    }
}

/// How much to cut after a workout, and what each workout taught.
/// Trio's exponential insulin model: how much of one unit has acted by a given minute.
struct WhoopInsulinCurve {
    static let duration = 600.0
    /// Trio's own default peak, for call sites with no settings to read.
    static let defaultPeak = 75.0
    /// oref's span across its curves: rapid-acting allows 50 to 120, ultra-rapid 35 to 100.
    /// `tau` divides by `1 - 2 * peak / duration`, so a peak at or past half the duration would
    /// blow up. Clamping keeps a stored setting that is absurd from producing a nonsense cut.
    static let peakRange = 30.0 ... 120.0

    let peak: Double
    private let table: [Double]

    /// Lyumjev peaks near 45 minutes, so assuming 75 put every estimate half an hour late.
    init(peak: Double = defaultPeak) {
        let duration = Self.duration
        let safePeak = peak.isFinite
            ? min(max(peak, Self.peakRange.lowerBound), Self.peakRange.upperBound)
            : Self.defaultPeak
        self.peak = safePeak
        let tau = safePeak * (1 - safePeak / duration) / (1 - 2 * safePeak / duration)
        let a = 2 * tau / duration
        let scale = 1 / (1 - a + (1 + a) * exp(-duration / tau))
        let activity = { (m: Double) in (scale / (tau * tau)) * m * (1 - m / duration) * exp(-m / tau) }
        var sum = 0.0
        var out = [0.0]
        for m in 1 ... Int(duration) {
            sum += (activity(Double(m)) + activity(Double(m - 1))) / 2
            out.append(sum)
        }
        table = out
    }

    /// The share of one unit that has acted after this many minutes, 0 to 1.
    func acted(afterMinutes minutes: Double) -> Double {
        guard minutes > 0 else { return 0 }
        guard minutes < Self.duration else { return table[table.count - 1] }
        let i = Int(minutes)
        return table[i] + (table[i + 1] - table[i]) * (minutes - Double(i))
    }

    static let standard = WhoopInsulinCurve()

    static func acted(afterMinutes minutes: Double) -> Double {
        standard.acted(afterMinutes: minutes)
    }
}

/// What a cut delivered as a temp target leaves behind, so the learner can score it later.
///
/// The percentage route is scored from its saved `WhoopInsulinScale`. The target route cannot save
/// one: `WhoopInsulinScale.current()` is what the algorithm reads to scale insulin, and
/// `WhoopService.percentNow` puts it on the Home badge. A scale written only so the learner would
/// find it would make the badge claim a percentage cut on top of the target that is really
/// running. Nothing on a dosing path reads this record; it carries only the window to score.
struct WhoopObservation: Codable, Equatable {
    static let key = "whoop.observation"

    /// The workout this followed. The learner reads glucose from here.
    var workoutEnd: Date

    /// When the learner stops reading glucose for this workout, matching the percentage route so a
    /// lesson means the same thing whichever way the cut was delivered.
    var end: Date { workoutEnd.addingTimeInterval(WhoopInsulinScale.observationHours * 3600) }
}

/// A finished cut waiting to be scored, and which stored record to clear once it has been.
enum WhoopDue: Equatable {
    case percentage(WhoopInsulinScale)
    case target(WhoopObservation)

    var workoutEnd: Date {
        switch self {
        case let .percentage(scale): return scale.workoutEnd
        case let .target(observation): return observation.workoutEnd
        }
    }

    /// When the learner stops reading glucose for this workout.
    var end: Date {
        switch self {
        case let .percentage(scale): return scale.end
        case let .target(observation): return observation.end
        }
    }

    /// How long past the deadline a window is kept while its glucose may still be arriving.
    ///
    /// Trio reads glucose from Nightscout, which backfills once the phone has been online again.
    /// The learner runs the moment the six hours are up, so a window that was merely late looked
    /// exactly like one that was never covered, and was discarded for good. Waiting costs nothing:
    /// the cut it is scoring finished three hours before the window even closed.
    static let grace: TimeInterval = 6 * 3600

    /// When an uncovered window stops being worth waiting for.
    var givingUpAt: Date { end.addingTimeInterval(Self.grace) }

    /// Whether a window whose glucose is still incomplete should be kept rather than dropped.
    func isWorthRetrying(at now: Date) -> Bool { now < givingUpAt }

    /// The window to score now, if either record has reached its deadline.
    ///
    /// The older workout comes first. The learner only accepts workouts in order, so scoring the
    /// newer one first would throw the older one away.
    static func pick(scale: WhoopInsulinScale?, observation: WhoopObservation?, now: Date) -> WhoopDue? {
        [scale.map(WhoopDue.percentage), observation.map(WhoopDue.target)]
            .compactMap { $0 }
            .filter { now >= $0.end }
            .min { $0.workoutEnd < $1.workoutEnd }
    }
}

struct WhoopLearner: Codable, Equatable {
    static let key = "whoop.learner"
    static let maxCut = 30
    static let startingCut = 10
    /// How many past workouts the cut is drawn from.
    static let remembered = 40
    /// Which percentile of those estimates to use. The median under-protects, because
    /// a large share of workouts need no cut at all; measured on real history, this sits
    /// near the best trade between lows afterwards and time spent above 180.
    static let percentile = 60.0
    /// The lowest point a cut is asked to hold, in mg/dL.
    static let floor = 80.0

    /// The cut one workout needed: how much of the insulin that actually acted in the hours
    /// after it would have had to go, to keep the lowest reading at `floor`.
    ///
    /// This is deliberately not a nudge up after a low and down after a high. On a simulated
    /// pump the cut never changes the glucose that follows, so a rule that reacts to lows
    /// never sees itself work and climbs to its limit. Measured on 296 real workouts, that
    /// rule sat at the 30% ceiling for 74% of the time. Asking each workout how much insulin
    /// was too much needs no feedback, and is zero whenever nothing went low.
    static func neededCut(
        glucose: [(date: Date, value: Double)],
        doses: [(date: Date, units: Double)],
        sensitivity: Double,
        curve: WhoopInsulinCurve = .standard
    ) -> Double? {
        guard sensitivity > 0, !glucose.isEmpty, !doses.isEmpty else { return nil }
        var worst = 0.0
        for reading in glucose where reading.value < floor {
            let acted = doses.reduce(0.0) { total, dose in
                let minutes = reading.date.timeIntervalSince(dose.date) / 60
                return total + dose.units * curve.acted(afterMinutes: minutes)
            }
            let lift = acted * sensitivity
            guard lift > 0.1 else { continue }
            worst = max(worst, (floor - reading.value) / lift)
        }
        return min(Double(maxCut) / 100, worst)
    }

    struct Lesson: Codable, Equatable, Identifiable {
        let date: Date
        let cutBefore: Int
        let cutAfter: Int
        let reason: String
        var priorAgreement: Int?
        var priorDirection: Int?
        // Older stored lessons have neither of the fields above nor the one below.
        /// The remembered estimates before this workout was added, so undo can restore them.
        var priorEstimates: [Int]?
        /// Whether glucose went under `floor`. Not the same as needing a cut: a low that no insulin
        /// given since the workout could have caused needs none.
        var wentLow: Bool?
        var id: Date { date }
    }

    var cut = startingCut
    var lessons: [Lesson] = []
    /// The cut each remembered workout needed, newest last, as whole percents.
    var estimates: [Int] = []
    /// Kept so older stored data still decodes.
    var agreeing = 0
    var lastDirection = 0

    /// Records what one workout needed and moves the cut to the chosen percentile of recent
    /// workouts. Because every workout contributes, including the many that needed nothing,
    /// the cut settles where his own history puts it instead of drifting to a limit.
    mutating func learn(from date: Date, needed: Double, wentLow: Bool? = nil) {
        guard lessons.first.map({ date > $0.date }) ?? true else { return }
        let before = cut
        let prior = estimates
        let asPercent = Int((needed * 100).rounded())
        let wentLow = wentLow ?? (asPercent > 0)
        estimates.append(min(Self.maxCut, max(0, asPercent)))
        estimates = Array(estimates.suffix(Self.remembered))
        cut = Self.chosen(from: estimates) ?? before

        let reason: String
        if asPercent == 0, wentLow {
            reason = "Went under \(Int(Self.floor)), but less insulin after this workout would not have helped."
        } else if asPercent == 0 {
            reason = "Nothing went low, so this workout needed no cut."
        } else if asPercent >= Self.maxCut {
            reason = "Would have needed the full \(Self.maxCut)% to hold 80."
        } else {
            reason = "Would have needed \(asPercent)% to hold 80."
        }

        lessons.insert(
            Lesson(
                date: date,
                cutBefore: before,
                cutAfter: cut,
                reason: reason + " Now \(cut)%, from the last \(estimates.count) workouts.",
                priorEstimates: prior,
                wentLow: wentLow
            ),
            at: 0
        )
        lessons = Array(lessons.prefix(50))
    }

    /// Why no workout can be learned from at all right now, or nil when one can.
    ///
    /// Only a loop the pump acted on records the insulin a window needs, and
    /// `OrefDetermination.timestamp` is set by `reportEnacted`, which does not run while dosing
    /// automation is off. So an open loop drops every workout six hours later saying the insulin
    /// record was incomplete, which reads like a data fault rather than a setting. Saying it up
    /// front is the difference between a learner that is paused and one that looks broken.
    static func pausedReason(loopEnacts: Bool) -> String? {
        loopEnacts ? nil
            :
            "Learning is paused while the loop is open: no insulin is enacted, so a workout cannot be scored. Closed Loop on the Pump Simulator starts it again."
    }

    /// The percentile of the remembered estimates that the cut follows.
    static func chosen(from estimates: [Int]) -> Int? {
        guard !estimates.isEmpty else { return nil }
        let sorted = estimates.sorted()
        let rank = percentile / 100 * Double(sorted.count - 1)
        let low = Int(rank.rounded(.down))
        let high = Int(rank.rounded(.up))
        let blended = Double(sorted[low]) + (Double(sorted[high]) - Double(sorted[low])) * (rank - Double(low))
        return min(maxCut, max(0, Int(blended.rounded())))
    }

    /// Tolerant of data written by an older version, so an app update never silently
    /// throws away what the cut has learned and drops back to the starting value.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cut = try c.decodeIfPresent(Int.self, forKey: .cut) ?? Self.startingCut
        lessons = try c.decodeIfPresent([Lesson].self, forKey: .lessons) ?? []
        estimates = try c.decodeIfPresent([Int].self, forKey: .estimates) ?? []
        agreeing = try c.decodeIfPresent(Int.self, forKey: .agreeing) ?? 0
        lastDirection = try c.decodeIfPresent(Int.self, forKey: .lastDirection) ?? 0
        // An older version stored only a cut. Keep it until new workouts outvote it.
        if estimates.isEmpty, cut != Self.startingCut { estimates = [cut] }
    }

    init() {}

    /// Puts the cut back to what it was before this lesson, and drops it from the list.
    mutating func undo(_ lesson: Lesson) {
        guard lessons.first == lesson else { return }
        cut = lesson.priorEstimates.map { Self.chosen(from: $0) ?? Self.startingCut } ?? lesson.cutBefore
        agreeing = lesson.priorAgreement ?? 0
        lastDirection = lesson.priorDirection ?? 0
        if let priorEstimates = lesson.priorEstimates { estimates = priorEstimates }
        lessons.removeFirst()
    }

    /// Takes back what one workout taught, for a session Evan later says was not a workout.
    mutating func forget(workoutEnding end: Date) {
        guard let index = lessons.firstIndex(where: { abs($0.date.timeIntervalSince(end)) < 1 }) else { return }
        let forgotten = lessons.remove(at: index)
        // Lessons run newest first and estimates newest last.
        guard index < estimates.count else { return }
        let newer = Array(estimates.suffix(index))
        // Built from what came before it, which also brings back an estimate it had pushed out.
        let older = forgotten.priorEstimates ?? Array(estimates.dropLast(index + 1))
        estimates = Array((older + newer).suffix(Self.remembered))
        cut = Self.chosen(from: estimates) ?? Self.startingCut
        // Each later lesson remembers the estimates before it, for undo, so it leaves those too.
        for later in 0 ..< index {
            lessons[later].priorEstimates = Array((older + newer.prefix(index - later - 1)).suffix(Self.remembered))
        }
    }
}

/// What the learner knows and how sure it is, for the WHOOP screen. Nothing here doses.
struct WhoopLearningSummary: Equatable {
    struct Kind: Equatable, Identifiable {
        let label: WhoopActivityLabel
        let workouts: Int
        /// How many dipped under `WhoopLearner.floor`. Nil when none of them recorded it.
        let wentLow: Int?
        var id: String { label.rawValue }
    }

    /// Fewer workouts than this are never called settled, however well they agree.
    static let enoughWorkouts = 10
    /// The most the next workout may move a cut that is called settled, in percentage points.
    static let settledWithin = 3

    let workouts: Int
    /// Where one more workout could put the cut: from one that needed nothing to one that needed the most.
    let afterNext: ClosedRange<Int>
    /// Most workouts first.
    let kinds: [Kind]

    var confidence: String {
        guard workouts > 0 else { return "Starting value. Nothing learned yet." }
        if afterNext.upperBound - afterNext.lowerBound > Self.settledWithin {
            return "Still learning. Your next workout could move it to anywhere from "
                + "\(afterNext.lowerBound)% to \(afterNext.upperBound)%."
        }
        return workouts < Self.enoughWorkouts
            ? "Still learning. Too few workouts to be sure."
            : "Settled. One more workout would barely move it."
    }
}

extension Array where Element == WhoopSessionRecord {
    /// The session this phone saw end at that moment, which is how a lesson is matched to one.
    func detected(endingAt end: Date) -> WhoopSessionRecord? {
        first { $0.detectedEnd.map { abs($0.timeIntervalSince(end)) < 1 } ?? false }
    }
}

extension WhoopLearner {
    /// Kinds come from the session ledger at the time of asking, so Evan's later corrections count.
    func summary(sessions: [WhoopSessionRecord]) -> WhoopLearningSummary {
        func cutAfterNext(needing needed: Int) -> Int {
            Self.chosen(from: Array((estimates + [needed]).suffix(Self.remembered))) ?? cut
        }
        // Only the workouts the cut is still drawn from, so the kinds add up to the total.
        let byKind = Dictionary(grouping: lessons.prefix(estimates.count)) { lesson in
            sessions.detected(endingAt: lesson.date)?.resolvedLabel ?? .unknown
        }
        return WhoopLearningSummary(
            workouts: estimates.count,
            afterNext: cutAfterNext(needing: 0) ... cutAfterNext(needing: Self.maxCut),
            kinds: byKind.map { label, lessons in
                let known = lessons.compactMap(\.wentLow)
                return .init(
                    label: label,
                    workouts: lessons.count,
                    wentLow: known.isEmpty ? nil : known.filter { $0 }.count
                )
            }
            .sorted { ($0.workouts, $1.id) > ($1.workouts, $0.id) }
        )
    }
}

/// Only consecutive observed minutes can complete a session. Never bridge a disconnect.
struct WhoopSession: Codable, Equatable {
    // Qualified sessions can finish on the clock when broadcasting stops.
    mutating func expire(at now: Date) -> Date? {
        guard let lastBusy, now.timeIntervalSince(lastBusy) >= 600 else { return nil }
        defer { self = Self() }
        return busy >= 10 && !rejected && now.timeIntervalSince(lastBusy) < 21600 ? lastBusy : nil
    }

    var localID = UUID()
    var startedAt: Date? { firstBusy }
    var qualified: Bool { busy >= 10 && !rejected }
    private var previous: Date?
    private var firstBusy: Date?
    private var busy = 0
    private var quiet = 0
    private var lastBusy: Date?
    private var rejected = false

    var isIdle: Bool { previous == nil }

    init() {}

    /// Tolerant decoding so sessions persisted before `localID`/`firstBusy` existed still restore.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        localID = try c.decodeIfPresent(UUID.self, forKey: .localID) ?? UUID()
        previous = try c.decodeIfPresent(Date.self, forKey: .previous)
        firstBusy = try c.decodeIfPresent(Date.self, forKey: .firstBusy)
        busy = try c.decodeIfPresent(Int.self, forKey: .busy) ?? 0
        quiet = try c.decodeIfPresent(Int.self, forKey: .quiet) ?? 0
        lastBusy = try c.decodeIfPresent(Date.self, forKey: .lastBusy)
        rejected = try c.decodeIfPresent(Bool.self, forKey: .rejected) ?? false
    }

    mutating func reject() { rejected = true }

    mutating func finishMinute(_ bpm: Double, at date: Date) -> Date? {
        if let previous, floor(date.timeIntervalSince1970 / 60) - floor(previous.timeIntervalSince1970 / 60) != 1 {
            self = Self()
        }
        previous = date
        if bpm >= 110 {
            if firstBusy == nil { firstBusy = date }
            busy += 1
            lastBusy = date
            quiet = 0
            return nil
        }
        quiet += 1
        guard quiet >= 10 else { return nil }
        defer { self = Self() }
        return busy >= 10 && !rejected ? lastBusy : nil
    }
}

enum WhoopWindow {
    /// The longest gap between two loops that still counts as a full record, in seconds.
    static let longestLoopGap: TimeInterval = 30 * 60

    /// Whether the loop ran often enough to know how much insulin acted. Missed glucose arrives
    /// later but missed loops never do, and counting too little insulin overstates the cut needed.
    static func isCovered(byLoops loops: [Date], from start: Date, to end: Date) -> Bool {
        let times = [start] + loops.filter { $0 > start && $0 < end }.sorted() + [end]
        return zip(times, times.dropFirst()).allSatisfy { $1.timeIntervalSince($0) <= longestLoopGap }
    }

    /// What one loop asked of the pump. No rate means it left the pump as it was.
    struct BasalOrder {
        let date: Date
        let rate: Double?
        let minutes: Double?
    }

    /// The basal that ran between `start` and `end`, one dose per loop, in date order.
    ///
    /// A loop content with the running rate stores none. Reading that as zero would lose most of
    /// the insulin and make every low look like it needed a bigger cut. So a rate runs until it is
    /// replaced, cancelled or out of time, and then the pump is back on its schedule.
    static func basal(
        _ orders: [BasalOrder],
        from start: Date,
        to end: Date,
        scheduled: (Date) -> Double
    ) -> [(date: Date, units: Double)] {
        guard let first = orders.first else { return [] }
        // With no loop before `start`, the schedule was running until the first one.
        let orders = [BasalOrder(date: min(start, first.date), rate: nil, minutes: nil)] + orders
        var running: (rate: Double, until: Date)?
        var doses: [(date: Date, units: Double)] = []
        for (index, order) in orders.enumerated() {
            if let rate = order.rate {
                let minutes = order.minutes ?? 30
                running = minutes > 0 ? (rate, order.date.addingTimeInterval(minutes * 60)) : nil
            }
            let from = max(order.date, start)
            let to = min(index + 1 < orders.count ? orders[index + 1].date : end, end)
            guard to > from else { continue }
            let back = min(max(running?.until ?? from, from), to)
            let units = ((running?.rate ?? 0) * back.timeIntervalSince(from) + scheduled(back) * to.timeIntervalSince(back)) /
                3600
            if units > 0 { doses.append((date: from, units: units)) }
        }
        return doses
    }

    // Use one median per five-minute interval. Require at least 9 of 12 in every hour.
    static func values(_ readings: [(Date, Double)], since start: Date) -> [Double]? {
        var bins = Array(repeating: [Double](), count: 72)
        for (time, value) in readings where value.isFinite && value > 0 {
            let elapsed = time.timeIntervalSince(start)
            guard elapsed >= 0, elapsed < 21600 else { continue }
            bins[Int(elapsed / 300)].append(value)
        }
        for offset in stride(from: 0, to: 72, by: 12) {
            guard bins[offset ..< offset + 12].filter({ !$0.isEmpty }).count >= 9 else { return nil }
        }
        return bins.compactMap { $0.isEmpty ? nil : $0.sorted()[$0.count / 2] }
    }
}

// Service identifiers from https://github.com/ryanbr/noop/blob/main/docs/PROTOCOL.md
// Discovery is a capability hint, never proof of identity or a valid live measurement.
enum WhoopProfile {
    static let four = "61080001-8D6D-82B8-614A-1C8CB0F8DCC6"
    static let five = "FD4B0001-CCE1-4033-93CE-002D5875F58A"

    static func label(_ services: [String]) -> String {
        let ids = Set(services.map { $0.uppercased() })
        switch (ids.contains(four), ids.contains(five)) {
        case (true, false): return "WHOOP 4 service"
        case (false, true): return "WHOOP 5 / MG service"
        default: return "Unverified heart rate device"
        }
    }
}

// MARK: - Connectivity and Diagnostics

/// Phone Bluetooth availability, tracked separately from the strap link and reading freshness.
enum WhoopBluetoothAvailability: String, Equatable, Codable {
    case poweredOn
    case poweredOff
    case unauthorized
    case unsupported
    case starting

    var label: String {
        switch self {
        case .poweredOn: return "On"
        case .poweredOff: return "Off"
        case .unauthorized: return "Permission denied"
        case .unsupported: return "Unsupported"
        case .starting: return "Starting"
        }
    }
}

/// Strap Bluetooth link state, tracked separately from reading freshness.
enum WhoopStrapConnection: String, Equatable, Codable {
    case notPaired
    case connecting
    case connected
    case reconnecting
    case disconnected
    case demo

    var label: String {
        switch self {
        case .notPaired: return "Not paired"
        case .connecting: return "Connecting"
        case .connected: return "Connected"
        case .reconnecting: return "Reconnecting"
        case .disconnected: return "Disconnected"
        case .demo: return "Demo"
        }
    }

    var isConnected: Bool { self == .connected || self == .demo }
}

/// Whether standard Heart Rate Measurement (2A37) notifications are enabled on the strap.
enum WhoopHeartRateUpdates: Equatable {
    case notConnected
    case enabling
    case enabled
    case disabled
    case serviceMissing
    case failed(String)

    var label: String {
        switch self {
        case .notConnected: return "Waiting for connection"
        case .enabling: return "Enabling"
        case .enabled: return "Enabled"
        case .disabled: return "Disabled"
        case .serviceMissing: return "Not available (enable Heart Rate Broadcast)"
        case let .failed(reason): return "Failed: \(reason)"
        }
    }

    var isEnabled: Bool { self == .enabled }

    var isUnavailable: Bool {
        switch self {
        case .disabled,
             .failed,
             .serviceMissing: return true
        case .enabled,
             .enabling,
             .notConnected: return false
        }
    }
}

/// Latest reconnect or connection lifecycle result retained on the phone for diagnosis.
struct WhoopReconnectResult: Equatable, Codable {
    let date: Date
    let message: String
}

/// Single evaluated connectivity state shared by Home and WHOOP details.
struct WhoopConnectivitySnapshot: Equatable {
    enum BadgeKind: Equatable {
        case live(Int)
        case hrDelayed
        case reconnecting
        case bluetoothOff
        case bluetoothUnauthorized
        case bluetoothUnsupported
        case notPaired
    }

    enum TroubleshootingKind: Equatable {
        case none
        case bluetoothOff
        case bluetoothUnauthorized
        case lostConnection
        case delayedReadings
        case heartRateUpdatesUnavailable
    }

    let badge: BadgeKind
    let troubleshooting: TroubleshootingKind
    /// True only when connected (or demo) and a valid reading arrived within the freshness window.
    let isFresh: Bool
    /// Live heart rate only. Nil whenever disconnected, Bluetooth is off, or readings are delayed.
    let liveHeartRate: Int?
    /// Retained across disconnect and Bluetooth loss for diagnosis.
    let lastValidReadingAt: Date?
    /// Non-negative elapsed time since `lastValidReadingAt`, if any.
    let secondsSinceLastValidReading: TimeInterval?

    var badgeLabel: String {
        switch badge {
        case let .live(bpm): return "WHOOP · ♥ \(bpm)"
        case .hrDelayed: return "WHOOP · HR delayed"
        case .reconnecting: return "WHOOP · Reconnecting"
        case .bluetoothOff: return "WHOOP · Bluetooth off"
        case .bluetoothUnauthorized: return "WHOOP · Allow BT"
        case .bluetoothUnsupported: return "WHOOP · No BT"
        case .notPaired: return "WHOOP · Pair"
        }
    }

    var summary: String {
        switch badge {
        case let .live(bpm): return "Live · \(bpm) bpm"
        case .hrDelayed: return "Connected · HR delayed"
        case .reconnecting: return "Lost link · Reconnecting"
        case .bluetoothOff: return "Bluetooth off"
        case .bluetoothUnauthorized: return "Bluetooth permission denied"
        case .bluetoothUnsupported: return "Bluetooth unsupported"
        case .notPaired: return "No WHOOP paired"
        }
    }
}

enum WhoopConnectivity {
    static let staleAfter: TimeInterval = 120
    /// Tolerates a lagging UI clock (e.g. Home's 30-second timer) behind a newly arrived reading
    /// without accepting implausibly far-future timestamps.
    static let clockLagTolerance: TimeInterval = 60

    static func isFresh(
        lastValidReadingAt: Date?,
        now: Date = Date(),
        staleAfter: TimeInterval = staleAfter,
        clockLagTolerance: TimeInterval = clockLagTolerance
    ) -> Bool {
        guard let lastValidReadingAt else { return false }
        let age = now.timeIntervalSince(lastValidReadingAt)
        return age >= -clockLagTolerance && age <= staleAfter
    }

    static func evaluate(
        bluetooth: WhoopBluetoothAvailability,
        connection: WhoopStrapConnection,
        heartRateUpdates: WhoopHeartRateUpdates,
        heartRate: Int?,
        lastValidReadingAt: Date?,
        isDemo: Bool,
        now: Date = Date(),
        staleAfter: TimeInterval = staleAfter
    ) -> WhoopConnectivitySnapshot {
        let elapsed = lastValidReadingAt.map { max(0, now.timeIntervalSince($0)) }

        if isDemo {
            let fresh = isFresh(lastValidReadingAt: lastValidReadingAt, now: now, staleAfter: staleAfter)
            if fresh, let bpm = heartRate {
                return WhoopConnectivitySnapshot(
                    badge: .live(bpm),
                    troubleshooting: .none,
                    isFresh: true,
                    liveHeartRate: bpm,
                    lastValidReadingAt: lastValidReadingAt,
                    secondsSinceLastValidReading: elapsed
                )
            }
            return WhoopConnectivitySnapshot(
                badge: .hrDelayed,
                troubleshooting: .delayedReadings,
                isFresh: false,
                liveHeartRate: nil,
                lastValidReadingAt: lastValidReadingAt,
                secondsSinceLastValidReading: elapsed
            )
        }

        switch bluetooth {
        case .poweredOff:
            return WhoopConnectivitySnapshot(
                badge: .bluetoothOff,
                troubleshooting: .bluetoothOff,
                isFresh: false,
                liveHeartRate: nil,
                lastValidReadingAt: lastValidReadingAt,
                secondsSinceLastValidReading: elapsed
            )
        case .unauthorized:
            return WhoopConnectivitySnapshot(
                badge: .bluetoothUnauthorized,
                troubleshooting: .bluetoothUnauthorized,
                isFresh: false,
                liveHeartRate: nil,
                lastValidReadingAt: lastValidReadingAt,
                secondsSinceLastValidReading: elapsed
            )
        case .unsupported:
            return WhoopConnectivitySnapshot(
                badge: .bluetoothUnsupported,
                troubleshooting: .none,
                isFresh: false,
                liveHeartRate: nil,
                lastValidReadingAt: lastValidReadingAt,
                secondsSinceLastValidReading: elapsed
            )
        case .poweredOn,
             .starting:
            break
        }

        switch connection {
        case .notPaired:
            return WhoopConnectivitySnapshot(
                badge: .notPaired,
                troubleshooting: .none,
                isFresh: false,
                liveHeartRate: nil,
                lastValidReadingAt: lastValidReadingAt,
                secondsSinceLastValidReading: elapsed
            )
        case .connecting,
             .disconnected,
             .reconnecting:
            // Never display a retained reading as live while the Bluetooth link is down.
            return WhoopConnectivitySnapshot(
                badge: .reconnecting,
                troubleshooting: .lostConnection,
                isFresh: false,
                liveHeartRate: nil,
                lastValidReadingAt: lastValidReadingAt,
                secondsSinceLastValidReading: elapsed
            )
        case .connected,
             .demo:
            let fresh = isFresh(lastValidReadingAt: lastValidReadingAt, now: now, staleAfter: staleAfter)
            if fresh, let bpm = heartRate {
                return WhoopConnectivitySnapshot(
                    badge: .live(bpm),
                    troubleshooting: .none,
                    isFresh: true,
                    liveHeartRate: bpm,
                    lastValidReadingAt: lastValidReadingAt,
                    secondsSinceLastValidReading: elapsed
                )
            }
            let troubleshooting: WhoopConnectivitySnapshot.TroubleshootingKind =
                heartRateUpdates.isUnavailable ? .heartRateUpdatesUnavailable : .delayedReadings
            return WhoopConnectivitySnapshot(
                badge: .hrDelayed,
                troubleshooting: troubleshooting,
                isFresh: false,
                liveHeartRate: nil,
                lastValidReadingAt: lastValidReadingAt,
                secondsSinceLastValidReading: elapsed
            )
        }
    }

    static func elapsedDescription(_ seconds: TimeInterval?) -> String {
        guard let seconds else { return "None yet" }
        let whole = Int(max(0, seconds).rounded(.down))
        if whole < 5 { return "Just now" }
        if whole < 60 { return "\(whole)s ago" }
        let minutes = whole / 60
        let remSeconds = whole % 60
        if minutes < 60 {
            return remSeconds == 0 ? "\(minutes)m ago" : "\(minutes)m \(remSeconds)s ago"
        }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        return remMinutes == 0 ? "\(hours)h ago" : "\(hours)h \(remMinutes)m ago"
    }
}

/// One quiet alert per interruption. A connection alone cannot end an outage.
struct WhoopOutage {
    enum Action: Equatable {
        case schedule(TimeInterval)
        case cancel
    }

    static let delay: TimeInterval = 300
    private(set) var scheduledFor: Date?

    mutating func update(monitoring: Bool, lastSample: Date?, fresh: Bool, now: Date) -> Action? {
        guard monitoring, let lastSample, lastSample <= now, !fresh else {
            guard scheduledFor != nil else { return nil }
            scheduledFor = nil
            return .cancel
        }
        guard scheduledFor == nil else { return nil }
        let deadline = lastSample.addingTimeInterval(Self.delay)
        scheduledFor = deadline
        return .schedule(max(1, deadline.timeIntervalSince(now)))
    }
}

/// When a connected but silent strap has its link dropped and rebuilt without being asked.
enum WhoopLinkReset {
    static let silence: TimeInterval = 300
    static let interval: TimeInterval = 900

    static func isDue(lastSample: Date?, connectedAt: Date?, lastReset: Date?, now: Date) -> Bool {
        let quietSince = max(lastSample ?? .distantPast, connectedAt ?? .distantPast)
        return now.timeIntervalSince(quietSince) >= silence
            && now.timeIntervalSince(lastReset ?? .distantPast) >= interval
    }
}

/// Keep the last contiguous run of beat intervals separate from ordinary BPM.
struct WhoopBeatWindow {
    private var intervals = [Double]()
    private var receivedAt: Date?
    var hasTiming: Bool { !intervals.isEmpty }
    var milliseconds: Double? { WhoopScore.rmssd(intervals) }

    mutating func append(_ seconds: [Double], at now: Date) {
        if let receivedAt, !(0 ... 10).contains(now.timeIntervalSince(receivedAt)) {
            intervals.removeAll(keepingCapacity: true)
        }
        receivedAt = now
        if seconds.isEmpty { intervals.removeAll(keepingCapacity: true) }
        for value in seconds {
            guard (0.3 ... 2).contains(value) else {
                intervals.removeAll(keepingCapacity: true)
                continue
            }
            intervals.append(value)
        }
        if intervals.count > 300 { intervals.removeFirst(intervals.count - 300) }
    }
}

/// Local retrospective context only. Export timestamps cannot prove when a score was first available.
struct WhoopArchive: Codable, Equatable {
    struct Cycle: Codable, Equatable {
        let start: Date
        let recovery, hrv, restingHR, strain, sleepMinutes: Double?
    }

    struct Workout: Codable, Equatable {
        let start, end: Date
        let sport: String
        let strain: Double?
    }

    static let maxBytes = 8_000_000

    var cycles: [Cycle] = []
    var workouts: [Workout] = []
    var latest: Cycle? { cycles.first }
    var medianHRV: Double? {
        let values = cycles.dropFirst().prefix(28).compactMap(\.hrv).sorted()
        guard values.count >= 7 else { return nil }
        return (values[(values.count - 1) / 2] + values[values.count / 2]) / 2
    }

    enum ImportError: Error, Equatable { case invalidFile, ambiguousRow, fileTooLarge }

    // WHOOP exports use one line per record. Reject malformed quotes and unexpected column counts.
    static func fields(_ line: Substring) throws -> [String] {
        var result = [String]()
        var field = ""
        var quoted = false
        var closed = false
        for c in line {
            if c == ",", !quoted {
                result.append(field)
                field = ""
                closed = false
            } else if c == "\"" {
                if closed { field.append(c) }
                else if !quoted, !field.isEmpty { throw ImportError.invalidFile }
                quoted.toggle()
                closed = !quoted
            } else {
                guard !closed else { throw ImportError.invalidFile }
                field.append(c)
            }
        }
        guard !quoted else { throw ImportError.invalidFile }
        result.append(field)
        return result
    }

    mutating func load(_ data: Data) throws {
        guard data.count <= Self.maxBytes else { throw ImportError.fileTooLarge }
        guard let csv = String(data: data, encoding: .utf8) else { throw ImportError.invalidFile }
        let lines = csv.drop(while: { $0 == "\u{feff}" }).split(whereSeparator: { $0.isNewline })
        guard lines.count > 1, let first = lines.first else { throw ImportError.invalidFile }
        let header = try Self.fields(first)
        guard Set(header).count == header.count else { throw ImportError.invalidFile }
        let workout = header.contains("Workout start time")
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ssXXXXX"
        format.isLenient = false
        var days = [Cycle]()
        var sessions = [Workout]()
        var seen = Set<Date>()
        for line in lines.dropFirst() {
            let values = try Self.fields(line)
            guard values.count == header.count else { throw ImportError.invalidFile }
            let row = Dictionary(uniqueKeysWithValues: zip(header, values))
            guard let zone = row["Cycle timezone"], zone.hasPrefix("UTC") else { throw ImportError.invalidFile }
            func date(_ key: String) throws -> Date {
                guard let raw = row[key], let value = format.date(from: raw + String(zone.dropFirst(3))) else {
                    throw ImportError.invalidFile
                }
                return value
            }
            func number(_ key: String, _ range: ClosedRange<Double>) throws -> Double? {
                guard let raw = row[key] else { throw ImportError.invalidFile }
                if raw.isEmpty { return nil }
                guard let n = Double(raw), n.isFinite, range.contains(n) else { throw ImportError.invalidFile }
                return n
            }
            let start = try date(workout ? "Workout start time" : "Cycle start time")
            guard seen.insert(start).inserted else { throw ImportError.ambiguousRow }
            if workout {
                let end = try date("Workout end time")
                guard end > start, let sport = row["Activity name"], !sport.isEmpty else { throw ImportError.invalidFile }
                sessions.append(try Workout(start: start, end: end, sport: sport, strain: number("Activity Strain", 0 ... 21)))
            } else {
                days.append(try Cycle(
                    start: start, recovery: number("Recovery score %", 0 ... 100),
                    hrv: number("Heart rate variability (ms)", 0 ... 1000),
                    restingHR: number("Resting heart rate (bpm)", 0 ... 300),
                    strain: number("Day Strain", 0 ... 21), sleepMinutes: number("Asleep duration (min)", 0 ... 1440)
                ))
            }
        }
        if workout { workouts = sessions.sorted { $0.start > $1.start } }
        else { cycles = days.sorted { $0.start > $1.start } }
    }
}

/// Manages local storage for imported WHOOP CSV history, excluded from backups and isolated from therapy.
struct WhoopHistoryStore: Sendable {
    static let defaultFileName = "mark-e-whoop-history.json"
    static var defaultFileURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent(defaultFileName)
    }

    static var defaultStore: WhoopHistoryStore {
        WhoopHistoryStore(fileURL: defaultFileURL)
    }

    let fileURL: URL

    func fileExists() -> Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    /// The name the system gives the backup-exclusion flag on disk, for both Apple platforms.
    static let backupExclusionAttribute = "com.apple.metadata:com_apple_backup_excludeItem"

    /// Whether this file is kept out of device backups.
    ///
    /// `URLResourceValues` is the documented route, but its cache is not reliably cleared by
    /// `removeCachedResourceValue`, so it intermittently reports a stale `false` for a file that
    /// is in fact excluded. That matters twice over: `load` and `importCSV` branch on this to
    /// decide whether to re-apply the flag, and a false negative here is what made the privacy
    /// test fail about one run in three while the flag was provably set on disk. So a `true`
    /// from the resource value is trusted, and anything else falls back to the attribute itself,
    /// which is the ground truth the system actually reads.
    func isExcludedFromBackup() throws -> Bool {
        var fresh = fileURL
        fresh.removeCachedResourceValue(forKey: .isExcludedFromBackupKey)
        if try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true { return true }
        return getxattr(fileURL.path, Self.backupExclusionAttribute, nil, 0, 0, 0) > 0
    }

    private func applyBackupExclusion(to url: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = url
        try mutable.setResourceValues(values)
    }

    func load() throws -> WhoopArchive {
        guard fileExists() else { return WhoopArchive() }
        let data = try Data(contentsOf: fileURL)
        let archive = try JSONDecoder().decode(WhoopArchive.self, from: data)
        if (try? isExcludedFromBackup()) != true {
            try? applyBackupExclusion(to: fileURL)
        }
        return archive
    }

    func importCSV(data: Data, into previous: WhoopArchive) throws -> WhoopArchive {
        var next = previous
        try next.load(data)
        let encoded = try JSONEncoder().encode(next)
        let directory = fileURL.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let tempURL = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tempURL) }
        #if os(iOS)
            try encoded.write(to: tempURL, options: [.atomic, .completeFileProtection])
        #else
            try encoded.write(to: tempURL, options: [.atomic])
        #endif
        try applyBackupExclusion(to: tempURL)
        if fm.fileExists(atPath: fileURL.path) {
            _ = try fm.replaceItemAt(fileURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: fileURL)
        }
        if (try? isExcludedFromBackup()) != true {
            try applyBackupExclusion(to: fileURL)
        }
        return next
    }

    func importCSV(from url: URL, into previous: WhoopArchive) throws -> WhoopArchive {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let data = try input.read(upToCount: WhoopArchive.maxBytes + 1) ?? Data()
        return try importCSV(data: data, into: previous)
    }

    func remove() throws {
        guard fileExists() else { return }
        try FileManager.default.removeItem(at: fileURL)
    }

    static func pickerErrorMessage(for error: Error) -> String? {
        if (error as? CocoaError)?.code == .userCancelled { return nil }
        return "Could not open the selected file. Previous history is unchanged."
    }

    static func importErrorMessage(for error: Error) -> String {
        guard let importError = error as? WhoopArchive.ImportError else {
            return "Import failed. Check the original WHOOP CSV. Previous history is unchanged."
        }
        switch importError {
        case .ambiguousRow:
            return "Import failed because duplicate timestamps were found. Previous history is unchanged."
        case .fileTooLarge:
            return "Import failed because the CSV file is larger than 8 MB. Previous history is unchanged."
        case .invalidFile:
            return "Import failed. Check the original WHOOP CSV. Previous history is unchanged."
        }
    }
}

// MARK: - W3 Session Reconciliation Ledger

/// Classification for a detected or imported workout session.
enum WhoopActivityLabel: String, Codable, Equatable, CaseIterable {
    case cardio
    case lifting
    case walk
    case other
    case unknown
    case dismissed

    init(whoopSport: String) {
        let lower = whoopSport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("weight") || lower.contains("strength") || lower.contains("lift") || lower.contains("functional") {
            self = .lifting
        } else if lower.contains("walk") || lower.contains("hik") {
            self = .walk
        } else if lower.contains("run") || lower.contains("cycl") || lower.contains("bik") ||
            lower.contains("swim") || lower.contains("row") || lower.contains("cardio") ||
            lower.contains("hiit") || lower.contains("stair") || lower.contains("elliptical") ||
            lower.contains("spin")
        {
            self = .cardio
        } else if lower.isEmpty {
            self = .unknown
        } else {
            self = .other
        }
    }

    init(answer: WhoopAnswer) {
        switch answer {
        case .cardio: self = .cardio
        case .lifting: self = .lifting
        case .neither: self = .dismissed
        }
    }
}

/// One reconciled WHOOP workout record (API v2 UUID string or deterministic CSV identifier).
struct WhoopWorkoutRecord: Codable, Equatable, Identifiable {
    let whoopID: String
    var start: Date
    var end: Date
    var sport: String
    var strain: Double?
    var updatedAt: Date
    var firstSeenAt: Date
    var deleted: Bool = false

    var id: String { whoopID }
    var derivedLabel: WhoopActivityLabel { WhoopActivityLabel(whoopSport: sport) }

    /// Synthesizes a deterministic ID for offline CSV rows that lack API v2 UUIDs.
    static func fromCSV(_ workout: WhoopArchive.Workout, firstSeenAt: Date) -> WhoopWorkoutRecord {
        let id = "csv-\(Int(workout.start.timeIntervalSince1970))-\(Int(workout.end.timeIntervalSince1970))"
        return WhoopWorkoutRecord(
            whoopID: id,
            start: workout.start,
            end: workout.end,
            sport: workout.sport,
            strain: workout.strain,
            updatedAt: firstSeenAt,
            firstSeenAt: firstSeenAt,
            deleted: false
        )
    }
}

/// One durable session record linking local detections, Evan's corrections, and WHOOP workouts.
struct WhoopSessionRecord: Codable, Equatable, Identifiable {
    enum MatchState: String, Codable, Equatable {
        case unmatched
        case matched
        case ambiguous
    }

    let localID: UUID
    var detectedStart: Date?
    var detectedEnd: Date?
    var detectedLabel: WhoopActivityLabel?
    var userLabel: WhoopActivityLabel?
    var userUpdatedAt: Date?
    var whoopID: String?
    var whoopSport: String?
    var whoopStart: Date?
    var whoopEnd: Date?
    var whoopUpdatedAt: Date?
    var whoopDeleted: Bool = false
    var matchState: MatchState = .unmatched
    var candidateWhoopIDs: [String] = []
    var revision: Int = 1

    var id: UUID { localID }

    var effectiveStart: Date? { whoopDeleted ? detectedStart : (whoopStart ?? detectedStart) }
    var effectiveEnd: Date? { whoopDeleted ? detectedEnd : (whoopEnd ?? detectedEnd) }

    /// Evan's correction always wins over WHOOP edits, re-syncs, or deletions.
    var resolvedLabel: WhoopActivityLabel {
        if let userLabel { return userLabel }
        if !whoopDeleted, let whoopSport { return WhoopActivityLabel(whoopSport: whoopSport) }
        return detectedLabel ?? .unknown
    }

    var isDismissed: Bool { userLabel == .dismissed }

    var trainingExampleEligible: Bool {
        guard !isDismissed else { return false }
        if whoopDeleted, detectedStart == nil, userLabel == nil { return false }
        return resolvedLabel != .unknown
    }
}

/// Derived learning example carrying source provenance; never emitted for dismissed or deleted WHOOP-only records.
struct WhoopTrainingExample: Codable, Equatable, Identifiable {
    let localID: UUID
    let whoopID: String?
    let start: Date
    let end: Date
    let label: WhoopActivityLabel
    let whoopOriginalSport: String?
    let correctedByUser: Bool
    let revision: Int
    var id: UUID { localID }
}

/// Separates missed workouts from false detections when reviewing reconciliation quality.
struct WhoopDetectionReport: Equatable {
    let matchedCount: Int
    let ambiguousCount: Int
    let missedWorkouts: [String]
    let falseDetections: [UUID]
    let correctedCount: Int
}

/// Reconciles local detections, Evan's corrections, and WHOOP workouts with stable IDs and deduplication.
struct WhoopSessionLedger: Codable, Equatable {
    static let defaultsKey = "whoop.sessionLedger"
    static let minimumOverlapFraction = 0.25
    static let minimumOverlapSeconds: TimeInterval = 300

    private(set) var sessions: [WhoopSessionRecord] = []
    private(set) var workoutsByID: [String: WhoopWorkoutRecord] = [:]
    private(set) var dataVersion: Int = 0
    private(set) var derivedExampleVersion: Int = -1
    private(set) var cachedTrainingExamples: [WhoopTrainingExample] = []

    /// Records or updates a local automatic detection with a stable `localID` and reconciles against known workouts.
    @discardableResult mutating func recordDetection(
        localID: UUID = UUID(),
        start: Date,
        end: Date,
        label: WhoopActivityLabel? = nil
    ) -> UUID {
        guard end > start else { return localID }
        if let idx = sessions.firstIndex(where: { $0.localID == localID }) {
            sessions[idx].detectedStart = start
            sessions[idx].detectedEnd = end
            if let label { sessions[idx].detectedLabel = label }
            sessions[idx].revision += 1
        } else {
            sessions.append(WhoopSessionRecord(
                localID: localID,
                detectedStart: start,
                detectedEnd: end,
                detectedLabel: label
            ))
        }
        reconcile()
        invalidateDerived()
        return localID
    }

    /// Applies Evan's correction or dismissal. Always takes precedence over WHOOP labels across syncs and edits.
    mutating func applyCorrection(localID: UUID, label: WhoopActivityLabel, at date: Date) {
        guard let idx = sessions.firstIndex(where: { $0.localID == localID }) else { return }
        sessions[idx].userLabel = label
        sessions[idx].userUpdatedAt = date
        sessions[idx].revision += 1
        invalidateDerived()
    }

    /// Explicitly binds an ambiguous or unmatched local session to a known WHOOP workout ID.
    mutating func bind(localID: UUID, to whoopID: String) -> Bool {
        guard let sessionIdx = sessions.firstIndex(where: { $0.localID == localID }),
              let workout = workoutsByID[whoopID],
              !workout.deleted
        else { return false }
        if let otherIdx = sessions.firstIndex(where: { $0.whoopID == whoopID && $0.localID != localID }) {
            sessions[otherIdx].whoopID = nil
            sessions[otherIdx].whoopSport = nil
            sessions[otherIdx].whoopStart = nil
            sessions[otherIdx].whoopEnd = nil
            sessions[otherIdx].whoopUpdatedAt = nil
            sessions[otherIdx].whoopDeleted = false
            sessions[otherIdx].matchState = .unmatched
            sessions[otherIdx].revision += 1
        }
        applyWorkout(workout, to: &sessions[sessionIdx])
        reconcile()
        invalidateDerived()
        return true
    }

    /// Syncs a batch of WHOOP workouts (new arrivals, edits, deletions). Ignores stale revisions and never triggers dosing.
    @discardableResult mutating func sync(workouts incoming: [WhoopWorkoutRecord]) -> Bool {
        var changed = false
        for workout in incoming {
            guard workout.deleted || workout.end > workout.start else { continue }
            if let existing = workoutsByID[workout.whoopID] {
                guard workout.updatedAt >= existing.updatedAt else { continue }
                var updated = workout
                updated.firstSeenAt = min(existing.firstSeenAt, workout.firstSeenAt)
                guard updated != existing else { continue }
                workoutsByID[workout.whoopID] = updated
                changed = true
            } else {
                workoutsByID[workout.whoopID] = workout
                changed = true
            }
        }
        if changed {
            reconcile()
            invalidateDerived()
        }
        return changed
    }

    /// Deterministically reconciles local detections and WHOOP workouts without guessing ambiguous overlaps.
    mutating func reconcile() {
        var boundWhoopIDs = Set<String>()

        // 1. Refresh already-bound sessions; preserve user corrections even on edit or deletion.
        for idx in sessions.indices {
            guard let whoopID = sessions[idx].whoopID, let workout = workoutsByID[whoopID] else { continue }
            boundWhoopIDs.insert(whoopID)
            if sessions[idx].whoopSport != workout.sport ||
                sessions[idx].whoopStart != workout.start ||
                sessions[idx].whoopEnd != workout.end ||
                sessions[idx].whoopUpdatedAt != workout.updatedAt ||
                sessions[idx].whoopDeleted != workout.deleted
            {
                applyWorkout(workout, to: &sessions[idx])
            }
        }

        // 2. Gather unmatched local sessions and unbound active WHOOP workouts.
        let unmatchedSessionIndices = sessions.indices.filter {
            sessions[$0].whoopID == nil && sessions[$0].detectedStart != nil && sessions[$0].detectedEnd != nil
        }
        let activeUnboundWorkouts = workoutsByID.values
            .filter { !$0.deleted && !boundWhoopIDs.contains($0.whoopID) }
            .sorted { $0.start < $1.start }

        var candidatesBySession: [Int: [WhoopWorkoutRecord]] = [:]
        var sessionsByWorkout: [String: [Int]] = [:]
        for idx in unmatchedSessionIndices {
            guard let start = sessions[idx].detectedStart, let end = sessions[idx].detectedEnd else { continue }
            let matches = activeUnboundWorkouts.filter { Self.overlaps(start, end, $0.start, $0.end) }
            if !matches.isEmpty {
                candidatesBySession[idx] = matches
                for workout in matches {
                    sessionsByWorkout[workout.whoopID, default: []].append(idx)
                }
            }
        }

        var reservedAmbiguousWhoopIDs = Set<String>()
        for idx in unmatchedSessionIndices {
            guard let candidates = candidatesBySession[idx] else {
                sessions[idx].matchState = .unmatched
                sessions[idx].candidateWhoopIDs = []
                continue
            }
            if candidates.count == 1, let only = candidates.first, sessionsByWorkout[only.whoopID]?.count == 1 {
                applyWorkout(only, to: &sessions[idx])
                boundWhoopIDs.insert(only.whoopID)
            } else {
                sessions[idx].matchState = .ambiguous
                let ids = candidates.map(\.whoopID).sorted()
                sessions[idx].candidateWhoopIDs = ids
                ids.forEach { reservedAmbiguousWhoopIDs.insert($0) }
            }
        }

        // 3. Emit one WHOOP-only session record for each unbound, non-ambiguous, non-deleted workout.
        for workout in activeUnboundWorkouts
            where !boundWhoopIDs.contains(workout.whoopID) && !reservedAmbiguousWhoopIDs.contains(workout.whoopID)
        {
            var record = WhoopSessionRecord(localID: UUID())
            applyWorkout(workout, to: &record)
            sessions.append(record)
            boundWhoopIDs.insert(workout.whoopID)
        }

        sessions.sort { lhs, rhs in
            let l = lhs.effectiveStart ?? .distantPast
            let r = rhs.effectiveStart ?? .distantPast
            if l != r { return l < r }
            return lhs.localID.uuidString < rhs.localID.uuidString
        }
    }

    /// Lazily recomputes derived training examples whenever `dataVersion` advances.
    mutating func trainingExamples() -> [WhoopTrainingExample] {
        if derivedExampleVersion != dataVersion {
            cachedTrainingExamples = sessions.compactMap { session in
                guard session.trainingExampleEligible,
                      let start = session.effectiveStart,
                      let end = session.effectiveEnd,
                      end > start
                else { return nil }
                return WhoopTrainingExample(
                    localID: session.localID,
                    whoopID: session.whoopID,
                    start: start,
                    end: end,
                    label: session.resolvedLabel,
                    whoopOriginalSport: session.whoopSport,
                    correctedByUser: session.userLabel != nil,
                    revision: session.revision
                )
            }
            derivedExampleVersion = dataVersion
        }
        return cachedTrainingExamples
    }

    func detectionReport() -> WhoopDetectionReport {
        var matched = 0
        var ambiguous = 0
        var missed = [String]()
        var falseDetections = [UUID]()
        var corrected = 0

        for session in sessions {
            if session.userLabel != nil { corrected += 1 }
            switch session.matchState {
            case .matched:
                if session.detectedStart != nil {
                    if session.isDismissed {
                        falseDetections.append(session.localID)
                    } else {
                        matched += 1
                    }
                } else if !session.whoopDeleted, !session.isDismissed, let whoopID = session.whoopID {
                    missed.append(whoopID)
                }
            case .ambiguous:
                ambiguous += 1
            case .unmatched:
                if session.detectedStart != nil {
                    falseDetections.append(session.localID)
                }
            }
        }

        return WhoopDetectionReport(
            matchedCount: matched,
            ambiguousCount: ambiguous,
            missedWorkouts: missed.sorted(),
            falseDetections: falseDetections.sorted { $0.uuidString < $1.uuidString },
            correctedCount: corrected
        )
    }

    private mutating func invalidateDerived() {
        dataVersion += 1
    }

    private func applyWorkout(_ workout: WhoopWorkoutRecord, to record: inout WhoopSessionRecord) {
        record.whoopID = workout.whoopID
        record.whoopSport = workout.sport
        record.whoopStart = workout.start
        record.whoopEnd = workout.end
        record.whoopUpdatedAt = workout.updatedAt
        record.whoopDeleted = workout.deleted
        record.matchState = .matched
        record.candidateWhoopIDs = []
        record.revision += 1
    }

    private static func overlaps(_ aStart: Date, _ aEnd: Date, _ bStart: Date, _ bEnd: Date) -> Bool {
        let overlap = min(aEnd, bEnd).timeIntervalSince(max(aStart, bStart))
        guard overlap > 0 else { return false }
        let shorter = min(aEnd.timeIntervalSince(aStart), bEnd.timeIntervalSince(bStart))
        guard shorter > 0 else { return false }
        return overlap >= minimumOverlapSeconds || (overlap / shorter) >= minimumOverlapFraction
    }
}

// MARK: - W1 Connectivity Diagnostics Ring Buffer

/// Bounded local diagnostic record for physical WHOOP 5.0 verification (no personal identifiers).
struct WhoopDiagnosticEvent: Codable, Equatable, Identifiable {
    enum Kind: String, Codable, Equatable {
        case bluetoothState
        case connected
        case disconnected
        case backgroundRestore
        case firstFreshReading
        case discoveryRetry
        case duplicateSubscriptionPrevented
        case outageAlertScheduled
        case outageAlertCancelled
        case outageAlertFailed
        case beatIntervalsObserved
        case heartRateUpdates
    }

    let id: UUID
    let date: Date
    let kind: Kind
    let detail: String
    let elapsedSeconds: TimeInterval?

    init(id: UUID = UUID(), date: Date, kind: Kind, detail: String, elapsedSeconds: TimeInterval? = nil) {
        self.id = id
        self.date = date
        self.kind = kind
        self.detail = detail
        self.elapsedSeconds = elapsedSeconds
    }
}

struct WhoopDiagnosticsLog: Codable, Equatable {
    static let maxEvents = 200
    private(set) var events: [WhoopDiagnosticEvent] = []
    private(set) var gapCount: Int = 0
    private(set) var duplicateSubscriptionsPrevented: Int = 0
    private(set) var lastObservedBeatIntervals: Bool?

    mutating func record(_ kind: WhoopDiagnosticEvent.Kind, detail: String, elapsedSeconds: TimeInterval? = nil, at date: Date) {
        if kind == .disconnected { gapCount += 1 }
        if kind == .duplicateSubscriptionPrevented { duplicateSubscriptionsPrevented += 1 }
        events.append(WhoopDiagnosticEvent(date: date, kind: kind, detail: detail, elapsedSeconds: elapsedSeconds))
        if events.count > Self.maxEvents {
            events.removeFirst(events.count - Self.maxEvents)
        }
    }

    mutating func noteBeatIntervals(_ present: Bool, at date: Date) {
        guard lastObservedBeatIntervals != present else { return }
        lastObservedBeatIntervals = present
        record(
            .beatIntervalsObserved,
            detail: present ? "2A37 beat intervals present" : "2A37 beat intervals absent (BPM only)",
            at: date
        )
    }

    var latestReconnectLatencySeconds: TimeInterval? {
        events.last(where: { $0.kind == .firstFreshReading })?.elapsedSeconds
    }
}

// MARK: - W2 WHOOP API v2 Decoder & Sync Policy (no secrets, no network calls)

/// Pure decoder, rate-limit parser, and sync planner matching WHOOP Developer API v2 (checked 2026-12-30).
enum WhoopAPIV2 {
    static let baseURL = URL(string: "https://api.prod.whoop.com/developer")!
    static let overlapLookbackSeconds: TimeInterval = 72 * 3600

    struct Page<Record: Decodable & Equatable>: Decodable, Equatable {
        let records: [Record]
        let nextToken: String?
        enum CodingKeys: String, CodingKey {
            case records
            case nextToken = "next_token"
        }
    }

    struct WorkoutPayload: Decodable, Equatable {
        struct Score: Decodable, Equatable {
            let strain: Double?
        }

        let id: String
        let start: Date
        let end: Date
        let updatedAt: Date?
        let timezoneOffset: String?
        let sportName: String?
        let scoreState: String?
        let score: Score?

        enum CodingKeys: String, CodingKey {
            case id
            case start
            case end
            case score
            case updatedAt = "updated_at"
            case timezoneOffset = "timezone_offset"
            case sportName = "sport_name"
            case scoreState = "score_state"
        }

        func toWorkoutRecord(firstSeenAt: Date, deleted: Bool = false) -> WhoopWorkoutRecord {
            WhoopWorkoutRecord(
                whoopID: id,
                start: start,
                end: end,
                sport: sportName ?? "",
                strain: scoreState == "SCORED" ? score?.strain : nil,
                updatedAt: updatedAt ?? firstSeenAt,
                firstSeenAt: firstSeenAt,
                deleted: deleted
            )
        }
    }

    struct SleepPayload: Decodable, Equatable {
        struct Score: Decodable, Equatable {
            let sleepPerformancePercentage: Double?
            enum CodingKeys: String, CodingKey {
                case sleepPerformancePercentage = "sleep_performance_percentage"
            }
        }

        let id: String
        let start: Date
        let end: Date
        let nap: Bool
        let scoreState: String
        let score: Score?

        var isMainSleep: Bool { !nap }
        var scoredPerformance: Double? { scoreState == "SCORED" ? score?.sleepPerformancePercentage : nil }

        enum CodingKeys: String, CodingKey {
            case id
            case start
            case end
            case nap
            case score
            case scoreState = "score_state"
        }
    }

    struct RecoveryPayload: Decodable, Equatable {
        struct Score: Decodable, Equatable {
            let recoveryScore: Double?
            let restingHeartRate: Double?
            let hrvRmssdMilli: Double?
            enum CodingKeys: String, CodingKey {
                case recoveryScore = "recovery_score"
                case restingHeartRate = "resting_heart_rate"
                case hrvRmssdMilli = "hrv_rmssd_milli"
            }
        }

        let cycleID: Int64
        let sleepID: String
        let scoreState: String
        let score: Score?

        /// Unscored or pending Recovery yields `nil` metrics, never zero and never a strap disconnect alert.
        var isScored: Bool { scoreState == "SCORED" }
        var recoveryPercent: Double? { isScored ? score?.recoveryScore : nil }
        var restingHR: Double? { isScored ? score?.restingHeartRate : nil }
        var hrvMS: Double? { isScored ? score?.hrvRmssdMilli : nil }

        enum CodingKeys: String, CodingKey {
            case score
            case cycleID = "cycle_id"
            case sleepID = "sleep_id"
            case scoreState = "score_state"
        }
    }

    struct CyclePayload: Decodable, Equatable {
        struct Score: Decodable, Equatable {
            let strain: Double?
        }

        let id: Int64
        let start: Date
        let end: Date?
        let scoreState: String
        let score: Score?

        var isComplete: Bool { end != nil && scoreState == "SCORED" }
        var strainIfComplete: Double? { isComplete ? score?.strain : nil }

        enum CodingKeys: String, CodingKey {
            case id
            case start
            case end
            case score
            case scoreState = "score_state"
        }
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        decoder.dateDecodingStrategy = .custom { d in
            let container = try d.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = withFractional.date(from: raw) ?? standard.date(from: raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(raw)")
        }
        return decoder
    }

    static func syncWindow(now: Date) -> (start: Date, end: Date) {
        (now.addingTimeInterval(-overlapLookbackSeconds), now)
    }

    static func collectionURL(path: String, start: Date, end: Date, nextToken: String? = nil) -> URL? {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        var items = [
            URLQueryItem(name: "start", value: fmt.string(from: start)),
            URLQueryItem(name: "end", value: fmt.string(from: end))
        ]
        if let nextToken, !nextToken.isEmpty {
            items.append(URLQueryItem(name: "nextToken", value: nextToken))
        }
        components?.queryItems = items
        return components?.url
    }

    /// Parses HTTP 429 reset delay (`X-RateLimit-Reset`), clamped to 1...300 seconds.
    static func rateLimitRetryDelay(statusCode: Int, headers: [String: String]) -> TimeInterval? {
        guard statusCode == 429 else { return nil }
        let resetRaw = headers.first { $0.key.lowercased() == "x-ratelimit-reset" }?.value
        let seconds = resetRaw.flatMap(Double.init) ?? 60
        guard seconds.isFinite else { return 60 }
        return min(300, max(1, seconds))
    }

    enum AuthAction: Equatable {
        case proceed
        case refreshOnce
        case requireReauth
        case revokeAndClearTokens
        case waitAndRetry
        case keepCacheAndRetryLater
    }

    /// Maps HTTP status codes to calm account actions; never raises a Bluetooth strap alert.
    static func nextAction(forStatusCode statusCode: Int, hasAttemptedRefresh: Bool) -> AuthAction {
        switch statusCode {
        case 200 ... 299: return .proceed
        case 401: return hasAttemptedRefresh ? .requireReauth : .refreshOnce
        case 403: return .revokeAndClearTokens
        case 429: return .waitAndRetry
        default: return .keepCacheAndRetryLater
        }
    }
}

// MARK: - W5 Mock Delivery Receipt Log

/// Distinguishes calculation, request, simulated pump acknowledgment, refusal, and cancellation.
struct WhoopDeliveryReceipt: Codable, Equatable, Identifiable {
    enum Stage: String, Codable, Equatable {
        case calculated
        case requested
        case enacted
        case blocked
        case failed
        case uncertain
        case cancelled
    }

    let id: UUID
    let date: Date
    let action: String
    let stage: Stage
    let targetMGDL: Double?
    let rateUPerHr: Double?
    let smbUnits: Double?
    let whoopScalePercent: Int?
    let detail: String

    init(
        id: UUID = UUID(),
        date: Date = Date(),
        action: String,
        stage: Stage,
        targetMGDL: Double? = nil,
        rateUPerHr: Double? = nil,
        smbUnits: Double? = nil,
        whoopScalePercent: Int? = nil,
        detail: String
    ) {
        self.id = id
        self.date = date
        self.action = action
        self.stage = stage
        self.targetMGDL = targetMGDL
        self.rateUPerHr = rateUPerHr
        self.smbUnits = smbUnits
        self.whoopScalePercent = whoopScalePercent
        self.detail = detail
    }
}

struct WhoopDeliveryAuditLog: Codable, Equatable {
    static let maxEntries = 200
    static let defaultsKey = "whoop.deliveryAuditLog"
    private(set) var entries: [WhoopDeliveryReceipt] = []

    mutating func append(_ receipt: WhoopDeliveryReceipt) {
        entries.append(receipt)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
    }

    static func record(_ receipt: WhoopDeliveryReceipt, in defaults: UserDefaults = .standard) {
        var log = defaults.data(forKey: defaultsKey)
            .flatMap { try? JSONDecoder().decode(WhoopDeliveryAuditLog.self, from: $0) } ?? WhoopDeliveryAuditLog()
        log.append(receipt)
        defaults.set(try? JSONEncoder().encode(log), forKey: defaultsKey)
    }
}
