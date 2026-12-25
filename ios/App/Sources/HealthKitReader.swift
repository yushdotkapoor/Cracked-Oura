// HEALTH-1: HealthModel's one way to HealthKit. Read only: step count and workouts, asked for together by the owner's tap.
// Compiled only with Apple's SDK; not built on Linux, so it holds no rule of its own.

#if canImport(HealthKit) && os(iOS)
import Foundation
import HealthKit

final class HealthKitReader: HealthReading {
    private let store = HKHealthStore()

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    func ask() async throws {
        try await store.requestAuthorization(toShare: [], read: [HKQuantityType(.stepCount), HKObjectType.workoutType()])
    }

    /// The cumulative sum counts steps that the phone and a watch both counted once.
    func steps(from start: Date, to end: Date) async throws -> [(from: Date, to: Date, count: Double)] {
        let samples = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let query = HKStatisticsCollectionQueryDescriptor(
            predicate: .quantitySample(type: HKQuantityType(.stepCount), predicate: samples),
            options: .cumulativeSum, anchorDate: start, intervalComponents: DateComponents(day: 1))
        do {
            return try await query.result(for: store).statistics().compactMap { day in
                day.sumQuantity().map { (from: day.startDate, to: day.endDate, count: $0.doubleValue(for: .count())) }
            }
        } catch {
            try Self.check(error)
            return []
        }
    }

    func workouts(from start: Date, to end: Date) async throws -> [HealthWorkout] {
        let samples = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let query = HKSampleQueryDescriptor(predicates: [.workout(samples)], sortDescriptors: [SortDescriptor(\.startDate)], limit: nil)
        do {
            return try await query.result(for: store).map { workout in
                HealthWorkout(id: workout.uuid, type: workout.workoutActivityType.rawValue, start: workout.startDate, end: workout.endDate,
                              zone: (workout.metadata?[HKMetadataKeyTimeZone] as? String).flatMap { TimeZone(identifier: $0) },
                              // The workout's own totals. Unconfirmed: whether iOS gives them when only steps and workouts may
                              // be read. If it withholds them they are nil, and the workout is sent without them.
                              kilocalories: workout.totalEnergyBurned?.doubleValue(for: .kilocalorie()),
                              metres: workout.totalDistance?.doubleValue(for: .meter()))
            }
        } catch {
            try Self.check(error)
            return []
        }
    }

    /// Returns when the error only says that there is no data.
    private static func check(_ error: Error) throws {
        switch (error as? HKError)?.code {
        case .errorNoData?: return
        case .errorDatabaseInaccessible?: throw HealthReadError.locked
        default: throw HealthReadError.failed
        }
    }
}
#endif
