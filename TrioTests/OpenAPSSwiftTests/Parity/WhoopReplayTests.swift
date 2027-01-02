import Foundation
import Testing
@testable import Trio

@Suite("WHOOP mock calculation") struct WhoopReplayTests {
    @Test func outageCoalescesAcrossRestartAndCancelsOnlyWithFreshData() {
        let t = Date(timeIntervalSince1970: 1000)
        var state = WhoopOutage()
        let first = state.update(monitoring: true, lastSample: t, fresh: false, now: t.addingTimeInterval(121))
        #expect(first == .schedule(179))
        var restart = WhoopOutage(scheduledFor: state.scheduledFor)
        let duplicate = restart.update(monitoring: true, lastSample: t, fresh: false, now: t.addingTimeInterval(400))
        #expect(duplicate == nil)
        let recovered = restart.update(monitoring: true, lastSample: t, fresh: true, now: t)
        #expect(recovered == .cancel)
        let second = restart.update(monitoring: true, lastSample: t, fresh: false, now: t)
        #expect(second == .schedule(300))
        let forgotten = restart.update(monitoring: false, lastSample: t, fresh: false, now: t)
        #expect(forgotten == .cancel)
    }

    @Test func noAlertForUnpairedDemoOrFutureSamples() {
        let t = Date()
        var state = WhoopOutage()
        for sample in [nil, t.addingTimeInterval(1)] as [Date?] {
            let action = state.update(monitoring: true, lastSample: sample, fresh: false, now: t)
            #expect(action == nil)
        }
        let demo = state.update(monitoring: false, lastSample: t, fresh: false, now: t)
        #expect(demo == nil)
    }

    @Test func silentLinkResetsAfterFiveMinutesAndNoMoreThanEveryFifteen() {
        let t = Date(timeIntervalSince1970: 10000)
        func due(sample: Date?, connected: Date?, reset: Date?) -> Bool {
            WhoopLinkReset.isDue(lastSample: sample, connectedAt: connected, lastReset: reset, now: t)
        }
        #expect(!due(sample: t.addingTimeInterval(-299), connected: nil, reset: nil))
        #expect(due(sample: t.addingTimeInterval(-300), connected: nil, reset: nil))
        // A fresh connection gets its own five minutes, however old the last sample is.
        #expect(!due(sample: t.addingTimeInterval(-30000), connected: t.addingTimeInterval(-60), reset: nil))
        #expect(due(sample: nil, connected: t.addingTimeInterval(-300), reset: nil))
        // Off the wrist or on the charger, it must not cycle the link constantly.
        #expect(!due(sample: t.addingTimeInterval(-30000), connected: nil, reset: t.addingTimeInterval(-899)))
        #expect(due(sample: t.addingTimeInterval(-30000), connected: nil, reset: t.addingTimeInterval(-900)))
    }

    @Test func beatWindowDropsMissingCorruptAndDiscontinuousIntervals() {
        let t = Date()
        let run = Array(repeating: [0.8, 0.85], count: 31).flatMap { $0 }
        var window = WhoopBeatWindow()
        for interruption in [[], [0.0], [Double.nan], [4.0]] {
            window.append(run, at: t)
            #expect(abs((window.milliseconds ?? 0) - 50) < 0.001)
            window.append(interruption, at: t)
            #expect(window.milliseconds == nil)
            #expect(!window.hasTiming)
        }
        window.append(run, at: t)
        window.append([0.81], at: t.addingTimeInterval(11))
        #expect(window.hasTiming && window.milliseconds == nil)
        window.append(run, at: t.addingTimeInterval(12))
        window.append([0.81], at: t)
        #expect(window.milliseconds == nil)
    }

    @Test func whoopExportRoundTrip() throws {
        var archive = WhoopArchive()
        let header =
            "Cycle timezone,Cycle start time,Recovery score %,Heart rate variability (ms),Resting heart rate (bpm),Day Strain,Asleep duration (min)"
        let row = "UTC-05:00,2026-12-20 07:00:00,81,65,54,,430"
        let data = Data(("\u{feff}" + header + "\r\n" + row).utf8)
        try archive.load(data)
        try archive.load(data)
        #expect(archive.cycles.count == 1)
        #expect(archive.latest?.recovery == 81)
        #expect(archive.latest?.strain == nil)
        #expect(archive.latest?.start == ISO8601DateFormatter().date(from: "2026-12-20T12:00:00Z"))
        #expect(throws: WhoopArchive.ImportError.self) { try archive.load(Data((header + "\n" + row + "\n" + row).utf8)) }
        #expect(archive.cycles.count == 1)
        let session =
            "Workout start time,Workout end time,Cycle timezone,Activity name,Activity Strain\n2026-12-21 12:00:00,2026-12-21 13:00:00,UTCZ,\"Run, easy\",8.2"
        try archive.load(Data(session.utf8))
        let restored = try JSONDecoder().decode(WhoopArchive.self, from: JSONEncoder().encode(archive))
        #expect(restored.workouts.first?.sport == "Run, easy")
        #expect(restored.latest?.hrv == 65)
    }

    /// The store now checks the on-disk attribute itself when the cached resource value says no,
    /// so the test asks it directly instead of keeping its own copy of that fallback.
    private func isExcludedFromBackup(_ store: WhoopHistoryStore) throws -> Bool {
        try store.isExcludedFromBackup()
    }

    @Test func historyStorePersistenceBackupExclusionAndRemoval() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("whoop-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("nested/mark-e-whoop-history.json")
        let cyclesURL = dir.appendingPathComponent("physiological_cycles.csv")
        let workoutsURL = dir.appendingPathComponent("workouts.csv")
        let workoutsUpdatedURL = dir.appendingPathComponent("workouts-updated.csv")
        let badURL = dir.appendingPathComponent("bad.csv")
        let hugeURL = dir.appendingPathComponent("huge.csv")

        let cyclesHeader =
            "Cycle timezone,Cycle start time,Recovery score %,Heart rate variability (ms),Resting heart rate (bpm),Day Strain,Asleep duration (min)"
        let cyclesRows = (1 ... 9).map { day in
            let dayText = String(format: "%02d", day)
            return "UTC-05:00,2026-12-\(dayText) 07:00:00,\(60 + day),\(50 + day),52,11.2,420"
        }.joined(separator: "\n")
        try Data((cyclesHeader + "\n" + cyclesRows).utf8).write(to: cyclesURL)

        let workoutsHeader = "Workout start time,Workout end time,Cycle timezone,Activity name,Activity Strain"
        let workout1 = "2026-12-08 12:00:00,2026-12-08 13:00:00,UTC-05:00,Weightlifting,10.5"
        let workout2 = "2026-12-09 15:00:00,2026-12-09 15:45:00,UTC-05:00,\"Run, tempo\",13.4"
        try Data((workoutsHeader + "\n" + workout1).utf8).write(to: workoutsURL)
        try Data((workoutsHeader + "\n" + workout2).utf8).write(to: workoutsUpdatedURL)

        let store = WhoopHistoryStore(fileURL: storeURL)
        #expect(!store.fileExists())
        #expect(try store.load() == WhoopArchive())
        try store.remove() // removing when absent is a safe no-op

        // Import cycles then workouts from file URLs (simulating fileImporter selection).
        let afterCycles = try store.importCSV(from: cyclesURL, into: WhoopArchive())
        #expect(afterCycles.cycles.count == 9)
        #expect(afterCycles.medianHRV == 54.5)
        #expect(try isExcludedFromBackup(store))

        let afterWorkouts = try store.importCSV(from: workoutsURL, into: afterCycles)
        #expect(afterWorkouts.cycles.count == 9)
        #expect(afterWorkouts.workouts.count == 1)
        #expect(try isExcludedFromBackup(store))

        // Simulated app relaunch with a brand-new store instance reads persisted history intact.
        let relaunched = WhoopHistoryStore(fileURL: storeURL)
        let loaded = try relaunched.load()
        #expect(loaded == afterWorkouts)
        #expect(try isExcludedFromBackup(relaunched))

        // Legacy file without backup exclusion gets excluded automatically on next load.
        //
        // The flag is cleared by removing the attribute itself, not through `URLResourceValues`.
        // Clearing it that way left this test holding a `URL` with `false` cached, and Foundation
        // flushes a dirty resource-value cache lazily: that stale `false` was then written back
        // over the exclusion the store had just re-applied, failing the checks below about one
        // run in three. Nothing in the app clears the flag, so the race was the test's own.
        #expect(removexattr(storeURL.path, WhoopHistoryStore.backupExclusionAttribute, 0) == 0)
        #expect(try !isExcludedFromBackup(relaunched))
        #expect(try relaunched.load() == afterWorkouts)
        #expect(try isExcludedFromBackup(relaunched))

        // Failed imports leave previous bytes and backup exclusion intact.
        let snapshot = try Data(contentsOf: storeURL)
        for bad in [
            "",
            workoutsHeader,
            workoutsHeader + "\n" + workout1 + "\n" + workout1,
            workoutsHeader + "\n" + workout1.replacingOccurrences(of: "10.5", with: "NaN"),
            workoutsHeader + "\n" + workout1.replacingOccurrences(of: "13:", with: "10:"),
            workoutsHeader + "\n" + workout1.replacingOccurrences(of: "Weightlifting", with: "\"Weightlifting"),
            workoutsHeader + "\n" + workout1 + ",extra",
            workoutsHeader + "\n" + workout1.replacingOccurrences(of: "UTC-05:00", with: "EST")
        ] {
            try Data(bad.utf8).write(to: badURL)
            #expect(throws: WhoopArchive.ImportError.self) {
                try relaunched.importCSV(from: badURL, into: loaded)
            }
            #expect(try Data(contentsOf: storeURL) == snapshot)
            #expect(try isExcludedFromBackup(relaunched))
        }

        // Non-UTF-8 and oversized files fail cleanly without modifying previous history.
        try Data([0xFF, 0xFE, 0xFD]).write(to: badURL)
        #expect(throws: WhoopArchive.ImportError.invalidFile) {
            try relaunched.importCSV(from: badURL, into: loaded)
        }
        try Data(repeating: 0x61, count: WhoopArchive.maxBytes + 1).write(to: hugeURL)
        #expect(throws: WhoopArchive.ImportError.fileTooLarge) {
            try relaunched.importCSV(from: hugeURL, into: loaded)
        }
        #expect(throws: Error.self) {
            try relaunched.importCSV(from: dir.appendingPathComponent("missing.csv"), into: loaded)
        }
        #expect(try Data(contentsOf: storeURL) == snapshot)

        // Replacing workouts replaces only workouts and keeps cycles and backup exclusion.
        let replaced = try relaunched.importCSV(from: workoutsUpdatedURL, into: loaded)
        #expect(replaced.cycles == loaded.cycles)
        #expect(replaced.workouts.count == 1)
        #expect(replaced.workouts.first?.sport == "Run, tempo")
        #expect(try isExcludedFromBackup(relaunched))

        // Picker error helper ignores user cancel and explains real errors.
        #expect(WhoopHistoryStore.pickerErrorMessage(for: CocoaError(.userCancelled)) == nil)
        #expect(WhoopHistoryStore.pickerErrorMessage(for: CocoaError(.fileReadNoPermission)) != nil)
        #expect(WhoopHistoryStore.importErrorMessage(for: WhoopArchive.ImportError.ambiguousRow).contains("duplicate timestamps"))
        #expect(WhoopHistoryStore.importErrorMessage(for: WhoopArchive.ImportError.fileTooLarge).contains("8 MB"))

        // Remove clears persisted file cleanly; subsequent relaunch is empty.
        try relaunched.remove()
        #expect(!relaunched.fileExists())
        #expect(try WhoopHistoryStore(fileURL: storeURL).load() == WhoopArchive())

        // Corrupt JSON on disk fails load, can be removed, and then accepts a fresh import.
        try Data("{corrupt".utf8).write(to: storeURL)
        #expect(throws: Error.self) { try relaunched.load() }
        try relaunched.remove()
        #expect(!relaunched.fileExists())
        let recovered = try relaunched.importCSV(from: cyclesURL, into: WhoopArchive())
        #expect(recovered.cycles.count == 9)
        #expect(try isExcludedFromBackup(relaunched))
    }

    @Test func verifyLocalWHOOPExportWhenProvided() throws {
        guard let folder = ProcessInfo.processInfo.environment["MARKE_WHOOP_EXPORT"] else { return }
        var archive = WhoopArchive()
        for name in ["physiological_cycles", "workouts"] {
            try archive.load(Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent(name + ".csv")))
        }
        #expect(!archive.cycles.isEmpty && !archive.workouts.isEmpty)
        #expect(archive.medianHRV != nil)
        print("WHOOP import counts", archive.cycles.count, archive.workouts.count)
    }

    @Test func pairedReplay() throws {
        var changed = 0
        for name in ParityScenarios.allNames {
            let s = ParityScenarios.build(name)
            let output = try ParityScenarios.runPipeline(s)
            let original = try #require(output.determination)
            let meal = try #require(output.meal)
            var inputs = s.orefVariables
            let scale = WhoopInsulinScale(percent: 90, workoutEnd: s.clock, reason: "Synthetic exercise")
            let allowed = WhoopInsulinScale.allowed(mock: true, uploading: false, preferences: s.preferences)
            if !allowed {
                #expect(name == "dynamic-isf-logarithmic")
                continue
            }
            let percent = scale.percent(at: s.clock)
            inputs.overridePercentage = WhoopInsulinScale.combined(
                active: inputs.useOverride, user: inputs.overridePercentage, whoop: percent
            )
            if !inputs.useOverride {
                inputs.isfAndCr = true
                inputs.unlimited = true
            }
            inputs.useOverride = true
            let result = try DeterminationGenerator.generate(
                profile: output.profile, preferences: s.preferences, currentTemp: s.currentTemp,
                iobData: output.iob, mealData: meal, autosensData: output.autosens,
                glucose: s.glucose, microBolusAllowed: true, trioCustomOrefVariables: inputs, currentTime: s.clock
            )
            let mock = try #require(result)
            if mock.rate != original.rate || mock.units != original.units || mock.duration != original.duration {
                changed += 1
            }
            print(
                "REPLAY",
                name,
                original.rate as Any,
                mock.rate as Any,
                original.units as Any,
                mock.units as Any,
                original.duration as Any,
                mock.duration as Any
            )
            #expect((mock.rate ?? 0) <= (original.rate ?? 0))
            #expect((mock.units ?? 0) <= (original.units ?? 0))
            if name == "low-bg-falling" || name == "stale-bg-error" {
                #expect((mock.units ?? 0) == 0)
                #expect((mock.rate ?? 0) <= (original.rate ?? 0))
            }
        }
        #expect(changed > 0)
    }

    // MARK: - The kill switch

    /// Turning WHOOP off has to stop a cut that is already stored and running, not merely
    /// prevent the next one, so the algorithm reads the switch itself rather than trusting the
    /// app to have cleared things up.
    @Test("Turning WHOOP off returns insulin to normal immediately, even mid-cut") func killSwitchStopsARunningCut() throws {
        let name = "whoop.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        let now = Date(timeIntervalSince1970: 1_767_000_000)
        let scale = WhoopInsulinScale(percent: 85, workoutEnd: now, reason: "test")
        defaults.set(try JSONEncoder().encode(scale), forKey: WhoopInsulinScale.key)
        defaults.set(now, forKey: WhoopInsulinScale.confirmedKey)

        // Absent means on, so an existing install keeps working after an update.
        #expect(WhoopInsulinScale.adjustmentsEnabled(defaults))
        #expect(WhoopInsulinScale.current(defaults, now: now) == 85)

        // Off, mid-cut: normal insulin at once.
        defaults.set(false, forKey: WhoopInsulinScale.enabledKey)
        #expect(!WhoopInsulinScale.adjustmentsEnabled(defaults))
        #expect(WhoopInsulinScale.current(defaults, now: now) == 100)
        #expect(WhoopInsulinScale.current(defaults, now: now.addingTimeInterval(3600)) == 100)

        // Back on, and the stored cut resumes for what is left of its window.
        defaults.set(true, forKey: WhoopInsulinScale.enabledKey)
        #expect(WhoopInsulinScale.current(defaults, now: now) == 85)
    }

    // MARK: - Direction under logarithmic dynamic ISF

    /// Rebuilds a scenario with different temp targets and preferences, leaving the rest alone.
    private func scenario(
        _ base: ParityScenario,
        tempTargets: [TempTarget],
        preferences: Preferences
    ) -> ParityScenario {
        ParityScenario(
            name: base.name, clock: base.clock, glucose: base.glucose, pumpHistory: base.pumpHistory,
            carbs: base.carbs, tempTargets: tempTargets, preferences: preferences,
            orefVariables: base.orefVariables, currentTemp: base.currentTemp,
            pumpSettings: base.pumpSettings, bgTargets: base.bgTargets,
            basalProfile: base.basalProfile, isf: base.isf, carbRatios: base.carbRatios
        )
    }

    private func highTarget(_ mgdl: Decimal, minutes: Decimal, halfBasal: Decimal, at clock: Date) -> TempTarget {
        TempTarget(
            id: "whoop-gym", name: "WHOOP Gym", createdAt: clock.addingTimeInterval(-60),
            targetTop: mgdl, targetBottom: mgdl, duration: minutes, enteredBy: "Trio",
            reason: "Activity", isPreset: nil, enabled: true, halfBasalTarget: halfBasal
        )
    }

    /// The hazard the 2026-12-30 audit named, now measured and guarded.
    ///
    /// Under logarithmic dynamic ISF a percentage below 100 divides sensitivity and asks for
    /// *more* insulin, which is why `WhoopInsulinScale.allowed` refuses that route. The high
    /// temp target WHOOP falls back to was never checked there, because `pairedReplay` reaches
    /// this scenario and skips it. Running the real determination across every cut the learner
    /// can reach found the inversion is real but narrow: only a target one mg/dL above normal
    /// turned the sign, and only with "High temp target raises sensitivity" on.
    ///
    /// The quantity compared is `insulinReq`, the algorithm's own statement of how much insulin
    /// it wants. Basal rate and SMB units are deliberately not compared on their own: oref pairs
    /// an SMB with a zero temp to pay it back, so the baseline here reads `rate 0` with a 0.2 unit
    /// SMB, and a target that suppresses the SMB raises the basal rate while asking for less
    /// insulin overall. Comparing either field alone reports a reduction as an increase.
    @Test(
        "A WHOOP temp target never raises the insulin requirement under logarithmic dynamic ISF"
    ) func gymTargetDirectionUnderLogarithmicDynamicISF() throws {
        let base = ParityScenarios.build("dynamic-isf-logarithmic")
        // The percentage route must stay refused here. That is the audited inversion.
        #expect(!WhoopInsulinScale.allowed(mock: true, uploading: false, preferences: base.preferences))

        let halfBasal: Decimal = 160
        var checked = 0

        for raises in [true, false] {
            var preferences = base.preferences
            preferences.highTemptargetRaisesSensitivity = raises
            preferences.halfBasalExerciseTarget = halfBasal

            let without = try #require(try ParityScenarios.runPipeline(
                scenario(base, tempTargets: [], preferences: preferences)
            ).determination)
            let baseline = try #require(without.insulinReq)

            // 130 for 240 minutes is `WhoopGymTarget.target`/`minutes`, which lives in the app
            // target and so cannot be referenced from the algorithm package.
            var targets: [(String, Decimal)] = [("gym", 130)]
            // Every cut the learner can reach, taking only the ones the route will really send.
            for cut in 1 ... WhoopLearner.maxCut {
                guard case let .target(mgdl, _) = WhoopCutRoute.route(
                    cut: cut, mock: true, uploading: false, preferences: preferences
                ) else { continue }
                targets.append(("cut-\(cut)%", mgdl))
            }

            for (label, mgdl) in targets {
                let with = try #require(try ParityScenarios.runPipeline(scenario(
                    base,
                    tempTargets: [highTarget(mgdl, minutes: 240, halfBasal: halfBasal, at: base.clock)],
                    preferences: preferences
                )).determination)
                let asked = try #require(with.insulinReq)
                #expect(
                    asked <= baseline,
                    "\(label) at \(mgdl) mg/dL raised the insulin requirement from \(baseline) to \(asked) with highTemptargetRaisesSensitivity=\(raises)"
                )
                checked += 1
            }
        }
        // Guards against the loop silently checking nothing if routing changes. With
        // "High temp target raises sensitivity" off the route refuses every computed cut, so
        // that pass contributes only the fixed Gym target; the other pass contributes the rest.
        #expect(checked >= 25)
    }

    /// The two cuts that inverted the sign are refused outright rather than delivered backwards.
    @Test("Cuts too small to express as a target are blocked, not sent") func tinyCutsAreBlockedOnTheTargetRoute() {
        var preferences = Preferences()
        preferences.useNewFormula = true // logarithmic: the percentage route is refused
        preferences.sigmoid = false
        preferences.highTemptargetRaisesSensitivity = true
        preferences.halfBasalExerciseTarget = 160

        // 1% and 2% both land on 101 mg/dL, the target measured raising insulin.
        for cut in [1, 2] {
            guard case let .blocked(why) = WhoopCutRoute.route(
                cut: cut, mock: true, uploading: false, preferences: preferences
            ) else {
                Issue.record("a \(cut)% cut should be blocked on the target route")
                continue
            }
            #expect(why.contains("too small"))
        }
        // 3% clears the margin and is delivered.
        guard case let .target(mgdl, delivers) = WhoopCutRoute.route(
            cut: 3, mock: true, uploading: false, preferences: preferences
        ) else {
            Issue.record("a 3% cut should be delivered as a target")
            return
        }
        #expect(mgdl >= Decimal(WhoopTargetCut.normalTarget + WhoopTargetCut.minimumMargin))
        #expect(delivers > 0)
    }

    // MARK: - The post-workout fade

    /// Evan replaced a six-hour fade with a three-hour one on 2026-12-30, holding the full cut
    /// for the first 90 minutes. These live in the algorithm package, not the app test target,
    /// so `swift test` and CI run them without a simulator.
    @Test("The cut holds for 90 minutes, then fades to nothing by three hours") func fadeHoldsThenFalls() {
        let end = Date(timeIntervalSince1970: 1_767_000_000)
        let scale = WhoopInsulinScale(percent: 80, workoutEnd: end, reason: "test")
        #expect(scale.percent(at: end.addingTimeInterval(-60)) == 100)
        // The full 20-point cut, held right across the hold window.
        #expect(scale.percent(at: end) == 80)
        #expect(scale.percent(at: end.addingTimeInterval(3600)) == 80)
        #expect(scale.percent(at: end.addingTimeInterval(90 * 60)) == 80)
        // Then straight down: half the cut at the midpoint of the fade.
        #expect(scale.percent(at: end.addingTimeInterval(135 * 60)) == 90)
        // Normal again at three hours, and staying there.
        #expect(scale.percent(at: end.addingTimeInterval(3 * 3600)) == 100)
        #expect(scale.percent(at: end.addingTimeInterval(6 * 3600)) == 100)
    }

    /// The direction test the cut most needs: whatever is stored, it may only ever ask for
    /// less insulin than normal, never more, and it may only ever weaken as time passes.
    @Test("The cut only reduces insulin, stays inside its cap, and never steps back on") func fadeNeverRaisesInsulin() {
        let end = Date(timeIntervalSince1970: 1_767_000_000)
        for stored in [50, 70, 80, 90, 95, 100, 130] {
            let scale = WhoopInsulinScale(percent: stored, workoutEnd: end, reason: "test")
            var previous = 0
            for minute in 0 ... 240 {
                let value = scale.percent(at: end.addingTimeInterval(Double(minute) * 60))
                #expect(value <= 100) // never more insulin than normal
                #expect(value >= WhoopInsulinScale.lowest) // never deeper than the 30-point cap
                #expect(value >= previous) // only ever weakens
                previous = value
            }
            #expect(scale.percent(at: end.addingTimeInterval(181 * 60)) == 100)
        }
    }

    /// The fade and the learner's look-back are deliberately different lengths. If a later
    /// change collapses them back into one constant, this fails.
    @Test("The learner still reads six hours of glucose, though the cut ends at three") func observationWindowOutlastsFade() {
        let end = Date(timeIntervalSince1970: 1_767_000_000)
        let scale = WhoopInsulinScale(percent: 80, workoutEnd: end, reason: "test")
        #expect(WhoopInsulinScale.holdHours == 1.5)
        #expect(WhoopInsulinScale.fadeHours == 3)
        #expect(WhoopInsulinScale.observationHours == 6)
        #expect(scale.fadeEnd == end.addingTimeInterval(3 * 3600))
        // `end` is what `learnIfDue` reads glucose up to, and when it runs.
        #expect(scale.end == end.addingTimeInterval(6 * 3600))
        #expect(scale.end > scale.fadeEnd)
        // Insulin is back to normal long before the learner looks.
        #expect(scale.percent(at: scale.end) == 100)
    }

    @Test func gate() {
        #expect(!WhoopInsulinScale.allowed(mock: false, uploading: false, preferences: Preferences()))
        #expect(!WhoopInsulinScale.allowed(mock: true, uploading: true, preferences: Preferences()))
        #expect(!WhoopInsulinScale.allowed(mock: true, uploading: false, preferences: nil))
        var prefs = Preferences()
        prefs.useNewFormula = true
        #expect(!WhoopInsulinScale.allowed(mock: true, uploading: false, preferences: prefs))
        #expect(WhoopInsulinScale.combined(active: false, user: 150, whoop: 90) == 90)
        // W5 pre-enactment gate blocks WHOOP-scaled determinations if pump/upload/algorithm flipped mid-loop.
        var okPrefs = Preferences()
        okPrefs.useNewFormula = false
        #expect(WhoopInsulinScale.enactmentBlockReason(
            usedWhoopScale: false,
            hasSimulatedPump: false,
            uploadsToNightscout: true,
            preferences: nil
        ) == nil)
        #expect(WhoopInsulinScale.enactmentBlockReason(
            usedWhoopScale: true,
            hasSimulatedPump: true,
            uploadsToNightscout: false,
            preferences: okPrefs
        ) == nil)
        #expect(WhoopInsulinScale.enactmentBlockReason(
            usedWhoopScale: true,
            hasSimulatedPump: false,
            uploadsToNightscout: false,
            preferences: okPrefs
        ) != nil)
        #expect(WhoopInsulinScale.enactmentBlockReason(
            usedWhoopScale: true,
            hasSimulatedPump: true,
            uploadsToNightscout: true,
            preferences: okPrefs
        ) != nil)
        var logPrefs = Preferences()
        logPrefs.useNewFormula = true
        logPrefs.sigmoid = false
        #expect(WhoopInsulinScale.enactmentBlockReason(
            usedWhoopScale: true,
            hasSimulatedPump: true,
            uploadsToNightscout: false,
            preferences: logPrefs
        ) != nil)
    }

    @Test func workout() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for mode in ["regular", "reject", "gap"] {
            var session = WhoopSession()
            var ends = [Date]()
            for i in 0 ..< 21 {
                if i == 9, mode == "gap" { continue }
                if i == 9, mode == "reject" { session.reject() }
                if let end = session.finishMinute(i < 11 ? 130 : 80, at: start.addingTimeInterval(Double(i * 60))) {
                    ends.append(end)
                }
            }
            #expect(ends.count == (mode == "regular" ? 1 : 0))
        }
    }

    @Test func learner() throws {
        var learner = WhoopLearner()
        let date = Date()
        // The same workout twice is ignored; only a later one is recorded.
        for i in [0, 0, 1] {
            learner.learn(from: date.addingTimeInterval(Double(i * 86400)), needed: 0.20)
        }
        #expect(learner.lessons.count == 2)
        #expect(learner.estimates == [20, 20])
        #expect(learner.cut == 20)
        learner.undo(try #require(learner.lessons.first))
        #expect(learner.estimates == [20])
        // One workout needing 20% already sets the cut to 20, so undo returns there, not to the start.
        #expect(learner.cut == 20)
    }

    @Test func coverage() {
        let date = Date()
        let readings = (0 ..< 72).map { (date.addingTimeInterval(Double($0 * 300)), 100.0) }
        #expect(WhoopWindow.values(readings + readings, since: date)?.count == 72)
        #expect(WhoopWindow.values(Array(readings.dropFirst(12)), since: date) == nil)
        #expect(WhoopWindow.values(Array(repeating: readings[0], count: 72), since: date) == nil)
    }

    @Test func stoppedBroadcast() throws {
        var session = WhoopSession()
        let start = Date()
        for i in 0 ... 10 { _ = session.finishMinute(130, at: start.addingTimeInterval(Double(i * 60))) }
        var restored = try JSONDecoder().decode(WhoopSession.self, from: JSONEncoder().encode(session))
        #expect(restored.expire(at: start.addingTimeInterval(1199)) == nil)
        #expect(restored.expire(at: start.addingTimeInterval(1200)) == start.addingTimeInterval(600))
        #expect(restored.expire(at: start.addingTimeInterval(1300)) == nil)
    }

    @Test func bluetooth() {
        #expect(WhoopProfile.label(["180D"]).contains("Unverified"))
        #expect(WhoopProfile.label([WhoopProfile.four.lowercased()]) == "WHOOP 4 service")
        #expect(WhoopProfile.label([WhoopProfile.five, "180D"]) == "WHOOP 5 / MG service")
        for bytes: [UInt8] in [[8, 72], [16, 75], [16, 80, 1], [4, 90], [0, 90, 99]] {
            #expect(HeartRateReading(Data(bytes)) == nil)
        }
        #expect(HeartRateReading(Data([0, 90]))?.bpm == 90)
    }

    @Test func ignoredHeartRateMessageSaysWhy() {
        #expect(WhoopIgnoredMessage(Data([0x04, 72])).reason == .offSkin)
        #expect(WhoopIgnoredMessage(Data([0x00, 0])).reason == .zero)
        #expect(WhoopIgnoredMessage(Data([0x01, 0, 0])).reason == .zero)
        #expect(WhoopIgnoredMessage(Data([0x10, 75])).reason == .unreadable)
        #expect(WhoopIgnoredMessage(Data()).reason == .unreadable)
        #expect(WhoopIgnoredMessage(Data([0x10, 0x4B])).bytes == "10 4B")
    }

    @Test func sessionLedgerCorrectionSurvivesRestartResyncEditAndDelete() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var ledger = WhoopSessionLedger()

        // 1. Detect session, Evan corrects cardio -> lifting before first WHOOP sync.
        let id = ledger.recordDetection(start: t0, end: t0.addingTimeInterval(3600), label: .cardio)
        ledger.applyCorrection(localID: id, label: .lifting, at: t0.addingTimeInterval(120))

        // 2. Restart mark-e (JSON round trip) before sync.
        var restarted = try JSONDecoder().decode(WhoopSessionLedger.self, from: JSONEncoder().encode(ledger))
        let w1 = WhoopWorkoutRecord(
            whoopID: "11111111-1111-1111-1111-111111111111",
            start: t0.addingTimeInterval(120),
            end: t0.addingTimeInterval(3480),
            sport: "Running",
            strain: 11.4,
            updatedAt: t0.addingTimeInterval(5000),
            firstSeenAt: t0.addingTimeInterval(5000)
        )

        // 3. Sync twice with identical workout -> single session, Evan's label wins, WHOOP sport preserved.
        let firstSyncChanged = restarted.sync(workouts: [w1])
        let secondSyncChanged = restarted.sync(workouts: [w1])
        #expect(firstSyncChanged)
        #expect(!secondSyncChanged)
        let examples1 = restarted.trainingExamples()
        #expect(examples1.count == 1)
        #expect(examples1[0].localID == id)
        #expect(examples1[0].whoopID == w1.whoopID)
        #expect(examples1[0].label == .lifting)
        #expect(examples1[0].whoopOriginalSport == "Running")
        #expect(examples1[0].correctedByUser)
        let rev1 = examples1[0].revision

        // 4. Stale WHOOP edit ignored; newer edit updates provenance and invalidates derived cache without overwriting Evan's label.
        var stale = w1
        stale.sport = "Swimming"
        stale.updatedAt = t0.addingTimeInterval(4000)
        let staleChanged = restarted.sync(workouts: [stale])
        #expect(!staleChanged)

        var edited = w1
        edited.sport = "Cycling"
        edited.updatedAt = t0.addingTimeInterval(6000)
        let editChanged = restarted.sync(workouts: [edited])
        #expect(editChanged)
        let examples2 = restarted.trainingExamples()
        #expect(examples2.count == 1)
        #expect(examples2[0].label == .lifting)
        #expect(examples2[0].whoopOriginalSport == "Cycling")
        #expect(examples2[0].revision > rev1)

        // 5. Deleting in WHOOP keeps local corrected session intact.
        var deleted = edited
        deleted.deleted = true
        deleted.updatedAt = t0.addingTimeInterval(7000)
        let deleteChanged = restarted.sync(workouts: [deleted])
        #expect(deleteChanged)
        #expect(restarted.sessions.first?.whoopDeleted == true)
        let afterDelete = restarted.trainingExamples()
        #expect(afterDelete.first?.label == .lifting)
        #expect(afterDelete.count == 1)
    }

    @Test func sessionLedgerReplayCoversRoadmapScenarios() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_100_000)
        var ledger = WhoopSessionLedger()

        // Lifting followed by cardio (distinct detections matching distinct WHOOP workouts).
        let liftLocal = ledger.recordDetection(start: t0, end: t0.addingTimeInterval(3000), label: .lifting)
        let cardioLocal = ledger.recordDetection(
            start: t0.addingTimeInterval(3600),
            end: t0.addingTimeInterval(6000),
            label: .cardio
        )

        // Walk (WHOOP-only, missed locally -> appears in missedWorkouts).
        let walk = WhoopWorkoutRecord(
            whoopID: "walk-1", start: t0.addingTimeInterval(10000), end: t0.addingTimeInterval(12400),
            sport: "Walking", strain: 5.0, updatedAt: t0.addingTimeInterval(13000), firstSeenAt: t0.addingTimeInterval(13000)
        )

        // Unexplained high HR (local detection with no WHOOP match -> falseDetections).
        let unexplained = ledger.recordDetection(
            start: t0.addingTimeInterval(20000),
            end: t0.addingTimeInterval(21200),
            label: .unknown
        )

        // Dismissed detection overlapping a WHOOP workout -> zero training examples!
        let dismissedLocal = ledger.recordDetection(
            start: t0.addingTimeInterval(30000),
            end: t0.addingTimeInterval(31800),
            label: .cardio
        )
        ledger.applyCorrection(localID: dismissedLocal, label: .dismissed, at: t0.addingTimeInterval(30600))
        let dismissedWorkout = WhoopWorkoutRecord(
            whoopID: "dismissed-1", start: t0.addingTimeInterval(30000), end: t0.addingTimeInterval(31800),
            sport: "Functional Fitness", strain: 9.0, updatedAt: t0.addingTimeInterval(32000),
            firstSeenAt: t0.addingTimeInterval(32000)
        )

        // Ambiguous overlapping pair: one long local detection overlapping two WHOOP workouts -> stays ambiguous, no double count!
        let ambigLocal = ledger.recordDetection(
            start: t0.addingTimeInterval(40000),
            end: t0.addingTimeInterval(47200),
            label: .cardio
        )
        let overlapA = WhoopWorkoutRecord(
            whoopID: "overlap-a", start: t0.addingTimeInterval(40000), end: t0.addingTimeInterval(43600),
            sport: "Weightlifting", strain: 8.0, updatedAt: t0.addingTimeInterval(48000),
            firstSeenAt: t0.addingTimeInterval(48000)
        )
        let overlapB = WhoopWorkoutRecord(
            whoopID: "overlap-b", start: t0.addingTimeInterval(43600), end: t0.addingTimeInterval(47200),
            sport: "Running", strain: 10.0, updatedAt: t0.addingTimeInterval(48000), firstSeenAt: t0.addingTimeInterval(48000)
        )

        // Deleted WHOOP-only workout -> zero examples and not counted as missed.
        let ghostWorkout = WhoopWorkoutRecord(
            whoopID: "ghost-1", start: t0.addingTimeInterval(50000), end: t0.addingTimeInterval(51800),
            sport: "Cycling", strain: 7.0, updatedAt: t0.addingTimeInterval(52000), firstSeenAt: t0.addingTimeInterval(52000),
            deleted: true
        )

        let liftWorkout = WhoopWorkoutRecord(
            whoopID: "lift-1", start: t0, end: t0.addingTimeInterval(2900),
            sport: "Weightlifting", strain: 9.2, updatedAt: t0.addingTimeInterval(7000), firstSeenAt: t0.addingTimeInterval(7000)
        )
        let cardioWorkout = WhoopWorkoutRecord(
            whoopID: "cardio-1", start: t0.addingTimeInterval(3660), end: t0.addingTimeInterval(6000),
            sport: "Running", strain: 12.1, updatedAt: t0.addingTimeInterval(7000), firstSeenAt: t0.addingTimeInterval(7000)
        )

        ledger.sync(workouts: [liftWorkout, cardioWorkout, walk, dismissedWorkout, overlapA, overlapB, ghostWorkout])

        let report = ledger.detectionReport()
        #expect(report.matchedCount == 2) // lift + cardio
        #expect(report.ambiguousCount == 1) // ambigLocal
        #expect(report.missedWorkouts == ["walk-1"])
        #expect(Set(report.falseDetections) == Set([unexplained, dismissedLocal]))
        #expect(report.correctedCount == 1)

        let examples = ledger.trainingExamples()
        #expect(examples.contains(where: { $0.localID == liftLocal && $0.label == .lifting && $0.whoopID == "lift-1" }))
        #expect(examples.contains(where: { $0.localID == cardioLocal && $0.label == .cardio && $0.whoopID == "cardio-1" }))
        #expect(examples.contains(where: { $0.whoopID == "walk-1" && $0.label == .walk }))
        #expect(!examples.contains(where: { $0.localID == dismissedLocal || $0.whoopID == "dismissed-1" }))
        #expect(!examples.contains(where: { $0.whoopID == "ghost-1" }))
        #expect(!examples.contains(where: { $0.whoopID == "overlap-a" || $0.whoopID == "overlap-b" }))
        #expect(examples.contains(where: { $0.localID == ambigLocal }))
        #expect(examples.count == 4)

        // Deleting one overlapping workout resolves ambiguity automatically.
        var removedB = overlapB
        removedB.deleted = true
        removedB.updatedAt = t0.addingTimeInterval(49000)
        ledger.sync(workouts: [removedB])
        let resolved = ledger.sessions.first(where: { $0.localID == ambigLocal })
        #expect(resolved?.matchState == .matched)
        #expect(resolved?.whoopID == "overlap-a")
        #expect(ledger.detectionReport().ambiguousCount == 0)

        // Backward-compatible decoding of pre-W3 WhoopSession JSON without localID/firstBusy.
        let legacy = try JSONDecoder().decode(WhoopSession.self, from: Data("{\"busy\":12,\"quiet\":2,\"rejected\":false}".utf8))
        #expect(legacy.qualified)
    }

    @Test func csvWorkoutSynthesizesDeterministicWhoopID() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(1800)
        let raw = WhoopArchive.Workout(start: start, end: end, sport: "Rowing", strain: 10.2)
        let a = WhoopWorkoutRecord.fromCSV(raw, firstSeenAt: end)
        let b = WhoopWorkoutRecord.fromCSV(raw, firstSeenAt: end.addingTimeInterval(600))
        #expect(a.whoopID == b.whoopID)
        #expect(a.derivedLabel == .cardio)
    }
}

// MARK: - W4 Offline Forecast Comparison Harness (test-only; never ships in app logic)

private enum W4Subgroup: String, CaseIterable {
    case lifting
    case cardio
    case mixed
    case rest
}

private enum W4Arm: String, CaseIterable {
    case standardTrio
    case currentMarkE
    case exerciseOnly
    case dailyContextOnly
    case combined
}

private struct W4ContextSignal: Equatable {
    let availableAt: Date
    let kind: String
    let value: Double
}

private struct W4Window: Equatable {
    let id: String
    let predictionTime: Date
    let followUpEnd: Date
    let subgroup: W4Subgroup
    let actualGlucose: Double
    let predictions: [W4Arm: Double]
    let signals: [W4ContextSignal]
}

private struct W4Metrics: Equatable {
    let count: Int
    let mae: Double
    let p95Error: Double
    let maxError: Double
    let bias: Double
    let missedLows: Int
    let falseLowWarnings: Int
}

private enum W4Evaluator {
    static let lowThreshold = 70.0

    /// Rejects any feature or score that was not available at `predictionTime`.
    static func visibleSignals(for window: W4Window) -> [W4ContextSignal] {
        window.signals.filter { $0.availableAt <= window.predictionTime }
    }

    /// Splits sorted windows chronologically while keeping overlapping workout follow-ups inside the same block.
    static func temporalSplit(
        _ windows: [W4Window],
        trainFraction: Double = 0.6,
        valFraction: Double = 0.2
    ) -> (train: [W4Window], val: [W4Window], test: [W4Window]) {
        let sorted = windows.sorted { $0.predictionTime < $1.predictionTime }
        guard sorted.count >= 3 else { return (sorted, [], []) }
        var trainEnd = max(1, Int(Double(sorted.count) * trainFraction))
        while trainEnd < sorted.count - 2, sorted[trainEnd].predictionTime < sorted[trainEnd - 1].followUpEnd {
            trainEnd += 1
        }
        var valEnd = max(trainEnd + 1, Int(Double(sorted.count) * (trainFraction + valFraction)))
        while valEnd < sorted.count - 1, sorted[valEnd].predictionTime < sorted[valEnd - 1].followUpEnd {
            valEnd += 1
        }
        return (Array(sorted[..<trainEnd]), Array(sorted[trainEnd ..< valEnd]), Array(sorted[valEnd...]))
    }

    static func metrics(for windows: [W4Window], arm: W4Arm, subgroup: W4Subgroup? = nil) -> W4Metrics? {
        let subset = windows.filter { subgroup == nil || $0.subgroup == subgroup }
        guard !subset.isEmpty else { return nil }
        var absErrors = [Double]()
        var signedSum = 0.0
        var missedLows = 0
        var falseLows = 0
        for w in subset {
            guard let pred = w.predictions[arm], pred.isFinite else { return nil }
            let error = pred - w.actualGlucose
            absErrors.append(abs(error))
            signedSum += error
            if w.actualGlucose < lowThreshold, pred >= lowThreshold { missedLows += 1 }
            if w.actualGlucose >= lowThreshold, pred < lowThreshold { falseLows += 1 }
        }
        absErrors.sort()
        let mae = absErrors.reduce(0, +) / Double(absErrors.count)
        let p95Index = min(absErrors.count - 1, Int((Double(absErrors.count - 1) * 0.95).rounded(.up)))
        return W4Metrics(
            count: absErrors.count,
            mae: mae,
            p95Error: absErrors[p95Index],
            maxError: absErrors.last ?? 0,
            bias: signedSum / Double(absErrors.count),
            missedLows: missedLows,
            falseLowWarnings: falseLows
        )
    }

    /// Promotes a candidate only if overall MAE improves with zero extra missed lows and no subgroup regression.
    static func shouldPromote(
        candidate: W4Arm,
        over baseline: W4Arm,
        on test: [W4Window],
        maxSubgroupRegression: Double = 0.5
    ) -> Bool {
        guard let cAll = metrics(for: test, arm: candidate),
              let bAll = metrics(for: test, arm: baseline),
              cAll.mae < bAll.mae,
              cAll.missedLows <= bAll.missedLows
        else { return false }
        for group in W4Subgroup.allCases {
            guard let cGroup = metrics(for: test, arm: candidate, subgroup: group),
                  let bGroup = metrics(for: test, arm: baseline, subgroup: group)
            else { continue }
            if cGroup.missedLows > bGroup.missedLows || cGroup.mae > bGroup.mae + maxSubgroupRegression {
                return false
            }
        }
        return true
    }
}

@Suite("W4 forecast evaluation harness") struct WhoopForecastEvaluatorTests {
    @Test func temporalSplitPreventsLookaheadAndFollowUpLeakage() {
        let t0 = Date(timeIntervalSince1970: 1_800_200_000)
        let windows = [
            W4Window(
                id: "w1", predictionTime: t0, followUpEnd: t0.addingTimeInterval(6 * 3600),
                subgroup: .cardio, actualGlucose: 110, predictions: [.standardTrio: 115],
                signals: [
                    W4ContextSignal(availableAt: t0.addingTimeInterval(-60), kind: "hr_mean", value: 145),
                    W4ContextSignal(availableAt: t0.addingTimeInterval(3600), kind: "final_day_strain", value: 16.4)
                ]
            ),
            W4Window(
                id: "w2", predictionTime: t0.addingTimeInterval(2 * 3600), followUpEnd: t0.addingTimeInterval(8 * 3600),
                subgroup: .cardio, actualGlucose: 68, predictions: [.standardTrio: 74], signals: []
            ),
            W4Window(
                id: "w3", predictionTime: t0.addingTimeInterval(24 * 3600), followUpEnd: t0.addingTimeInterval(30 * 3600),
                subgroup: .lifting, actualGlucose: 140, predictions: [.standardTrio: 130], signals: []
            ),
            W4Window(
                id: "w4", predictionTime: t0.addingTimeInterval(48 * 3600), followUpEnd: t0.addingTimeInterval(54 * 3600),
                subgroup: .rest, actualGlucose: 120, predictions: [.standardTrio: 118], signals: []
            )
        ]

        // Only signals available at or before predictionTime are visible.
        let visible = W4Evaluator.visibleSignals(for: windows[0])
        #expect(visible.map(\.kind) == ["hr_mean"])

        // Follow-up overlap forces w1 and w2 to stay in the same block.
        let split = W4Evaluator.temporalSplit(windows, trainFraction: 0.25, valFraction: 0.25)
        #expect(split.train.map(\.id) == ["w1", "w2"])
        #expect(split.val.map(\.id) == ["w3"])
        #expect(split.test.map(\.id) == ["w4"])
    }

    @Test func matchedArmComparisonAndRollbackGateBlockHiddenFailures() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_300_000)
        // Synthetic held-out test set: exerciseOnly helps overall & lows; dailyContextOnly hurts lifting & misses a low.
        let test: [W4Window] = [
            W4Window(
                id: "cardio-low", predictionTime: t0, followUpEnd: t0.addingTimeInterval(21600),
                subgroup: .cardio, actualGlucose: 62,
                predictions: [.standardTrio: 82, .currentMarkE: 74, .exerciseOnly: 66, .dailyContextOnly: 85, .combined: 68],
                signals: []
            ),
            W4Window(
                id: "lifting-rise", predictionTime: t0.addingTimeInterval(86400), followUpEnd: t0.addingTimeInterval(108_000),
                subgroup: .lifting, actualGlucose: 165,
                predictions: [.standardTrio: 145, .currentMarkE: 150, .exerciseOnly: 160, .dailyContextOnly: 132, .combined: 159],
                signals: []
            ),
            W4Window(
                id: "mixed-drop", predictionTime: t0.addingTimeInterval(172_800), followUpEnd: t0.addingTimeInterval(194_400),
                subgroup: .mixed, actualGlucose: 68,
                predictions: [.standardTrio: 80, .currentMarkE: 76, .exerciseOnly: 69, .dailyContextOnly: 84, .combined: 71],
                signals: []
            ),
            W4Window(
                id: "rest-stable", predictionTime: t0.addingTimeInterval(259_200), followUpEnd: t0.addingTimeInterval(280_800),
                subgroup: .rest, actualGlucose: 112,
                predictions: [.standardTrio: 114, .currentMarkE: 114, .exerciseOnly: 114, .dailyContextOnly: 109, .combined: 113],
                signals: []
            )
        ]

        let baseline = try #require(W4Evaluator.metrics(for: test, arm: .standardTrio))
        let exercise = try #require(W4Evaluator.metrics(for: test, arm: .exerciseOnly))
        let daily = try #require(W4Evaluator.metrics(for: test, arm: .dailyContextOnly))
        #expect(baseline.missedLows == 2)
        #expect(exercise.missedLows == 0)
        #expect(exercise.mae < baseline.mae)
        #expect(daily.mae > baseline.mae)

        #expect(W4Evaluator.shouldPromote(candidate: .exerciseOnly, over: .standardTrio, on: test))
        #expect(!W4Evaluator.shouldPromote(candidate: .dailyContextOnly, over: .standardTrio, on: test))
        // Combined misses mixed-drop (71 vs 68) while exerciseOnly does not; gate blocks promoting combined over exerciseOnly.
        #expect(!W4Evaluator.shouldPromote(candidate: .combined, over: .exerciseOnly, on: test))
    }
}

@Suite("W2 API v2 decoder and W1 diagnostics") struct WhoopAPIV2AndDiagnosticsTests {
    @Test func v2PayloadsRespectScoreStateNapsAndCompleteCycles() throws {
        let decoder = WhoopAPIV2.decoder()

        let workoutJSON = """
        {"records":[{"id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","start":"2026-12-28T17:00:00.000Z","end":"2026-12-28T17:45:00.000Z","updated_at":"2026-12-28T17:50:00Z","timezone_offset":"-05:00","sport_name":"Weightlifting","score_state":"SCORED","score":{"strain":10.4}}],"next_token":"page-2"}
        """
        let page = try decoder.decode(WhoopAPIV2.Page<WhoopAPIV2.WorkoutPayload>.self, from: Data(workoutJSON.utf8))
        #expect(page.nextToken == "page-2")
        let record = page.records[0].toWorkoutRecord(firstSeenAt: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(record.whoopID == "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        #expect(record.derivedLabel == .lifting)
        #expect(record.strain == 10.4)

        let pendingRecoveryJSON = """
        {"cycle_id":1234567890123,"sleep_id":"sleep-1","score_state":"PENDING_SCORE","score":{"recovery_score":80,"resting_heart_rate":52,"hrv_rmssd_milli":66}}
        """
        let pending = try decoder.decode(WhoopAPIV2.RecoveryPayload.self, from: Data(pendingRecoveryJSON.utf8))
        #expect(!pending.isScored)
        #expect(pending.recoveryPercent == nil && pending.hrvMS == nil && pending.restingHR == nil)

        let napJSON = """
        {"id":"nap-1","start":"2026-12-28T19:00:00Z","end":"2026-12-28T19:30:00Z","nap":true,"score_state":"SCORED","score":{"sleep_performance_percentage":25}}
        """
        let nap = try decoder.decode(WhoopAPIV2.SleepPayload.self, from: Data(napJSON.utf8))
        #expect(!nap.isMainSleep)
        #expect(nap.scoredPerformance == 25)

        let activeCycleJSON = """
        {"id":42,"start":"2026-12-28T07:00:00Z","end":null,"score_state":"SCORED","score":{"strain":12.1}}
        """
        let cycle = try decoder.decode(WhoopAPIV2.CyclePayload.self, from: Data(activeCycleJSON.utf8))
        #expect(!cycle.isComplete)
        #expect(cycle.strainIfComplete == nil)

        // Rate limiting, auth matrix, and 72h overlapping sync URL.
        #expect(WhoopAPIV2.rateLimitRetryDelay(statusCode: 200, headers: ["X-RateLimit-Reset": "12"]) == nil)
        #expect(WhoopAPIV2.rateLimitRetryDelay(statusCode: 429, headers: ["x-ratelimit-reset": "17"]) == 17)
        #expect(WhoopAPIV2.rateLimitRetryDelay(statusCode: 429, headers: ["X-RateLimit-Reset": "9999"]) == 300)
        #expect(WhoopAPIV2.nextAction(forStatusCode: 401, hasAttemptedRefresh: false) == .refreshOnce)
        #expect(WhoopAPIV2.nextAction(forStatusCode: 401, hasAttemptedRefresh: true) == .requireReauth)
        #expect(WhoopAPIV2.nextAction(forStatusCode: 403, hasAttemptedRefresh: false) == .revokeAndClearTokens)
        #expect(WhoopAPIV2.nextAction(forStatusCode: 429, hasAttemptedRefresh: false) == .waitAndRetry)
        #expect(WhoopAPIV2.nextAction(forStatusCode: 503, hasAttemptedRefresh: false) == .keepCacheAndRetryLater)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let window = WhoopAPIV2.syncWindow(now: now)
        #expect(window.end.timeIntervalSince(window.start) == 72 * 3600)
        let url = try #require(
            WhoopAPIV2
                .collectionURL(path: "v2/activity/workout", start: window.start, end: window.end, nextToken: "abc")
        )
        #expect(url.absoluteString.contains("nextToken=abc"))
    }

    @Test func diagnosticsRingBufferAndWhoopLogBackupExclusion() throws {
        var log = WhoopDiagnosticsLog()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0 ..< 210 {
            log.record(.discoveryRetry, detail: "retry \(i)", elapsedSeconds: 5, at: t0.addingTimeInterval(Double(i)))
        }
        #expect(log.events.count == WhoopDiagnosticsLog.maxEvents)
        log.record(.disconnected, detail: "timeout", at: t0)
        log.record(.firstFreshReading, detail: "ok", elapsedSeconds: 8.5, at: t0.addingTimeInterval(9))
        log.record(.duplicateSubscriptionPrevented, detail: "already notifying", at: t0)
        log.noteBeatIntervals(false, at: t0)
        log.noteBeatIntervals(false, at: t0.addingTimeInterval(1))
        log.noteBeatIntervals(true, at: t0.addingTimeInterval(2))
        #expect(log.gapCount == 1)
        #expect(log.duplicateSubscriptionsPrevented == 1)
        #expect(log.latestReconnectLatencySeconds == 8.5)
        #expect(log.events.filter { $0.kind == .beatIntervalsObserved }.count == 2)

        // WhoopLog sets backup exclusion on creation.
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("whoop-log-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let csvLog = WhoopLog(url: fileURL)
        try csvLog.append(try #require(WhoopLog.line(date: t0, bpms: [120], load: 2, hrv: 45, answer: nil)))
        #if os(iOS)
            var fresh = fileURL
            fresh.removeCachedResourceValue(forKey: .isExcludedFromBackupKey)
            #expect(try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #else
            #expect(getxattr(fileURL.path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) > 0)
        #endif
    }
}

@Suite("WHOOP Gym safety lock") struct WhoopGymLockTests {
    @Test("Insulin is locked without a simulated pump, or with Nightscout upload on") func lockCoversBothCauses() {
        #expect(WhoopGymLock.reason(hasSimulatedPump: true, uploadsToNightscout: false) == nil)
        #expect(WhoopGymLock.reason(hasSimulatedPump: false, uploadsToNightscout: false) != nil)
        #expect(WhoopGymLock.reason(hasSimulatedPump: true, uploadsToNightscout: true) != nil)
        #expect(WhoopGymLock.reason(hasSimulatedPump: false, uploadsToNightscout: true) != nil)
    }

    @Test(
        "A running Gym target is blocked at enactment once the pump or upload changes"
    ) func enactmentIsBlockedWhileTheTargetRuns() {
        // Nothing of ours running: an ordinary Trio loop must never be blocked.
        #expect(WhoopGymLock.enactmentBlockReason(
            gymRunning: false,
            hasSimulatedPump: false,
            uploadsToNightscout: true
        ) == nil)
        // The one state that may enact: our target, simulated pump, upload off.
        #expect(WhoopGymLock.enactmentBlockReason(
            gymRunning: true,
            hasSimulatedPump: true,
            uploadsToNightscout: false
        ) == nil)
        // A real pump appeared while the target was still running.
        #expect(WhoopGymLock.enactmentBlockReason(
            gymRunning: true,
            hasSimulatedPump: false,
            uploadsToNightscout: false
        ) != nil)
        // Upload switched on mid-target: the gap this suite was written for.
        let uploadOn = WhoopGymLock.enactmentBlockReason(
            gymRunning: true,
            hasSimulatedPump: true,
            uploadsToNightscout: true
        )
        #expect(uploadOn != nil)
        // The text reaches the loop warning and the delivery receipt, so it must name the cause.
        #expect(uploadOn?.contains("blocked before enactment") == true)
        #expect(uploadOn?.contains("Nightscout") == true)
    }
}

@Suite("WHOOP insulin curve peak") struct WhoopInsulinCurvePeakTests {
    @Test("The curve follows the user's insulin peak instead of Trio's default") func curveFollowsThePeakSetting() {
        let lyumjev = WhoopInsulinCurve(peak: 45)
        let trioDefault = WhoopInsulinCurve(peak: WhoopInsulinCurve.defaultPeak)
        #expect(lyumjev.peak == 45)
        // A 45-minute peak is already past its peak at one hour, so more of the unit has acted.
        #expect(lyumjev.acted(afterMinutes: 60) > trioDefault.acted(afterMinutes: 60))
        // Both still deliver the same whole unit by the end of the duration.
        #expect(abs(lyumjev.acted(afterMinutes: 900) - trioDefault.acted(afterMinutes: 900)) < 0.01)
        // The static route still answers for screens and tests with no settings to read.
        #expect(WhoopInsulinCurve.acted(afterMinutes: 60) == trioDefault.acted(afterMinutes: 60))
    }

    @Test("An absurd stored peak is clamped rather than fed into the tau maths") func peakIsClamped() {
        #expect(WhoopInsulinCurve(peak: 0).peak == WhoopInsulinCurve.peakRange.lowerBound)
        #expect(WhoopInsulinCurve(peak: -20).peak == WhoopInsulinCurve.peakRange.lowerBound)
        // 300 would make 1 - 2 * peak / duration zero and send tau to infinity.
        #expect(WhoopInsulinCurve(peak: 300).peak == WhoopInsulinCurve.peakRange.upperBound)
        #expect(WhoopInsulinCurve(peak: .nan).peak == WhoopInsulinCurve.defaultPeak)
        #expect(WhoopInsulinCurve(peak: .infinity).peak == WhoopInsulinCurve.defaultPeak)
        // Every clamped curve still produces a usable, rising table.
        for peak in [0.0, -20, 300, Double.nan] {
            let curve = WhoopInsulinCurve(peak: peak)
            #expect(curve.acted(afterMinutes: 30) > 0)
            #expect(curve.acted(afterMinutes: 120) > curve.acted(afterMinutes: 30))
        }
    }

    @Test("A shorter peak needs a smaller cut, because each unit had acted more by the low") func neededCutFollowsTheCurve() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let doses = [(date: start, units: 2.0)]
        // 78 is only just under the 80 floor, so neither estimate reaches the 30% cap and the
        // two can actually be compared.
        let glucose = [(date: start.addingTimeInterval(60 * 60), value: 78.0)]
        let withLyumjev = try #require(WhoopLearner.neededCut(
            glucose: glucose,
            doses: doses,
            sensitivity: 50,
            curve: WhoopInsulinCurve(peak: 45)
        ))
        let withDefault = try #require(WhoopLearner.neededCut(
            glucose: glucose,
            doses: doses,
            sensitivity: 50,
            curve: WhoopInsulinCurve(peak: WhoopInsulinCurve.defaultPeak)
        ))
        #expect(withLyumjev < withDefault)
        #expect(withLyumjev > 0)
    }
}

@Suite("WHOOP cut policy by session type") struct WhoopCutPolicyTests {
    @Test("A lifting session on its own earns half the cut, an isolated walk earns none") func shareBySessionType() {
        // A session with no other within the cluster window barely moved his chance of going low in
        // the later, higher-insulin regime, so it is halved. Clustering is what the risk sat on.
        #expect(WhoopCutPolicy.isolatedShare == 0.5)
        #expect(WhoopCutPolicy.share(label: .lifting, isRepeatInCluster: false) == WhoopCutPolicy.isolatedShare)
        #expect(WhoopCutPolicy.share(label: .walk, isRepeatInCluster: false) == 0)
        #expect(WhoopCutPolicy.share(label: .dismissed, isRepeatInCluster: false) == 0)
        // Nothing in the export measured cardio, so it is reduced rather than trusted or ignored.
        for label in [WhoopActivityLabel.cardio, .other, .unknown] {
            #expect(
                WhoopCutPolicy.share(label: label, isRepeatInCluster: false)
                    == WhoopCutPolicy.unvalidatedShare
            )
            #expect(WhoopCutPolicy.isUnvalidated(label: label))
        }
        #expect(!WhoopCutPolicy.isUnvalidated(label: .lifting))
        #expect(!WhoopCutPolicy.isUnvalidated(label: .walk))
    }

    @Test("A second session inside the cluster window earns the whole cut whatever it was") func clusteredSessionsEarnTheFullCut() {
        for label in [WhoopActivityLabel.walk, .cardio, .other, .unknown, .lifting] {
            #expect(WhoopCutPolicy.share(label: label, isRepeatInCluster: true) == 1)
        }
        // Saying it was not a workout still wins over everything.
        #expect(WhoopCutPolicy.share(label: .dismissed, isRepeatInCluster: true) == 0)
    }

    @Test("Only a prior session inside the window counts as a cluster") func clusterWindowBoundaries() {
        let end = Date(timeIntervalSince1970: 1_700_000_000)
        let window = WhoopCutPolicy.clusterWindow
        #expect(WhoopCutPolicy.isRepeatInCluster(endingAt: end, priorEnds: []) == false)
        #expect(WhoopCutPolicy.isRepeatInCluster(
            endingAt: end,
            priorEnds: [end.addingTimeInterval(-window + 60)]
        ))
        #expect(WhoopCutPolicy.isRepeatInCluster(
            endingAt: end,
            priorEnds: [end.addingTimeInterval(-window - 60)]
        ) == false)
        // A session that has not finished yet is not a prior one.
        #expect(WhoopCutPolicy.isRepeatInCluster(
            endingAt: end,
            priorEnds: [end.addingTimeInterval(600)]
        ) == false)
        #expect(WhoopCutPolicy.isRepeatInCluster(endingAt: end, priorEnds: [end]) == false)
    }

    @Test("The applied cut scales the learned cut and never goes negative") func cutScalesTheLearnedCut() {
        #expect(WhoopCutPolicy.cut(from: 20, label: .lifting, isRepeatInCluster: false) == 10)
        #expect(WhoopCutPolicy.cut(from: 20, label: .lifting, isRepeatInCluster: true) == 20)
        #expect(WhoopCutPolicy.cut(from: 20, label: .walk, isRepeatInCluster: false) == 0)
        #expect(WhoopCutPolicy.cut(from: 20, label: .cardio, isRepeatInCluster: false) == 10)
        #expect(WhoopCutPolicy.cut(from: 20, label: .walk, isRepeatInCluster: true) == 20)
        #expect(WhoopCutPolicy.cut(from: 0, label: .lifting, isRepeatInCluster: false) == 0)
        #expect(WhoopCutPolicy.cut(from: -5, label: .lifting, isRepeatInCluster: false) == 0)
        // 15 halved rounds to 8, so an odd learned cut still produces a whole percentage.
        #expect(WhoopCutPolicy.cut(from: 15, label: .unknown, isRepeatInCluster: false) == 8)
    }

    @Test("The screen is told when a cut is untested, and why a walk got none") func reasonSpeaksPlainly() {
        let untested = WhoopCutPolicy.reason(label: .cardio, isRepeatInCluster: false, cut: 10)
        #expect(untested.contains("untested"))
        let walk = WhoopCutPolicy.reason(label: .walk, isRepeatInCluster: false, cut: 0)
        #expect(walk.contains("walk"))
        #expect(walk.contains("No change"))
        let cluster = WhoopCutPolicy.reason(label: .walk, isRepeatInCluster: true, cut: 20)
        #expect(cluster.contains("Second session"))
        #expect(cluster.contains("full cut"))
        let dismissed = WhoopCutPolicy.reason(label: .dismissed, isRepeatInCluster: false, cut: 0)
        #expect(dismissed.contains("not a workout"))
        // Lifting was measured, so a halved lone session must not be called untested.
        let lifting = WhoopCutPolicy.reason(label: .lifting, isRepeatInCluster: false, cut: 10)
        #expect(!lifting.contains("untested"))
        #expect(lifting.contains("on its own"))
        #expect(lifting.contains("half"))
        // A clustered session takes the whole cut, so it must not talk about halving.
        #expect(!WhoopCutPolicy.reason(label: .lifting, isRepeatInCluster: true, cut: 20).contains("half"))
    }
}

@Suite("WHOOP balanced trade gate") struct WhoopBalancedGateTests {
    private func outcome(_ windows: Int, low: Double, high: Double) -> WhoopBalancedGate.Outcome {
        WhoopBalancedGate.Outcome(windows: windows, lowSharePercent: low, highSharePercent: high)
    }

    @Test("A change that removes lows for little extra high time is kept") func keepsAFairTrade() {
        let verdict = WhoopBalancedGate.verdict(
            candidate: outcome(80, low: 20, high: 21),
            baseline: outcome(80, low: 32, high: 17)
        )
        #expect(verdict.isKeep)
        // Exactly at the limit still counts, since the limit is "no more than".
        #expect(WhoopBalancedGate.verdict(
            candidate: outcome(80, low: 20, high: 22),
            baseline: outcome(80, low: 32, high: 17)
        ).isKeep)
    }

    @Test("A change that buys fewer lows with too much high time is rejected") func rejectsTooMuchHighTime() {
        let verdict = WhoopBalancedGate.verdict(
            candidate: outcome(80, low: 20, high: 23.5),
            baseline: outcome(80, low: 32, high: 17)
        )
        #expect(!verdict.isKeep)
        guard case let .reject(why) = verdict else { return }
        #expect(why.contains("above 180"))
        #expect(why.contains("6.5 points"))
    }

    @Test("A change that does not reduce lows is rejected however good it looks elsewhere") func rejectsNoImprovementInLows() {
        for candidateLow in [32.0, 40.0] {
            let verdict = WhoopBalancedGate.verdict(
                candidate: outcome(80, low: candidateLow, high: 10),
                baseline: outcome(80, low: 32, high: 17)
            )
            #expect(!verdict.isKeep)
            guard case let .reject(why) = verdict else { continue }
            #expect(why.contains("Did not reduce lows"))
        }
    }

    @Test("Too few windows on either side is not enough to judge") func rejectsThinEvidence() {
        let thin = WhoopBalancedGate.verdict(
            candidate: outcome(19, low: 10, high: 17),
            baseline: outcome(80, low: 32, high: 17)
        )
        #expect(!thin.isKeep)
        guard case let .reject(why) = thin else { return }
        #expect(why.contains("Not enough windows"))
        // The same comparison passes once both sides have enough.
        #expect(WhoopBalancedGate.verdict(
            candidate: outcome(20, low: 10, high: 17),
            baseline: outcome(20, low: 32, high: 17)
        ).isKeep)
    }
}

@Suite("WHOOP cut against the user's own override") struct WhoopOverrideInteractionTests {
    @Test("A neutral override no longer holds the cut to basal only") func neutralOverrideStillScalesEverything() {
        // NoSMB: percentage left at 100, ISF and CR scaling off. This is Evan's usual override.
        #expect(WhoopInsulinScale.scalesIsfAndCr(
            whoopActive: true,
            overrideActive: true,
            userPercentage: 100,
            overrideIsfAndCr: false
        ))
        #expect(WhoopInsulinScale.basalOnlyNote(
            whoopActive: true,
            overrideActive: true,
            userPercentage: 100,
            overrideIsfAndCr: false
        ) == nil)
    }

    @Test("An override with its own percentage keeps its setting, and says what that costs") func realOverrideKeepsItsSetting() {
        #expect(!WhoopInsulinScale.scalesIsfAndCr(
            whoopActive: true,
            overrideActive: true,
            userPercentage: 80,
            overrideIsfAndCr: false
        ))
        let note = WhoopInsulinScale.basalOnlyNote(
            whoopActive: true,
            overrideActive: true,
            userPercentage: 80,
            overrideIsfAndCr: false
        )
        #expect(note?.contains("basal only") == true)
        // An override that does scale ISF and CR needs no warning.
        #expect(WhoopInsulinScale.scalesIsfAndCr(
            whoopActive: true,
            overrideActive: true,
            userPercentage: 80,
            overrideIsfAndCr: true
        ))
        #expect(WhoopInsulinScale.basalOnlyNote(
            whoopActive: true,
            overrideActive: true,
            userPercentage: 80,
            overrideIsfAndCr: true
        ) == nil)
    }

    @Test("Without WHOOP nothing changes, and WHOOP alone scales everything") func unchangedWithoutWhoop() {
        for isfAndCr in [true, false] {
            #expect(WhoopInsulinScale.scalesIsfAndCr(
                whoopActive: false,
                overrideActive: true,
                userPercentage: 80,
                overrideIsfAndCr: isfAndCr
            ) == isfAndCr)
        }
        #expect(!WhoopInsulinScale.scalesIsfAndCr(
            whoopActive: false,
            overrideActive: false,
            userPercentage: 100,
            overrideIsfAndCr: true
        ))
        #expect(WhoopInsulinScale.scalesIsfAndCr(
            whoopActive: true,
            overrideActive: false,
            userPercentage: 100,
            overrideIsfAndCr: false
        ))
        #expect(WhoopInsulinScale.basalOnlyNote(
            whoopActive: false,
            overrideActive: true,
            userPercentage: 80,
            overrideIsfAndCr: false
        ) == nil)
    }
}

@Suite("WHOOP cut expressed as a temp target") struct WhoopTargetCutTests {
    /// Mirrors DetermineBasal.calculateSensitivityRatio so the inversion is checked against the
    /// formula the algorithm actually runs, not against a second copy of my own arithmetic.
    private func orefRatio(target: Double, halfBasal: Double) -> Double {
        let c = halfBasal - 100
        return (c / (c + target - 100) * 100).rounded() / 100
    }

    @Test("The target it picks really does produce the cut, by oref's own formula") func targetRoundTripsThroughOref() throws {
        for halfBasal in [120.0, 140.0, 160.0, 180.0] {
            for cut in [5, 10, 15, 20, 25, 30] {
                guard let target = WhoopTargetCut.target(forCutPercent: cut, halfBasalTarget: halfBasal) else { continue }
                let achieved = (1 - orefRatio(target: target, halfBasal: halfBasal)) * 100
                // The figure reported to the screen must match what oref will actually do.
                #expect(abs(WhoopTargetCut.cutPercent(forTarget: target, halfBasalTarget: halfBasal) - achieved) < 0.001)
                // And no other whole target gets closer to the cut asked for. Testing the property
                // rather than a tolerance, because how close is reachable depends on halfBasal.
                let best = stride(from: 101.0, through: WhoopTargetCut.maxTarget, by: 1)
                    .map { abs((1 - orefRatio(target: $0, halfBasal: halfBasal)) * 100 - Double(cut)) }
                    .min() ?? 0
                #expect(
                    abs(achieved - Double(cut)) <= best + 0.001,
                    "halfBasal \(halfBasal) cut \(cut): target \(target) gave \(achieved), best reachable was off by \(best)"
                )
            }
        }
    }

    @Test("The documented example lands where Trio's default settings say it should") func knownExample() throws {
        // halfBasal 160 is Trio's default, so c is 60. A 30% cut needs 100 + 60 * 0.3/0.7 = 125.7.
        let target = try #require(WhoopTargetCut.target(forCutPercent: 30, halfBasalTarget: 160))
        #expect(target == 126)
        #expect(abs(WhoopTargetCut.cutPercent(forTarget: 126, halfBasalTarget: 160) - 30) < 0.001)
        // The existing WHOOP Gym target of 130 is a 33% cut on those settings.
        #expect(abs(WhoopTargetCut.cutPercent(forTarget: 130, halfBasalTarget: 160) - 33) < 0.001)
    }

    @Test("Nothing to do, and settings that cannot deliver, both return no target") func refusesWhatItCannotDo() {
        #expect(WhoopTargetCut.target(forCutPercent: 0, halfBasalTarget: 160) == nil)
        #expect(WhoopTargetCut.target(forCutPercent: -5, halfBasalTarget: 160) == nil)
        #expect(WhoopTargetCut.target(forCutPercent: 100, halfBasalTarget: 160) == nil)
        // c would be zero or negative, so the formula cannot reduce insulin at all.
        #expect(WhoopTargetCut.target(forCutPercent: 20, halfBasalTarget: 100) == nil)
        #expect(WhoopTargetCut.target(forCutPercent: 20, halfBasalTarget: 80) == nil)
        #expect(WhoopTargetCut.cutPercent(forTarget: 130, halfBasalTarget: 100) == 0)
        // A target at or below normal reduces nothing.
        #expect(WhoopTargetCut.cutPercent(forTarget: 100, halfBasalTarget: 160) == 0)
        #expect(WhoopTargetCut.cutPercent(forTarget: 90, halfBasalTarget: 160) == 0)
    }

    @Test("A cut needing a target above the ceiling is refused, not silently shrunk") func respectsTheCeiling() {
        // On Trio's default c of 60, a 50% cut would need 160, which is the ceiling exactly.
        #expect(WhoopTargetCut.target(forCutPercent: 50, halfBasalTarget: 160) == 160)
        #expect(WhoopTargetCut.target(forCutPercent: 55, halfBasalTarget: 160) == nil)
        // A large half basal setting makes even a modest cut unreachable.
        #expect(WhoopTargetCut.target(forCutPercent: 30, halfBasalTarget: 300) == nil)
        // The screen can ask what the most these settings can do is.
        #expect(abs(WhoopTargetCut.largestCut(halfBasalTarget: 160) - 50) < 0.001)
        // A smaller half basal span reaches much further: c is 20, so 160 gives a ratio of 0.25.
        #expect(abs(WhoopTargetCut.largestCut(halfBasalTarget: 120) - 75) < 0.001)
    }

    @Test("The route says plainly when a preference stops it working") func blockReasonNamesTheSetting() {
        #expect(WhoopTargetCut.blockReason(highTemptargetRaisesSensitivity: true, halfBasalTarget: 160) == nil)
        let off = WhoopTargetCut.blockReason(highTemptargetRaisesSensitivity: false, halfBasalTarget: 160)
        #expect(off?.contains("High temp target raises sensitivity") == true)
        let badHalfBasal = WhoopTargetCut.blockReason(highTemptargetRaisesSensitivity: true, halfBasalTarget: 100)
        #expect(badHalfBasal?.contains("Half basal") == true)
    }
}

@Suite("Saying the gym is coming") struct WhoopPreGymTests {
    private let started = Date(timeIntervalSince1970: 1_700_000_000)

    @Test("It waits through the lead and the grace, then gives up") func givesUpWhenNothingHappens() {
        #expect(WhoopPreGym.expiry(startedAt: started, now: started, workoutStarted: false) == nil)
        // Still inside the hour it was asked to cover.
        #expect(WhoopPreGym.expiry(startedAt: started, now: started + 59 * 60, workoutStarted: false) == nil)
        // Past the hour but inside the grace, because sessions start late.
        #expect(WhoopPreGym.expiry(startedAt: started, now: started + 85 * 60, workoutStarted: false) == nil)
        // Past both, so insulin has been held back for a session that is not coming.
        let reason = WhoopPreGym.expiry(startedAt: started, now: started + 91 * 60, workoutStarted: false)
        #expect(reason?.contains("90 minutes") == true)
    }

    @Test("A session under way keeps it, however long ago it was asked for") func workoutKeepsIt() {
        #expect(WhoopPreGym.expiry(startedAt: started, now: started + 91 * 60, workoutStarted: true) == nil)
        #expect(WhoopPreGym.expiry(startedAt: started, now: started + 10 * 3600, workoutStarted: true) == nil)
    }

    @Test("The target's own duration outlasts the wait, so the two cannot disagree") func durationCoversTheWait() {
        // If the app never wakes again, the temp target must expire no sooner than expiry would
        // have cancelled it, and no later, or insulin keeps being held back unguarded.
        #expect(WhoopPreGym.minutes == Decimal((WhoopPreGym.lead + WhoopPreGym.grace) / 60))
        #expect(WhoopPreGym.minutes == 90)
    }

    @Test("An early target is still a WHOOP Gym target, so every Phase 1 guard covers it") func reusesTheGuardedPath() {
        // The point of reusing the name is that the locks apply unchanged.
        #expect(WhoopGymLock.reason(hasSimulatedPump: false, uploadsToNightscout: false) != nil)
        #expect(WhoopGymLock.reason(hasSimulatedPump: true, uploadsToNightscout: true) != nil)
        #expect(WhoopGymLock.reason(hasSimulatedPump: true, uploadsToNightscout: false) == nil)
        #expect(WhoopGymLock.enactmentBlockReason(
            gymRunning: true, hasSimulatedPump: false, uploadsToNightscout: false
        ) != nil)
    }
}

@Suite("Choosing how to deliver the cut") struct WhoopCutRouteTests {
    private func prefs(sigmoid: Bool, newFormula: Bool = true, raises: Bool = true, halfBasal: Decimal = 160) -> Preferences {
        var p = Preferences()
        p.useNewFormula = newFormula
        p.sigmoid = sigmoid
        p.highTemptargetRaisesSensitivity = raises
        p.halfBasalExerciseTarget = halfBasal
        return p
    }

    @Test("Sigmoid still takes the percentage, so Phase 3's evidence stays comparable") func sigmoidUnchanged() {
        let route = WhoopCutRoute.route(cut: 20, mock: true, uploading: false, preferences: prefs(sigmoid: true))
        #expect(route == .percentage(20))
    }

    @Test("Logarithmic, which used to do nothing at all, now gets a target") func logarithmicGetsATarget() throws {
        let route = WhoopCutRoute.route(cut: 30, mock: true, uploading: false, preferences: prefs(sigmoid: false))
        guard case let .target(target, delivers) = route else {
            Issue.record("expected a target, got \(route)")
            return
        }
        #expect(target == 126)
        #expect(abs(delivers - 30) < 0.001)
    }

    @Test("Every lock refuses both routes, so the target is not an unguarded way in") func locksRefuseBoth() {
        // A real pump, under either dynamic ISF mode.
        for sigmoid in [true, false] {
            let real = WhoopCutRoute.route(cut: 20, mock: false, uploading: false, preferences: prefs(sigmoid: sigmoid))
            #expect(real == .blocked("Insulin is unchanged. WHOOP only works with the Pump Simulator."))
            let uploading = WhoopCutRoute.route(cut: 20, mock: true, uploading: true, preferences: prefs(sigmoid: sigmoid))
            if case let .blocked(reason) = uploading { #expect(reason.contains("Nightscout")) } else {
                Issue.record("uploading should block, got \(uploading)")
            }
        }
        // No settings at all.
        if case .blocked = WhoopCutRoute.route(cut: 20, mock: true, uploading: false, preferences: nil) {} else {
            Issue.record("missing preferences should block")
        }
    }

    @Test("It says plainly when the preference or the settings cannot deliver") func explainsWhatItCannotDo() {
        let off = WhoopCutRoute.route(
            cut: 20, mock: true, uploading: false,
            preferences: prefs(sigmoid: false, raises: false)
        )
        if case let .blocked(reason) = off { #expect(reason.contains("High temp target raises sensitivity")) } else {
            Issue.record("the preference being off should block, got \(off)")
        }
        // A cut too big for these settings names the most they allow rather than silently shrinking.
        let tooBig = WhoopCutRoute.route(cut: 60, mock: true, uploading: false, preferences: prefs(sigmoid: false))
        if case let .blocked(reason) = tooBig { #expect(reason.contains("50%")) } else {
            Issue.record("an unreachable cut should block, got \(tooBig)")
        }
        // Nothing learned means nothing to do, by either route.
        if case .blocked = WhoopCutRoute.route(cut: 0, mock: true, uploading: false, preferences: prefs(sigmoid: true)) {} else {
            Issue.record("a zero cut should do nothing")
        }
    }

    @Test("A target route never raises insulin, which is the invariant that matters") func neverRaisesInsulin() {
        // Whatever the settings, a chosen target is above the normal target, so the sensitivity
        // ratio is below 1 and insulin can only go down.
        for halfBasal in [Decimal(120), 140, 160, 200] {
            for cut in [5, 10, 20, 30, 40] {
                let route = WhoopCutRoute.route(
                    cut: cut, mock: true, uploading: false,
                    preferences: prefs(sigmoid: false, halfBasal: halfBasal)
                )
                guard case let .target(target, delivers) = route else { continue }
                #expect(target > Decimal(WhoopTargetCut.normalTarget), "halfBasal \(halfBasal) cut \(cut)")
                #expect(delivers > 0, "halfBasal \(halfBasal) cut \(cut) delivers \(delivers)")
                #expect(target <= Decimal(WhoopTargetCut.maxTarget))
            }
        }
    }
}

// MARK: - Learning on the temp-target route

/// The percentage route saves a `WhoopInsulinScale`, and `learnIfDue` waits on one. The target
/// route saved nothing, so under logarithmic dynamic ISF — what Evan actually runs — every
/// workout ended with no record for the learner to score, and the cut never moved.
@Suite("WHOOP learning on the temp-target route") struct WhoopTargetRouteLearningTests {
    static let end = Date(timeIntervalSince1970: 1_767_000_000)

    /// Logarithmic preferences, the setting that sends the cut down the target route.
    static func logarithmic() -> Preferences {
        var preferences = Preferences()
        preferences.useNewFormula = true
        preferences.sigmoid = false
        preferences.highTemptargetRaisesSensitivity = true
        preferences.halfBasalExerciseTarget = 160
        return preferences
    }

    @Test("A cut delivered as a target leaves a window the learner can score") func targetRouteLeavesAWindow() {
        let preferences = Self.logarithmic()
        // The percentage route is refused here, which is what used to end learning.
        #expect(!WhoopInsulinScale.allowed(mock: true, uploading: false, preferences: preferences))
        guard case .target = WhoopCutRoute.route(
            cut: 20, mock: true, uploading: false, preferences: preferences
        ) else {
            Issue.record("a 20% cut should be delivered as a target under logarithmic dynamic ISF")
            return
        }

        let observation = WhoopObservation(workoutEnd: Self.end)
        // The learner reads the same six hours it reads on the percentage route.
        #expect(observation.end == Self.end.addingTimeInterval(WhoopInsulinScale.observationHours * 3600))
        #expect(WhoopDue.pick(scale: nil, observation: observation, now: observation.end) == .target(observation))
    }

    @Test("Nothing is scored before the window closes") func nothingIsDueEarly() {
        let observation = WhoopObservation(workoutEnd: Self.end)
        #expect(WhoopDue.pick(scale: nil, observation: observation, now: Self.end) == nil)
        #expect(WhoopDue.pick(
            scale: nil, observation: observation, now: observation.end.addingTimeInterval(-1)
        ) == nil)
        #expect(WhoopDue.pick(scale: nil, observation: nil, now: Self.end) == nil)
    }

    /// A change of dynamic ISF setting mid-window can leave both records behind. The scale is the
    /// one the algorithm actually dosed on, so it is scored and cleared first.
    @Test("With two workouts due, the older is scored first, or it would be lost") func olderWorkoutIsScoredFirst() {
        let scale = WhoopInsulinScale(percent: 80, workoutEnd: Self.end, reason: "test")
        let observation = WhoopObservation(workoutEnd: Self.end.addingTimeInterval(-600))
        #expect(WhoopDue.pick(scale: scale, observation: observation, now: scale.end) == .target(observation))
        let later = WhoopObservation(workoutEnd: Self.end.addingTimeInterval(600))
        #expect(WhoopDue.pick(scale: scale, observation: later, now: later.end) == .percentage(scale))
    }

    @Test("Either route reports the window the learner should read") func windowIsReportedForBothRoutes() {
        let scale = WhoopInsulinScale(percent: 80, workoutEnd: Self.end, reason: "test")
        let observation = WhoopObservation(workoutEnd: Self.end)
        #expect(WhoopDue.percentage(scale).workoutEnd == Self.end)
        #expect(WhoopDue.percentage(scale).end == scale.end)
        #expect(WhoopDue.target(observation).workoutEnd == Self.end)
        #expect(WhoopDue.target(observation).end == observation.end)
        // Both routes score exactly the same span, so a lesson means the same thing either way.
        #expect(WhoopDue.percentage(scale).end == WhoopDue.target(observation).end)
    }

    /// The record has to outlive a restart, or a cut delivered before the app was killed teaches
    /// nothing — the failure this whole change exists to end.
    @Test("The observation survives a round trip through storage") func observationRoundTrips() throws {
        let observation = WhoopObservation(workoutEnd: Self.end)
        let data = try JSONEncoder().encode(observation)
        let back = try JSONDecoder().decode(WhoopObservation.self, from: data)
        #expect(back == observation)
        #expect(back.end == observation.end)
    }
}

/// `OrefDetermination.timestamp` is set only by `reportEnacted`, which does not run while dosing
/// automation is off. An open loop therefore records no window, so every workout is skipped six
/// hours later with a note about an incomplete insulin record — which reads like a data glitch
/// rather than a setting. The screen has to say so up front instead.
@Suite("WHOOP learning needs a loop that enacts") struct WhoopLearningPausedTests {
    @Test("An open loop is named as the reason nothing is learned") func openLoopIsNamed() throws {
        let paused = try #require(WhoopLearner.pausedReason(loopEnacts: false))
        #expect(paused.contains("open"))
        #expect(paused.contains("Closed Loop"))
        #expect(WhoopLearner.pausedReason(loopEnacts: true) == nil)
    }
}

/// A window used to be discarded the instant its six hours were up, before anything checked
/// whether the glucose had finished arriving. Trio reads glucose from Nightscout, which backfills
/// after the phone has been offline, so a workout that was merely late looked exactly like one
/// that was never covered — and was thrown away for good.
@Suite("WHOOP waits for late glucose before giving up on a workout") struct WhoopLateGlucoseTests {
    static let end = Date(timeIntervalSince1970: 1_767_000_000)

    @Test("A window whose glucose is still arriving is kept, not dropped") func lateGlucoseIsWaitedFor() {
        let due = WhoopDue.target(WhoopObservation(workoutEnd: Self.end))
        // The moment the window closes is exactly when backfill is most likely still outstanding.
        #expect(due.isWorthRetrying(at: due.end))
        #expect(due.isWorthRetrying(at: due.end.addingTimeInterval(WhoopDue.grace - 1)))
    }

    @Test("Waiting stops, so a genuinely uncovered workout is not retried forever") func waitingEnds() {
        let due = WhoopDue.target(WhoopObservation(workoutEnd: Self.end))
        #expect(!due.isWorthRetrying(at: due.givingUpAt))
        #expect(!due.isWorthRetrying(at: due.givingUpAt.addingTimeInterval(1)))
        #expect(due.givingUpAt == due.end.addingTimeInterval(WhoopDue.grace))
    }

    @Test("Both routes wait the same, so neither loses workouts the other keeps") func bothRoutesWaitAlike() {
        let scale = WhoopInsulinScale(percent: 80, workoutEnd: Self.end, reason: "test")
        let percentage = WhoopDue.percentage(scale)
        let target = WhoopDue.target(WhoopObservation(workoutEnd: Self.end))
        #expect(percentage.givingUpAt == target.givingUpAt)
        // Nothing is waited on while the cut is still running: the window outlasts the fade first.
        #expect(percentage.end > Self.end.addingTimeInterval(WhoopInsulinScale.fadeHours * 3600))
    }
}

/// Once the learner can actually learn, it can also learn its way to a zero cut — and a zero cut
/// used to stop every future workout from being recorded, because `workoutEnded` returns before
/// it saves anything when the cut is zero. Nothing would ever be scored again and the cut could
/// never climb back. The 60th percentile reaches zero whenever most recent workouts needed no
/// cut, which his own matched-control study puts near the boundary, so this is reachable.
@Suite("WHOOP a zero cut does not end learning") struct WhoopZeroCutTests {
    @Test("A zero learned cut leaves nothing to deliver, whatever the session was") func zeroLearnedCutZeroesEveryLabel() {
        for label in [WhoopActivityLabel.lifting, .walk, .cardio, .other, .unknown] {
            for repeated in [true, false] {
                #expect(WhoopCutPolicy.cut(from: 0, label: label, isRepeatInCluster: repeated) == 0)
            }
        }
        // Even the highest-share case — lifting, clustered — delivers nothing, so the guard in
        // `workoutEnded` fires for every workout. `WhoopMasterSwitchTests` checks that it still
        // queues the workout to be learned from.
        #expect(WhoopCutPolicy.share(label: .lifting, isRepeatInCluster: true) == 1)
    }

    @Test("A learned cut above zero still reaches the session types that earn it") func nonZeroLearnedCutStillDelivers() {
        #expect(WhoopCutPolicy.cut(from: 10, label: .lifting, isRepeatInCluster: true) == 10)
        // Halved rather than zero, so a lone session still delivers something and is still scored.
        #expect(WhoopCutPolicy.cut(from: 10, label: .lifting, isRepeatInCluster: false) == 5)
        // The lock is the learned cut being zero, not the share being zero: an isolated walk
        // earns nothing by design, and that is a separate, evidenced decision.
        #expect(WhoopCutPolicy.cut(from: 10, label: .walk, isRepeatInCluster: false) == 0)
        #expect(WhoopCutPolicy.share(label: .dismissed, isRepeatInCluster: true) == 0)
    }
}
