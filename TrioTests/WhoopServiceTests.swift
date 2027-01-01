import CoreData
import Foundation
import LoopKit
import MockKit
import MockKitUI
import Swinject
import Testing

@testable import Trio

@Suite("WHOOP heart rate rules") struct WhoopRuleTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// Feeds one beat every 10 seconds and returns how many times the question came up.
    private func feed(_ effort: inout WhoopEffort, bpm: Int, minutes: Int, from: Date) -> (asked: Int, end: Date) {
        var asked = 0
        for i in 0 ..< minutes * 6 where effort.add(bpm: bpm, at: from.addingTimeInterval(Double(i) * 10)) {
            asked += 1
        }
        return (asked, from.addingTimeInterval(Double(minutes) * 60))
    }

    @Test("Reads one-byte and two-byte heart rate") func testHeartRateFormats() {
        #expect(HeartRateReading(Data([0x00, 72]))?.bpm == 72)
        #expect(HeartRateReading(Data([0x01, 0x2C, 0x00]))?.bpm == 44)
    }

    @Test("Reads beat timing, also after the energy field") func testBeatTiming() {
        #expect(HeartRateReading(Data([0x10, 60, 0x00, 0x04, 0x00, 0x02]))?.beatSeconds == [1.0, 0.5])
        #expect(HeartRateReading(Data([0x18, 60, 0xFF, 0xFF, 0x00, 0x04]))?.beatSeconds == [1.0])
        #expect(HeartRateReading(Data([0x00, 60]))?.beatSeconds.isEmpty == true)
    }

    @Test("Rejects bad messages", arguments: [
        [], [0x00], [0x01, 72], [0x00, 0], [0x00, 10], [0x01, 0xFF, 0xFF], [0x04, 72]
    ] as [[UInt8]]) func testBadMessages(bytes: [UInt8]) {
        #expect(HeartRateReading(Data(bytes)) == nil)
    }

    @Test("Ten high minutes ask once, and again only after ten low minutes") func testAskOnce() {
        var effort = WhoopEffort()
        var step = feed(&effort, bpm: 150, minutes: 10, from: start)
        #expect(step.asked == 0)
        step = feed(&effort, bpm: 150, minutes: 30, from: step.end)
        #expect(step.asked == 1)
        step = feed(&effort, bpm: 80, minutes: 5, from: step.end)
        step = feed(&effort, bpm: 150, minutes: 15, from: step.end)
        #expect(step.asked == 0, "A short rest is the same workout")
        step = feed(&effort, bpm: 80, minutes: 12, from: step.end)
        step = feed(&effort, bpm: 150, minutes: 12, from: step.end)
        #expect(step.asked == 1)
    }

    @Test("A gap in the data does not count as high minutes") func testGapResets() {
        var effort = WhoopEffort()
        let first = feed(&effort, bpm: 150, minutes: 8, from: start)
        let second = feed(&effort, bpm: 150, minutes: 8, from: first.end.addingTimeInterval(600))
        #expect(first.asked + second.asked == 0)
    }

    @Test("Load weights minutes by heart rate zone", arguments: [
        (99, 0), (100, 1), (120, 2), (140, 3), (160, 4), (180, 5), (210, 5)
    ]) func testZones(bpm: Int, weight: Int) {
        #expect(WhoopScore.loadPerMinute(bpm: Double(bpm), maxHeartRate: 200) == weight)
    }

    @Test("HRV follows the RMSSD formula and needs enough beats") func testHRV() throws {
        #expect(WhoopScore.rmssd([1.0, 0.9]) == nil)
        let beats = (0 ..< 100).map { $0.isMultiple(of: 2) ? 1.0 : 0.95 }
        let hrv = try #require(WhoopScore.rmssd(beats))
        #expect(abs(hrv - 50) < 0.001)
        #expect(WhoopScore.rmssd(beats + [3.0])! - hrv < 0.001, "A missed beat is dropped")
    }

    @Test("The log keeps every line and skips loops without heart rate") func testLog() throws {
        #expect(WhoopLog.line(date: start, bpms: [], load: 0, hrv: nil, answer: nil) == nil)
        let log = WhoopLog(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).csv"))
        defer { try? FileManager.default.removeItem(at: log.url) }
        for answer in ["Cardio", nil] {
            try log.append(#require(WhoopLog.line(date: start, bpms: [100, 121], load: 7, hrv: 41.6, answer: answer)))
        }
        let lines = try String(contentsOf: log.url, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 3)
        #expect(lines[1].hasSuffix(",111,7,42,Cardio"))
        #expect(lines[2].hasSuffix(",111,7,42,"))
    }

    @Test("Data is stale after two minutes") func testStale() {
        #expect(WhoopService.isStale(lastBeat: nil, now: start))
        #expect(!WhoopService.isStale(lastBeat: start, now: start.addingTimeInterval(119)))
        #expect(WhoopService.isStale(lastBeat: start, now: start.addingTimeInterval(121)))
    }

    @Test("The algorithm gets 100 unless a cut was confirmed safe just now") func testScaleDefaults() throws {
        let name = "whoop.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        #expect(WhoopInsulinScale.current(defaults) == 100)

        // Stored but never confirmed: insulin is untouched.
        let scale = WhoopInsulinScale(percent: 80, workoutEnd: start, reason: "test")
        defaults.set(try JSONEncoder().encode(scale), forKey: WhoopInsulinScale.key)
        #expect(WhoopInsulinScale.current(defaults, now: start) == 100)

        // Confirmed: it applies, and still fades out on time.
        defaults.set(start, forKey: WhoopInsulinScale.confirmedKey)
        #expect(WhoopInsulinScale.current(defaults, now: start) == 80)
        #expect(WhoopInsulinScale.current(defaults, now: start.addingTimeInterval(7 * 3600)) == 100)

        // A confirmation that has gone stale, or one dated in the future, counts for nothing.
        #expect(WhoopInsulinScale.current(defaults, now: start.addingTimeInterval(WhoopInsulinScale.confirmedWithin)) == 100)
        defaults.set(start.addingTimeInterval(3600), forKey: WhoopInsulinScale.confirmedKey)
        #expect(WhoopInsulinScale.current(defaults, now: start) == 100)

        // Something impossible is clamped, never trusted as written.
        defaults.set(start, forKey: WhoopInsulinScale.confirmedKey)
        defaults.set(
            try JSONEncoder().encode(WhoopInsulinScale(percent: 10, workoutEnd: start, reason: "x")),
            forKey: WhoopInsulinScale.key
        )
        #expect(WhoopInsulinScale.current(defaults, now: start) == WhoopInsulinScale.lowest)
    }

    @Test("A workout that stayed in range needs no cut") func testNeededCutNoLow() {
        let doses = (0 ..< 72).map { (date: start.addingTimeInterval(Double($0) * 300), units: 0.075) }
        let glucose = (0 ..< 72).map { (date: start.addingTimeInterval(Double($0) * 300), value: 120.0) }
        #expect(WhoopLearner.neededCut(glucose: glucose, doses: doses, sensitivity: 50) == 0)
    }

    @Test("A workout that went low needs the cut that would have held 80") func testNeededCut() throws {
        // Half a unit an hour for three hours, then a reading of 60 at the end.
        let doses = (0 ..< 36).map { (date: start.addingTimeInterval(Double($0) * 300), units: 0.0417) }
        let low = start.addingTimeInterval(3 * 3600)
        let glucose = [(date: low, value: 60.0)]
        let needed = try #require(WhoopLearner.neededCut(glucose: glucose, doses: doses, sensitivity: 50))
        // It must ask for something, and never more than the ceiling.
        #expect(needed > 0)
        #expect(needed <= Double(WhoopLearner.maxCut) / 100)
        // No insulin at all means there is nothing to learn from.
        #expect(WhoopLearner.neededCut(glucose: glucose, doses: [], sensitivity: 50) == nil)
        #expect(WhoopLearner.neededCut(glucose: glucose, doses: doses, sensitivity: 0) == nil)
    }

    @Test("The insulin curve is a share of a unit that only grows") func testInsulinCurve() {
        #expect(WhoopInsulinCurve.acted(afterMinutes: 0) == 0)
        #expect(WhoopInsulinCurve.acted(afterMinutes: -5) == 0)
        let hour = WhoopInsulinCurve.acted(afterMinutes: 60)
        let threeHours = WhoopInsulinCurve.acted(afterMinutes: 180)
        let whole = WhoopInsulinCurve.acted(afterMinutes: 900)
        #expect(hour > 0 && hour < threeHours && threeHours < whole)
        #expect(abs(whole - 1) < 0.01, "a whole unit acts by the end of its duration")

        // Against the same curve used to choose the policy on real history.
        for (minutes, expected) in [
            (30.0, 0.0640),
            (60.0, 0.1992),
            (75.0, 0.2755),
            (180.0, 0.7192),
            (300.0, 0.9331),
            (600.0, 1.0)
        ]
        {
            #expect(
                abs(WhoopInsulinCurve.acted(afterMinutes: minutes) - expected) < 0.002,
                "\(minutes) minutes"
            )
        }
    }

    @Test("The cut follows recent workouts and cannot run to a limit") func testLearner() {
        var learner = WhoopLearner()
        #expect(learner.cut == 10)

        // Twenty workouts that needed nothing pull the cut down, not up.
        for i in 0 ..< 20 { learner.learn(from: start.addingTimeInterval(Double(i) * 86400), needed: 0) }
        #expect(learner.cut == 0)

        // A run of hard workouts raises it again, and the ceiling holds.
        for i in 20 ..< 60 { learner.learn(from: start.addingTimeInterval(Double(i) * 86400), needed: 0.45) }
        #expect(learner.cut == WhoopLearner.maxCut)

        // Only the last 40 count, so it comes back down as the old ones fall away.
        for i in 60 ..< 100 { learner.learn(from: start.addingTimeInterval(Double(i) * 86400), needed: 0) }
        #expect(learner.cut == 0)
        #expect(learner.estimates.count == WhoopLearner.remembered)
        #expect(learner.lessons.count == 50)
    }

    @Test("A mix of workouts settles between the extremes") func testLearnerSettles() {
        var learner = WhoopLearner()
        // Six in ten need nothing, four in ten need 20%.
        for i in 0 ..< 40 {
            learner.learn(from: start.addingTimeInterval(Double(i) * 86400), needed: i % 10 < 6 ? 0 : 0.20)
        }
        #expect(learner.cut > 0 && learner.cut < WhoopLearner.maxCut)
    }

    @Test("The screen says when a setting would make the cut pointless") func testAlgorithmLock() {
        var p = Preferences()
        // Trio's default dynamic ISF curve: a cut would raise insulin, so WHOOP stands back.
        p.useNewFormula = true
        p.sigmoid = false
        #expect(!WhoopInsulinScale.allowed(mock: true, uploading: false, preferences: p))
        // The two settings where a cut does lower insulin.
        p.sigmoid = true
        #expect(WhoopInsulinScale.allowed(mock: true, uploading: false, preferences: p))
        p.useNewFormula = false
        p.sigmoid = false
        #expect(WhoopInsulinScale.allowed(mock: true, uploading: false, preferences: p))
        // The pump and upload locks are separate, and still bite.
        #expect(!WhoopInsulinScale.allowed(mock: false, uploading: false, preferences: p))
        #expect(!WhoopInsulinScale.allowed(mock: true, uploading: true, preferences: p))
    }

    @Test("An app update keeps what the cut has learned") func testLearnerUpgrade() throws {
        // What the previous version stored: a cut and lessons, with no estimates.
        let old = """
        {"cut":18,"agreeing":1,"lastDirection":1,"lessons":[
          {"date":0,"cutBefore":16,"cutAfter":18,"reason":"Low of 64 after this workout."}]}
        """
        let restored = try JSONDecoder().decode(WhoopLearner.self, from: Data(old.utf8))
        #expect(restored.cut == 18, "the learned cut survives the update")
        #expect(restored.estimates == [18], "and carries into the new way of counting")
        #expect(restored.lessons.count == 1)

        // Nothing stored at all still starts where it should.
        let empty = try JSONDecoder().decode(WhoopLearner.self, from: Data("{}".utf8))
        #expect(empty.cut == WhoopLearner.startingCut && empty.estimates.isEmpty)

        // And a round trip of the current shape keeps everything.
        var now = WhoopLearner()
        now.learn(from: start, needed: 0.20)
        let back = try JSONDecoder().decode(WhoopLearner.self, from: JSONEncoder().encode(now))
        #expect(back == now)
    }

    @Test("Undo puts back the cut and the workouts behind it") func testLearnerUndo() throws {
        var learner = WhoopLearner()
        learner.learn(from: start, needed: 0)
        let before = learner.cut
        let estimatesBefore = learner.estimates
        learner.learn(from: start.addingTimeInterval(86400), needed: 0.30)
        learner.undo(try #require(learner.lessons.first))
        #expect(learner.cut == before)
        #expect(learner.estimates == estimatesBefore)
        #expect(learner.lessons.count == 1)
    }

    @Test("Insulin stays locked without a fake pump, or with Nightscout upload on") func testLock() {
        #expect(WhoopGymTarget.lock(hasSimulatedPump: true, uploadsToNightscout: false) == nil)
        #expect(WhoopGymTarget.lock(hasSimulatedPump: false, uploadsToNightscout: false) != nil)
        #expect(WhoopGymTarget.lock(hasSimulatedPump: true, uploadsToNightscout: true) != nil)
    }

    @Test("A running Gym target is blocked at enactment once the pump or upload changes") func testGymEnactmentBlockReason() {
        // Nothing running: ordinary Trio loops must be untouched.
        #expect(WhoopGymTarget.enactmentBlockReason(
            gymRunning: false,
            hasSimulatedPump: false,
            uploadsToNightscout: true
        ) == nil)
        // Running on the simulator with upload off: the only state that may enact.
        #expect(WhoopGymTarget.enactmentBlockReason(
            gymRunning: true,
            hasSimulatedPump: true,
            uploadsToNightscout: false
        ) == nil)
        // A real pump appeared while the target was running.
        #expect(WhoopGymTarget.enactmentBlockReason(
            gymRunning: true,
            hasSimulatedPump: false,
            uploadsToNightscout: false
        ) != nil)
        // Upload switched on while the target was running: the gap this test was added for.
        #expect(WhoopGymTarget.enactmentBlockReason(
            gymRunning: true,
            hasSimulatedPump: true,
            uploadsToNightscout: true
        ) != nil)
        // The reason must name the cause, because it reaches the loop warning and the receipt.
        let reason = WhoopGymTarget.enactmentBlockReason(
            gymRunning: true,
            hasSimulatedPump: true,
            uploadsToNightscout: true
        )
        #expect(reason?.contains("blocked before enactment") == true)
        #expect(reason?.contains("Nightscout") == true)
    }

    @Test("Lifting or Neither undoes only the Gym this question started") func testUndo() {
        let later = start.addingTimeInterval(5)
        #expect(WhoopService.undoesGym(answer: .lifting, asked: start, gymStart: later))
        #expect(WhoopService.undoesGym(answer: .neither, asked: start, gymStart: later))
        #expect(!WhoopService.undoesGym(answer: .cardio, asked: start, gymStart: later))
        #expect(!WhoopService.undoesGym(answer: .lifting, asked: later, gymStart: start))
    }

    @Test("Fresh high heart rate or a cardio answer may start a target") func testCardioOnly() {
        #expect(WhoopService.mayStartGym(answer: .cardio, stale: false, lock: nil))
        #expect(WhoopService.mayStartGym(answer: nil, stale: false, lock: nil))
        #expect(!WhoopService.mayStartGym(answer: nil, stale: true, lock: nil))
        #expect(!WhoopService.mayStartGym(answer: nil, stale: false, lock: "locked"))
        #expect(!WhoopService.mayStartGym(answer: .lifting, stale: false, lock: nil))
        #expect(!WhoopService.mayStartGym(answer: .neither, stale: false, lock: nil))
        #expect(!WhoopService.mayStartGym(answer: .cardio, stale: true, lock: nil))
        #expect(!WhoopService.mayStartGym(answer: .cardio, stale: false, lock: "locked"))
    }
}

@Suite("WHOOP Gym target", .serialized) struct WhoopGymTargetTests {
    let coreDataStack: CoreDataStack
    let testContext: NSManagedObjectContext
    let resolver: Resolver
    let gym: WhoopGymTarget

    init() async throws {
        let stack = try await CoreDataStack.createForTests()
        let context = stack.newTaskContext()
        coreDataStack = stack
        testContext = context
        resolver = Assembler([
            StorageAssembly(),
            ServiceAssembly(),
            APSAssembly(),
            NetworkAssembly(),
            UIAssembly(),
            SecurityAssembly(),
            TestAssembly(testContext: context)
        ]).resolver
        gym = WhoopGymTarget(resolver: resolver, contextProvider: { context })
    }

    private func addTarget(name: String, startedMinutesAgo: Double, duration: Int) async {
        await testContext.perform {
            let row = TempTargetStored(context: self.testContext)
            row.id = UUID()
            row.name = name
            row.enabled = true
            row.date = Date().addingTimeInterval(-startedMinutesAgo * 60)
            row.duration = NSDecimalNumber(value: duration)
            row.target = 140
            row.isPreset = true
            try? self.testContext.save()
        }
    }

    private func enabledNames() async throws -> [String] {
        try await testContext.perform {
            try self.testContext.fetch(TempTargetStored.fetchRequest() as NSFetchRequest<TempTargetStored>)
                .filter(\.enabled).compactMap(\.name)
        }
    }

    @Test("Starts 130 for 240 minutes and cancels it") func testStartAndCancel() async throws {
        try await gym.start(authorized: { true })
        let running = try #require(try await gym.running())
        #expect(running.isWhoopGym)
        #expect(running.target == 130)
        #expect(abs(running.end.timeIntervalSinceNow - 240 * 60) < 10)

        try await gym.cancel()
        #expect(try await gym.running() == nil)

        let storage = resolver.resolve(TempTargetsStorage.self)!
        #expect(try await storage.getTempTargetsNotYetUploadedToNightscout().isEmpty)
        #expect(try await storage.getTempTargetRunsNotYetUploadedToNightscout().isEmpty)
    }

    @Test("Never starts over, or cancels, a target the user set") func testOtherTargetSurvives() async throws {
        await addTarget(name: "Gym", startedMinutesAgo: 5, duration: 60)

        await #expect(throws: WhoopGymTarget.Failure.otherTargetRunning("Gym")) { try await gym.start(authorized: { true }) }
        await #expect(throws: WhoopGymTarget.Failure.notRunning) { try await gym.cancel() }
        #expect(try await enabledNames() == ["Gym"])
    }

    @Test("An expired target does not block a new one") func testExpiredTarget() async throws {
        await addTarget(name: "Old", startedMinutesAgo: 90, duration: 60)
        #expect(try await gym.running() == nil)
        try await gym.start(authorized: { true })
        #expect(try await gym.running()?.isWhoopGym == true)
    }

    @Test("Starting twice keeps the first one") func testStartTwice() async throws {
        try await gym.start(authorized: { true })
        await #expect(throws: WhoopGymTarget.Failure.otherTargetRunning(WhoopGymTarget.name)) {
            try await gym.start(authorized: { true }) }
    }

    @Test("WHOOP Gym target and cancellation persist across relaunched contexts") func testGymTargetAndCancelPersistAcrossRelaunch(
    ) async throws {
        try await gym.start(authorized: { true })
        let saved = try #require(try await gym.running())

        let relaunched = WhoopGymTarget(resolver: resolver, contextProvider: { self.coreDataStack.newTaskContext() })
        let restored = try #require(try await relaunched.running())
        #expect(restored.name == saved.name)
        #expect(restored.target == saved.target)
        #expect(abs(restored.end.timeIntervalSince(saved.end)) < 1)

        try await relaunched.cancel()
        let afterCancel = WhoopGymTarget(resolver: resolver, contextProvider: { self.coreDataStack.newTaskContext() })
        #expect(try await afterCancel.running() == nil)
        let storage = resolver.resolve(TempTargetsStorage.self)!
        #expect(try await storage.getTempTargetsNotYetUploadedToNightscout().isEmpty)
        #expect(try await storage.getTempTargetRunsNotYetUploadedToNightscout().isEmpty)
    }

    @Test("Mid-start lock leaves no orphaned WHOOP Gym row in Core Data") func testMidStartLockLeavesNoOrphanTarget() async throws {
        var checks = 0
        await #expect(throws: WhoopGymTarget.Failure.locked) {
            try await gym.start(authorized: {
                checks += 1
                return checks == 1
            })
        }
        #expect(try await gym.running() == nil)
        let remaining = try await testContext.perform {
            let req = TempTargetStored.fetchRequest() as NSFetchRequest<TempTargetStored>
            req.predicate = NSPredicate(format: "name == %@", WhoopGymTarget.name)
            return try self.testContext.fetch(req).count
        }
        #expect(remaining == 0)
    }

    @Test(
        "settings/temptargets.json disk round trip persists active and cancelled targets"
    ) func testTempTargetsDiskRoundTripAndCancellation() async throws {
        let fileStorage = BaseFileStorage()
        let original = fileStorage.retrieve(OpenAPS.Settings.tempTargets, as: [TempTarget].self)
        defer {
            if let original {
                fileStorage.save(original, as: OpenAPS.Settings.tempTargets)
            } else {
                fileStorage.remove(OpenAPS.Settings.tempTargets)
            }
        }
        fileStorage.remove(OpenAPS.Settings.tempTargets)

        let now = Date()
        let gymTarget = TempTarget(
            name: WhoopGymTarget.name,
            createdAt: now,
            targetTop: WhoopGymTarget.target,
            targetBottom: WhoopGymTarget.target,
            duration: WhoopGymTarget.minutes,
            enteredBy: TempTarget.local,
            reason: TempTarget.custom,
            isPreset: false,
            enabled: true,
            halfBasalTarget: nil
        )
        let storage = resolver.resolve(TempTargetsStorage.self)!
        storage.saveTempTargetsToStorage([gymTarget])

        // Wait briefly for BaseTempTargetsStorage's serial processQueue write.
        var savedTargets: [TempTarget]?
        for _ in 0 ..< 40 {
            savedTargets = fileStorage.retrieve(OpenAPS.Settings.tempTargets, as: [TempTarget].self)
            if savedTargets?.first?.name == WhoopGymTarget.name { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let freshRead = try #require(savedTargets)
        #expect(freshRead.first?.name == WhoopGymTarget.name)
        #expect(freshRead.first?.targetTop == 130)
        #expect(freshRead.first?.duration == 240)
        #expect(storage.current()?.name == WhoopGymTarget.name)

        // Persist a cancellation entry (duration 0 at newer timestamp) and verify current() clears.
        let cancelled = TempTarget(
            name: nil,
            createdAt: now.addingTimeInterval(60),
            targetTop: 100,
            targetBottom: 100,
            duration: 0,
            enteredBy: TempTarget.local,
            reason: TempTarget.custom,
            isPreset: false,
            enabled: false,
            halfBasalTarget: nil
        )
        storage.saveTempTargetsToStorage([cancelled])
        for _ in 0 ..< 40 {
            if storage.current() == nil, storage.recent().last?.duration == 0 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(storage.current() == nil)
        #expect(storage.recent().count == 2)
    }

    @Test("BolusEnactmentResult distinguishes enacted, failed, and uncertain delivery") func testBolusEnactmentResultOutcomes() {
        let enacted = BolusEnactmentResult.enacted(message: "ok")
        #expect(enacted.isSuccess)
        let failed = BolusEnactmentResult.failure(message: "denied", error: PumpManagerError.configuration(nil))
        #expect(!failed.isSuccess)
        let directUncertain = BolusEnactmentResult.failure(message: "timeout", error: PumpManagerError.uncertainDelivery)
        if case .uncertainDelivery = directUncertain { #expect(!directUncertain.isSuccess) }
        else { Issue.record("Expected uncertainDelivery") }
        let wrappedUncertain = BolusEnactmentResult.failure(
            message: "wrapped timeout",
            error: APSError.pumpError(PumpManagerError.uncertainDelivery)
        )
        if case .uncertainDelivery = wrappedUncertain { #expect(!wrappedUncertain.isSuccess) }
        else { Issue.record("Expected wrapped uncertainDelivery") }
    }
}

/// Runs the real service against a fake pump with uploads off, so the switch is the only thing that can lock insulin.
@Suite("WHOOP master switch", .serialized) @MainActor final class WhoopMasterSwitchTests {
    let coreDataStack: CoreDataStack
    let resolver: Resolver
    let gym: WhoopGymTarget
    let defaults: UserDefaults
    private let suite = "whoop.switch.\(UUID().uuidString)"
    private let pumpStateURL: URL

    init() async throws {
        coreDataStack = try await CoreDataStack.createForTests()
        let context = coreDataStack.newTaskContext()
        let container = Container(defaultObjectScope: .container)
        let assemblies: [Assembly] = [
            StorageAssembly(),
            ServiceAssembly(),
            APSAssembly(),
            NetworkAssembly(),
            UIAssembly(),
            SecurityAssembly(),
            TestAssembly(testContext: context)
        ]
        _ = Assembler(assemblies, container: container)
        let files = InMemoryFileStorage()
        container.register(FileStorage.self) { _ in files }
        container.register(TrioAlertManager.self) { _ in SpyAlertManager() }
        // Own state file, so no other test container or the app itself loads this pump.
        let pumpStateKey = "PumpManagerState-\(UUID().uuidString)"
        pumpStateURL = PersistedProperty<LoopKit.PumpManager.RawValue>(key: pumpStateKey).storageURL
        container.register(DeviceDataManager.self) { r in BaseDeviceDataManager(resolver: r, pumpStateKey: pumpStateKey) }
        resolver = container.synchronize()
        gym = WhoopGymTarget(resolver: resolver, contextProvider: { context })
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(UUID().uuidString, forKey: "whoop.deviceID")

        let state = MockPumpManagerState(deliverableIncrements: .omnipod, insulinType: .lyumjev)
        var devices = try #require(resolver.resolve(DeviceDataManager.self))
        devices.pumpManager = try #require(MockPumpManager(rawState: ["state": state.rawValue]))
    }

    deinit {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: pumpStateURL)
    }

    /// Unlocked to begin with, or the tests below would pass because of the pump rather than the switch.
    private func makeUnlockedService() throws -> WhoopService {
        let service = WhoopService(resolver: resolver, defaults: defaults, gym: gym)
        try #require(service.insulinLock == nil)
        return service
    }

    /// Writes the setting directly, because the property's own setter also cleans up and would hide a missing lock.
    private func switchOff() { defaults.set(false, forKey: WhoopInsulinScale.enabledKey) }

    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        for _ in 0 ..< 200 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        Issue.record("Timed out")
    }

    @Test("With the switch off, startGym sets no temp target") func testStartGymBlocked() async throws {
        let service = try makeUnlockedService()
        service.applyBluetoothAvailability(.poweredOn)
        service.handleConnected()
        service.handleHeartRateUpdates(.enabled)
        service.handleReading(HeartRateReading(bpm: 135))
        try #require(service.connectivity(at: Date()).isFresh)
        switchOff()

        service.answer(.cardio)
        try await waitUntil { !service.isBusy }

        #expect(try await gym.running() == nil)
        #expect(service.deliveryAudit.entries.last?.stage == .blocked)
        #expect(service.note == "WHOOP is off, so insulin is unchanged.")
    }

    @Test("With the switch off, startEarlyGym sets no temp target") func testStartEarlyGymBlocked() async throws {
        let service = try makeUnlockedService()
        switchOff()

        service.startEarlyGym()
        try await waitUntil { !service.isBusy }

        #expect(try await gym.running() == nil)
        #expect(service.deliveryAudit.entries.last?.stage == .blocked)
        #expect(service.note == "WHOOP is off, so insulin is unchanged.")
    }

    @Test(
        "A WHOOP Gym target still running when the switch is off is cancelled on the next refresh"
    ) func testRefreshCancelsRunningGym() async throws {
        let service = try makeUnlockedService()
        try await gym.start(authorized: { true })
        try #require(try await gym.running()?.isWhoopGym == true)
        switchOff()

        service.refresh()
        try await waitUntil { try await gym.running() == nil }
        try await waitUntil { service.deliveryAudit.entries.last?.action == "gym_cancel" }

        #expect(service.running == nil)
        #expect(service.note == "WHOOP is off, so insulin is unchanged. WHOOP Gym was cancelled.")
    }

    @Test("With the switch off, confirmSafety discards a stored scale") func testStoredScaleDiscarded() throws {
        let scale = WhoopInsulinScale(percent: 20, workoutEnd: Date(), reason: "Test")
        defaults.set(try JSONEncoder().encode(scale), forKey: WhoopInsulinScale.key)
        let service = try makeUnlockedService()
        service.refresh()
        try #require(service.scale == scale)
        try #require(defaults.object(forKey: WhoopInsulinScale.confirmedKey) != nil)
        switchOff()

        service.refresh()

        #expect(service.scale == nil)
        #expect(defaults.data(forKey: WhoopInsulinScale.key) == nil)
        #expect(defaults.object(forKey: WhoopInsulinScale.confirmedKey) == nil)
    }
}

@Suite("B1 meal conversion-off parity", .serialized) struct MealConversionOffParityTests {
    let coreDataStack: CoreDataStack
    let testContext: NSManagedObjectContext
    let resolver: Resolver
    let carbsStorage: CarbsStorage

    init() async throws {
        let stack = try await CoreDataStack.createForTests()
        let context = stack.newTaskContext()
        coreDataStack = stack
        testContext = context
        resolver = Assembler([
            StorageAssembly(),
            ServiceAssembly(),
            APSAssembly(),
            NetworkAssembly(),
            UIAssembly(),
            SecurityAssembly(),
            TestAssembly(testContext: context)
        ]).resolver
        carbsStorage = resolver.resolve(CarbsStorage.self)!
    }

    private func allCarbRows() async throws -> [CarbEntryStored] {
        try await testContext.perform {
            try self.testContext.fetch(CarbEntryStored.fetchRequest() as NSFetchRequest<CarbEntryStored>)
        }
    }

    @Test("BaseCarbsStorage generates delayed FPU rows when fat/protein > 0 even if useFPUconversion is false") func testStorageIgnoresConversionOffFlagAndGatedDraftMatchesManual(
    ) async throws {
        let settings = resolver.resolve(SettingsManager.self)!
        settings.settings.useFPUconversion = false
        let now = Date()

        // Manual entry with conversion off only passes carbs (fat=0, protein=0, fpuID=nil).
        let manual = CarbsEntry(
            id: UUID().uuidString, createdAt: now, actualDate: now,
            carbs: 20, fat: 0, protein: 0, note: "Manual",
            enteredBy: CarbsEntry.local, isFPU: false, fpuID: nil
        )
        try await carbsStorage.storeCarbs([manual], areFetchedFromRemote: false)
        let afterManual = try await allCarbRows()
        #expect(afterManual.count == 1)
        #expect(afterManual.filter(\.isFPU).isEmpty)

        // Passing scanned fat/protein directly to storeCarbs while conversion is OFF reproduces the FPU-generation risk.
        let unsafeScanned = CarbsEntry(
            id: UUID().uuidString, createdAt: now.addingTimeInterval(60), actualDate: now.addingTimeInterval(60),
            carbs: 20, fat: 20, protein: 15, note: "Unsafe scan",
            enteredBy: CarbsEntry.local, isFPU: false, fpuID: UUID().uuidString
        )
        try await carbsStorage.storeCarbs([unsafeScanned], areFetchedFromRemote: false)
        let afterUnsafe = try await allCarbRows()
        let fpuCountAfterUnsafe = afterUnsafe.filter(\.isFPU).count
        #expect(fpuCountAfterUnsafe > 0, "Confirms CarbsStorage generates FPU rows regardless of useFPUconversion")

        // When B1 gates fat/protein to zero while useFPUconversion is false, stored rows match manual entry with zero new FPU rows.
        let safeScanned = CarbsEntry(
            id: UUID().uuidString, createdAt: now.addingTimeInterval(120), actualDate: now.addingTimeInterval(120),
            carbs: 20, fat: settings.settings.useFPUconversion ? 20 : 0,
            protein: settings.settings.useFPUconversion ? 15 : 0,
            note: "Safe scan", enteredBy: CarbsEntry.local, isFPU: false,
            fpuID: settings.settings.useFPUconversion ? UUID().uuidString : nil
        )
        try await carbsStorage.storeCarbs([safeScanned], areFetchedFromRemote: false)
        let afterSafe = try await allCarbRows()
        #expect(afterSafe.filter(\.isFPU).count == fpuCountAfterUnsafe)
        let safeRoot = try #require(afterSafe.first { $0.note == "Safe scan" })
        #expect(safeRoot.carbs == 20)
        #expect(safeRoot.fat == 0)
        #expect(safeRoot.protein == 0)
        #expect(safeRoot.fpuID == nil)
        #expect(safeRoot.isFPU == false)
    }
}

@Suite("WHOOP connectivity and diagnostics") struct WhoopConnectivityTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func staleOrBPMOnlyPacketsCannotShowOldHRV() throws {
        let env = try makeService()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }
        let service = env.service
        service.applyBluetoothAvailability(.poweredOn, at: start)
        service.handleConnected(at: start)
        service.handleHeartRateUpdates(.enabled, at: start)
        let sample = HeartRateReading(bpm: 75, beatSeconds: Array(repeating: 0.8, count: 65))
        service.handleReading(sample, at: start)
        #expect(service.hrv != nil)
        service.handleReading(HeartRateReading(bpm: 75), at: start.addingTimeInterval(1))
        #expect(service.hrv == nil)
        #expect(!service.sendsBeatTiming)
        service.handleReading(sample, at: start.addingTimeInterval(2))
        #expect(service.hrv != nil)
        service.syncFreshness(at: start.addingTimeInterval(123))
        #expect(service.hrv == nil)
        #expect(!service.sendsBeatTiming)
    }

    private func makeService(paired: Bool = true) throws -> (service: WhoopService, defaults: UserDefaults, suite: String) {
        let suite = "whoop.connectivity.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        if paired {
            defaults.set(UUID().uuidString, forKey: "whoop.deviceID")
            defaults.set("WHOOP 5.0", forKey: "whoop.deviceName")
        }
        let resolver = Assembler([]).resolver
        return (WhoopService(resolver: resolver, defaults: defaults), defaults, suite)
    }

    @Test("A fresh reading between Home 30-second clock refreshes stays live") func testFreshReadingBetweenHomeRefreshes() {
        let homeClock = start
        let freshBeat = start.addingTimeInterval(25)

        #expect(!WhoopService.isStale(lastBeat: freshBeat, now: homeClock))
        #expect(WhoopService.isStale(lastBeat: start.addingTimeInterval(3600), now: homeClock))

        let snapshot = WhoopConnectivity.evaluate(
            bluetooth: .poweredOn,
            connection: .connected,
            heartRateUpdates: .enabled,
            heartRate: 78,
            lastValidReadingAt: freshBeat,
            isDemo: false,
            now: homeClock
        )
        #expect(snapshot.badge == .live(78))
        #expect(snapshot.badgeLabel == "WHOOP · ♥ 78")
        #expect(snapshot.liveHeartRate == 78)
        #expect(snapshot.isFresh)
        #expect(snapshot.troubleshooting == .none)
        #expect(snapshot.secondsSinceLastValidReading == 0)
    }

    @Test(
        "Connected strap with delayed readings shows HR delayed and clears when fresh readings resume"
    ) func testDelayedReadingsAndRecovery() throws {
        let env = try makeService()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }
        let service = env.service

        service.applyBluetoothAvailability(.poweredOn, at: start)
        service.handleConnected(at: start)
        service.handleHeartRateUpdates(.enabled, at: start)
        service.handleReading(HeartRateReading(bpm: 78), at: start)

        let stillFresh = service.connectivity(at: start.addingTimeInterval(119))
        #expect(stillFresh.badge == .live(78))
        #expect(stillFresh.troubleshooting == .none)

        let delayed = service.connectivity(at: start.addingTimeInterval(121))
        #expect(delayed.badge == .hrDelayed)
        #expect(delayed.badgeLabel == "WHOOP · HR delayed")
        #expect(delayed.liveHeartRate == nil)
        #expect(!delayed.isFresh)
        #expect(delayed.lastValidReadingAt == start)
        #expect(delayed.troubleshooting == .delayedReadings)

        // Fresh reading resumes -> warning clears automatically.
        let resumedAt = start.addingTimeInterval(130)
        service.handleReading(HeartRateReading(bpm: 82), at: resumedAt)
        let resumed = service.connectivity(at: resumedAt)
        #expect(resumed.badge == .live(82))
        #expect(resumed.badgeLabel == "WHOOP · ♥ 82")
        #expect(resumed.liveHeartRate == 82)
        #expect(resumed.troubleshooting == .none)
    }

    @Test(
        "Connected strap without active heart rate updates surfaces heartRateUpdatesUnavailable"
    ) func testHeartRateUpdatesUnavailable() {
        let missing = WhoopConnectivity.evaluate(
            bluetooth: .poweredOn,
            connection: .connected,
            heartRateUpdates: .serviceMissing,
            heartRate: nil,
            lastValidReadingAt: start,
            isDemo: false,
            now: start.addingTimeInterval(10)
        )
        #expect(missing.badge == .hrDelayed)
        #expect(missing.liveHeartRate == nil)
        #expect(missing.troubleshooting == .heartRateUpdatesUnavailable)
        #expect(missing.lastValidReadingAt == start)
    }

    @Test(
        "Actual Bluetooth loss retains last reading time without showing old HR as live, then auto-reconnects"
    ) func testDisconnectRetainsLastReadingAndReconnects() throws {
        let env = try makeService()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }
        let service = env.service

        service.applyBluetoothAvailability(.poweredOn, at: start)
        service.handleConnected(at: start)
        service.handleHeartRateUpdates(.enabled, at: start)
        service.handleReading(HeartRateReading(bpm: 78), at: start)

        // Disconnect 15s after a fresh reading.
        let lostAt = start.addingTimeInterval(15)
        service.handleDisconnected(errorDescription: "Connection timed out", willRetry: true, at: lostAt)

        #expect(service.strapConnection == .reconnecting)
        #expect(service.heartRateUpdates == .notConnected)
        #expect(service.heartRate == nil)
        #expect(service.lastValidReadingAt == start)
        #expect(service.isStale)
        #expect(service.lastReconnectResult?.message.contains("Connection timed out") == true)

        let lostSnapshot = service.connectivity(at: lostAt)
        #expect(lostSnapshot.badge == .reconnecting)
        #expect(lostSnapshot.badgeLabel == "WHOOP · Reconnecting")
        #expect(lostSnapshot.liveHeartRate == nil)
        #expect(!lostSnapshot.isFresh)
        #expect(lostSnapshot.lastValidReadingAt == start)
        #expect(lostSnapshot.troubleshooting == .lostConnection)

        // Simulated restart retains last reading time and latest reconnect result without showing old HR as live.
        let relaunched = WhoopService(resolver: Assembler([]).resolver, defaults: env.defaults)
        #expect(relaunched.lastValidReadingAt == start)
        #expect(relaunched.lastReconnectResult?.message.contains("Connection timed out") == true)
        #expect(relaunched.connectivity(at: lostAt).liveHeartRate == nil)
        #expect(relaunched.connectivity(at: lostAt).badge == .reconnecting)

        // Automatic reconnect restores live state and clears troubleshooting.
        let reconnectedAt = start.addingTimeInterval(40)
        service.handleConnected(at: reconnectedAt)
        #expect(service.lastReconnectResult?.message.contains("Reconnected automatically") == true)
        service.handleHeartRateUpdates(.enabled, at: reconnectedAt.addingTimeInterval(1))
        service.handleReading(HeartRateReading(bpm: 84), at: reconnectedAt.addingTimeInterval(2))

        let liveAgain = service.connectivity(at: reconnectedAt.addingTimeInterval(2))
        #expect(liveAgain.badge == .live(84))
        #expect(liveAgain.badgeLabel == "WHOOP · ♥ 84")
        #expect(liveAgain.liveHeartRate == 84)
        #expect(liveAgain.troubleshooting == .none)
    }

    @Test("Bluetooth off and unauthorized show clear badges and retain last reading time") func testBluetoothOffAndUnauthorized() throws {
        let env = try makeService()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }
        let service = env.service

        service.applyBluetoothAvailability(.poweredOn, at: start)
        service.handleConnected(at: start)
        service.handleHeartRateUpdates(.enabled, at: start)
        service.handleReading(HeartRateReading(bpm: 75), at: start)

        let offAt = start.addingTimeInterval(20)
        service.applyBluetoothAvailability(.poweredOff, at: offAt)
        let offSnapshot = service.connectivity(at: offAt)
        #expect(offSnapshot.badge == .bluetoothOff)
        #expect(offSnapshot.badgeLabel == "WHOOP · Bluetooth off")
        #expect(offSnapshot.liveHeartRate == nil)
        #expect(offSnapshot.lastValidReadingAt == start)
        #expect(offSnapshot.troubleshooting == .bluetoothOff)

        let deniedAt = start.addingTimeInterval(30)
        service.applyBluetoothAvailability(.unauthorized, at: deniedAt)
        let deniedSnapshot = service.connectivity(at: deniedAt)
        #expect(deniedSnapshot.badge == .bluetoothUnauthorized)
        #expect(deniedSnapshot.liveHeartRate == nil)
        #expect(deniedSnapshot.lastValidReadingAt == start)
        #expect(deniedSnapshot.troubleshooting == .bluetoothUnauthorized)
    }

    @Test(
        "App resume catches stale readings immediately and shares one timestamp across Home and details"
    ) func testAppResumeRefreshesFreshness() throws {
        let env = try makeService()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }
        let service = env.service

        service.applyBluetoothAvailability(.poweredOn, at: start)
        service.handleConnected(at: start)
        service.handleHeartRateUpdates(.enabled, at: start)
        service.handleReading(HeartRateReading(bpm: 76), at: start)
        #expect(!service.isStale)

        let resumedAt = start.addingTimeInterval(180)
        service.handleAppResume(at: resumedAt)
        #expect(service.isStale)
        #expect(service.lastBeat == start)
        #expect(service.lastValidReadingAt == start)
        #expect(service.connectivity(at: resumedAt).badge == .hrDelayed)
        #expect(service.connectivity(at: resumedAt).liveHeartRate == nil)
    }

    @Test("Elapsed description formats seconds, minutes, and hours cleanly") func testElapsedDescription() {
        #expect(WhoopConnectivity.elapsedDescription(nil) == "None yet")
        #expect(WhoopConnectivity.elapsedDescription(3) == "Just now")
        #expect(WhoopConnectivity.elapsedDescription(45) == "45s ago")
        #expect(WhoopConnectivity.elapsedDescription(125) == "2m 5s ago")
        #expect(WhoopConnectivity.elapsedDescription(3660) == "1h 1m ago")
    }

    @Test(
        "W3 session ledger persists across service restart without altering insulin state"
    ) func testSessionLedgerPersistenceAndNoDosing() throws {
        let env = try makeService()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }
        let service = env.service
        let workout = WhoopWorkoutRecord(
            whoopID: "sync-only-1",
            start: start,
            end: start.addingTimeInterval(2400),
            sport: "Running",
            strain: 11.2,
            updatedAt: start.addingTimeInterval(3600),
            firstSeenAt: start.addingTimeInterval(3600)
        )
        service.syncWorkouts([workout])
        #expect(service.scale == nil)
        #expect(service.running == nil)
        let localID = try #require(service.sessionLedger.sessions.first?.localID)
        service.correctSession(localID: localID, label: .lifting, at: start.addingTimeInterval(4000))

        let relaunched = WhoopService(resolver: Assembler([]).resolver, defaults: env.defaults)
        #expect(relaunched.sessionLedger.sessions.first?.resolvedLabel == .lifting)
        #expect(relaunched.sessionLedger.sessions.first?.whoopSport == "Running")
        #expect(relaunched.scale == nil)
    }

    @Test("W1 diagnostics record link gaps, reconnect latency, and beat-interval availability") func testW1DiagnosticsTransitions() throws {
        let env = try makeService()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }
        let service = env.service
        service.applyBluetoothAvailability(.poweredOn, at: start)
        service.handleConnected(at: start)
        service.handleHeartRateUpdates(.enabled, at: start)
        service.handleReading(HeartRateReading(bpm: 72), at: start.addingTimeInterval(4))
        #expect(service.diagnostics.latestReconnectLatencySeconds == 4)
        #expect(service.diagnostics.lastObservedBeatIntervals == false)

        service.handleDisconnected(errorDescription: "Dropped", willRetry: true, at: start.addingTimeInterval(10))
        #expect(service.diagnostics.gapCount == 1)
        service.handleConnected(at: start.addingTimeInterval(20))
        service.handleReading(HeartRateReading(bpm: 76, beatSeconds: [0.8, 0.82]), at: start.addingTimeInterval(22))
        #expect(service.diagnostics.latestReconnectLatencySeconds == 2)
        #expect(service.diagnostics.lastObservedBeatIntervals == true)
    }

    @Test(
        "Passive workout detection records into W3 ledger even when insulin is locked"
    ) func testPassiveDetectionWithoutPumpSimulator() throws {
        let env = try makeService()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }
        let service = env.service
        #expect(service.insulinLock != nil)
        service.applyBluetoothAvailability(.poweredOn, at: start)
        service.handleConnected(at: start)
        service.handleHeartRateUpdates(.enabled, at: start)
        // Feed 12 busy minutes (135 bpm), then 11 quiet minutes (75 bpm).
        for minute in 0 ..< 24 {
            let bpm = minute < 12 ? 135 : 75
            let base = start.addingTimeInterval(Double(minute * 60))
            service.handleReading(HeartRateReading(bpm: bpm), at: base)
            service.handleReading(HeartRateReading(bpm: bpm), at: base.addingTimeInterval(30))
        }
        #expect(service.sessionLedger.sessions.count == 1)
        #expect(service.scale == nil)
    }

    @Test(
        "A 65-second hiccup preserves a qualified session so expiry can finish it cleanly"
    ) func testBriefHiccupPreservesQualifiedSession() throws {
        let env = try makeService()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }
        let service = env.service
        service.applyBluetoothAvailability(.poweredOn, at: start)
        service.handleConnected(at: start)
        service.handleHeartRateUpdates(.enabled, at: start)
        // Feed 12 busy minutes (135 bpm) to qualify the session.
        for minute in 0 ..< 12 {
            let base = start.addingTimeInterval(Double(minute * 60))
            service.handleReading(HeartRateReading(bpm: 135), at: base)
            service.handleReading(HeartRateReading(bpm: 135), at: base.addingTimeInterval(30))
        }
        // Trigger a 65-second gap — must NOT drop the qualified session.
        let afterGap = start.addingTimeInterval(12 * 60 + 35)
        service.handleReading(HeartRateReading(bpm: 80), at: afterGap)
        // After 10 quiet minutes from lastBusy, refresh expires the qualified session into W3 ledger.
        service.refresh(at: afterGap.addingTimeInterval(12 * 60))
        #expect(service.sessionLedger.sessions.count == 1)
    }

    @Test("W5 delivery audit log caps at 200 entries and distinguishes stages") func testDeliveryAuditLog() {
        var audit = WhoopDeliveryAuditLog()
        for i in 0 ..< 205 {
            audit.append(WhoopDeliveryReceipt(action: "loop_\(i)", stage: .calculated, detail: "calc"))
        }
        #expect(audit.entries.count == WhoopDeliveryAuditLog.maxEntries)
        audit.append(WhoopDeliveryReceipt(action: "gym_start", stage: .blocked, targetMGDL: 130, detail: "locked"))
        audit.append(WhoopDeliveryReceipt(action: "gym_start", stage: .enacted, targetMGDL: 130, detail: "ok"))
        audit.append(WhoopDeliveryReceipt(action: "gym_cancel", stage: .cancelled, detail: "user"))
        #expect(audit.entries.suffix(3).map(\.stage) == [.blocked, .enacted, .cancelled])
    }
}

/// Answers in place of the Mac mini and Apple Health.
private final class StubRecoveryReader: WhoopRecoveryReader {
    var mac: WhoopMacAnswer = .notSetUp
    var health: WhoopRecovery?
    private(set) var asked = 0

    override func askMac(_: URL?) async -> WhoopMacAnswer {
        asked += 1
        return mac
    }

    override func readLastNight(now _: Date, calendar _: Calendar) async -> WhoopRecovery? { health }
}

@Suite("WHOOP recovery source") @MainActor struct WhoopRecoverySourceTests {
    private let reader = StubRecoveryReader()
    private let defaults: UserDefaults
    private let service: WhoopService
    private let morning: Date

    init() throws {
        defaults = try #require(UserDefaults(suiteName: "whoop.recovery.\(UUID().uuidString)"))
        service = WhoopService(resolver: Assembler([]).resolver, defaults: defaults, recoveryReader: reader)
        morning = try #require(Calendar.current.date(bySettingHour: 8, minute: 0, second: 0, of: Date()))
    }

    private func macNight(_ state: String = "SCORED") -> WhoopMacAnswer {
        let values = WhoopMacRecovery.Values(
            recoveryScore: 41, hrvMs: 62, restingHeartRate: 55, respiratoryRate: 15,
            oxygenPercent: 96, skinTempC: 33, sleepHours: 7
        )
        return .night(.init(night: morning.addingTimeInterval(-3600), scoreState: state, values: values, normal: values))
    }

    private func healthNight() -> WhoopRecovery {
        WhoopRecovery(
            night: morning.addingTimeInterval(-3600), readAt: morning,
            restingHeartRate: 52, respiratoryRate: nil, oxygenSaturation: nil, sleepHours: 7, source: .appleHealth
        )
    }

    @Test("A scored night is kept and not asked for again that day") func scoredIsKept() async {
        reader.mac = macNight()
        await service.readRecovery(at: morning)
        #expect(service.recovery?.recoveryScore == 41)
        await service.readRecovery(at: morning.addingTimeInterval(3600))
        #expect(reader.asked == 1)
        let relaunched = WhoopService(resolver: Assembler([]).resolver, defaults: defaults, recoveryReader: reader)
        #expect(relaunched.recovery?.source == .whoop)
    }

    @Test("While WHOOP is scoring, the backup shows and is then replaced") func pendingThenScored() async {
        reader.mac = macNight("PENDING_SCORE")
        reader.health = healthNight()
        await service.readRecovery(at: morning)
        #expect(service.recovery?.source == .appleHealth)
        reader.mac = macNight()
        await service.readRecovery(at: morning.addingTimeInterval(60)) // too soon to ask again
        #expect(reader.asked == 1)
        await service.readRecovery(at: morning.addingTimeInterval(601))
        #expect(service.recovery?.source == .whoop)
    }

    @Test("The backup never replaces WHOOP's own reading of the same night") func backupDoesNotReplaceWhoop() async {
        reader.mac = macNight()
        await service.readRecovery(at: morning)
        reader.mac = .unreachable
        reader.health = healthNight()
        await service.readRecovery(at: morning.addingTimeInterval(700), force: true)
        #expect(service.recovery?.source == .whoop)
    }

    @Test("Sleeping past noon is not written off for the day") func lateSleepIsStillRead() async {
        let afternoon = morning.addingTimeInterval(5 * 3600)
        await service.readRecovery(at: afternoon)
        #expect(service.recovery == nil)
        reader.health = healthNight()
        await service.readRecovery(at: afternoon.addingTimeInterval(601))
        #expect(service.recovery?.restingHeartRate == 52)
    }

    @Test("Only an https address is saved, and clearing it is allowed") func macAddressIsChecked() {
        #expect(!service.setMacAddress("http://mac.example.ts.net"))
        #expect(service.macAddress == "")
        #expect(service.setMacAddress("mac.example.ts.net"))
        #expect(service.macAddress == "mac.example.ts.net")
        #expect(service.setMacAddress(" "))
        #expect(service.macAddress == "")
    }
}
