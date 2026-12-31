import Foundation
import HealthKit

/// Reads last night's recovery signals out of Apple Health, which is where the WHOOP app
/// writes them. On-device only: nothing here talks to WHOOP's servers.
///
/// Deliberately *not* the WHOOP API. The API needs an OAuth client secret and a rotating
/// refresh token, which means a server, and its terms forbid use in a medical device. The
/// price is that Apple Health carries no HRV and no WHOOP Recovery score, so this reads the
/// four things WHOOP does write.
///
/// Workouts are not read here even though WHOOP writes them. Feature 1 already sees workouts
/// live over Bluetooth, and WHOOP logs a workout to the cloud up to 20 minutes late, so a
/// HealthKit workout would arrive after the cut it was meant to trigger had been needed.
final class WhoopRecoveryReader {
    private let store = HKHealthStore()

    /// What this asks to read. Read-only: nothing is written back to Health.
    private static var readTypes: Set<HKObjectType> {
        var types: Set<HKObjectType> = []
        for identifier in [
            HKQuantityTypeIdentifier.restingHeartRate,
            .respiratoryRate,
            .oxygenSaturation
        ] {
            if let type = HKObjectType.quantityType(forIdentifier: identifier) { types.insert(type) }
        }
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { types.insert(sleep) }
        return types
    }

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    /// Asks for read access. Apple deliberately refuses to say whether read access was granted,
    /// so a granted request still tells you nothing: the only way to find out is to read and
    /// see whether anything comes back.
    func requestPermission() async throws {
        guard isAvailable else { throw HKError.notAvailableOnCurrentDevice }
        try await store.requestAuthorization(toShare: [], read: Self.readTypes)
    }

    /// Last night's reading, or nil when Health has nothing for it.
    ///
    /// Every value is run through `WhoopRecovery.checked`, so an implausible one is dropped
    /// rather than shown or believed.
    func readLastNight(now: Date = Date(), calendar _: Calendar = .current) async -> WhoopRecovery? {
        guard isAvailable else { return nil }

        // A window wide enough to hold last night even after a late sync, and narrow enough
        // that it cannot pick up the night before.
        let since = now.addingTimeInterval(-36 * 3600)

        async let sleep = latestSleep(since: since, until: now)
        async let restingHeartRate = latestQuantity(
            .restingHeartRate,
            unit: .count().unitDivided(by: .minute()),
            since: since,
            until: now
        )
        async let respiratoryRate = latestQuantity(
            .respiratoryRate,
            unit: .count().unitDivided(by: .minute()),
            since: since,
            until: now
        )
        async let oxygenSaturation = latestQuantity(.oxygenSaturation, unit: .percent(), since: since, until: now)

        let night = await sleep
        // Without a sleep record there is no night to attach the numbers to, and no way to tell
        // this morning's resting heart rate from yesterday's. Better to report nothing.
        guard let night else { return nil }

        let reading = await WhoopRecovery(
            night: night.end,
            readAt: now,
            restingHeartRate: restingHeartRate,
            respiratoryRate: respiratoryRate,
            oxygenSaturation: oxygenSaturation,
            sleepHours: night.hours
        ).checked

        return reading.hasAnyValue ? reading : nil
    }

    // MARK: - Queries

    private func latestQuantity(
        _ identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        since: Date,
        until: Date
    ) async -> Double? {
        guard let type = HKObjectType.quantityType(forIdentifier: identifier) else { return nil }
        let samples = await self.samples(of: type, since: since, until: until, limit: 1)
        guard let sample = samples.first as? HKQuantitySample else { return nil }
        return sample.quantity.doubleValue(for: unit)
    }

    /// The main sleep of the window: when it ended, and how long was actually spent asleep.
    ///
    /// Time asleep, not time in bed. WHOOP writes one category sample per sleep stage, so the
    /// stages are summed; `inBed` is skipped so lying awake does not count as recovery.
    private func latestSleep(since: Date, until: Date) async -> (end: Date, hours: Double)? {
        guard let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) else { return nil }
        let samples = await self.samples(of: type, since: since, until: until, limit: HKObjectQueryNoLimit)

        let asleep = samples.compactMap { $0 as? HKCategorySample }.filter { sample in
            switch HKCategoryValueSleepAnalysis(rawValue: sample.value) {
            case .asleepCore,
                 .asleepDeep,
                 .asleepREM,
                 .asleepUnspecified:
                return true
            default:
                return false // .inBed and .awake are not sleep
            }
        }

        guard let end = asleep.map(\.endDate).max() else { return nil }
        let seconds = asleep.reduce(0.0) { $0 + $1.endDate.timeIntervalSince($1.startDate) }
        return (end: end, hours: seconds / 3600)
    }

    /// Newest-first samples of one type. Returns an empty array on any error, including the
    /// one Apple returns when read access was never granted.
    private func samples(of type: HKSampleType, since: Date, until: Date, limit: Int) async -> [HKSample] {
        await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: since, end: until, options: .strictStartDate)
            let newestFirst = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: limit,
                sortDescriptors: [newestFirst]
            ) { _, samples, _ in
                continuation.resume(returning: samples ?? [])
            }
            store.execute(query)
        }
    }
}
