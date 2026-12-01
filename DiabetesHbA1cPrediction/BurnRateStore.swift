//
//  BurnRateStore.swift
//  DiabetesHbA1cPrediction
//
//  Singleton that owns the personalised glucose burn-rate profile.
//
//  Responsibilities
//  ----------------
//  1. Expose `rate(for:zone:)` — the per-minute glucose drop used by the
//     What If? calculator, falling back to the spec default (1.5 mg/dL/min)
//     when fewer than the minimum qualifying sessions are available.
//  2. Ingest a completed HealthKit workout and decide whether it qualifies,
//     classify it into an activity + zone + speed-bin bucket, compute its
//     burn rate from surrounding CGM/glucose data, and persist it.
//  3. Prune old records so each bucket never exceeds the rolling-window cap.
//  4. Publish `objectWillChange` so SwiftUI views that display the rate
//     can re-render automatically.
//
//  Spec reference: DiabetesFeast v3.0 — Sections 2–9
//

import Foundation
import HealthKit
import CoreData
import Combine

// MARK: - Supporting types

/// Heart-rate zone derived from % of estimated HRmax (220 − age).
enum HRZone: Int16, CaseIterable {
    case low      = 1   // < 60 % HRmax
    case moderate = 2   // 60–80 % HRmax
    case high     = 3   // > 80 % HRmax

    static func classify(heartRate bpm: Double, age: Int) -> HRZone {
        let hrMax = Double(220 - age)
        let pct   = bpm / hrMax
        switch pct {
        case ..<0.60: return .low
        case 0.60..<0.80: return .moderate
        default: return .high
        }
    }
}

/// Speed bucket for distance-based activities.
/// Thresholds follow the spec (§5); bin 0 means "not applicable".
enum SpeedBin: Int16 {
    case notApplicable = 0
    case slow          = 1
    case medium        = 2
    case fast          = 3
}

// MARK: - BurnRateStore

final class BurnRateStore: ObservableObject {

    // MARK: Singleton

    static let shared = BurnRateStore()

    // MARK: Configuration (Spec §8)

    /// Minimum qualifying sessions before a personalised rate is used.
    static let minimumSessionCount = 5
    /// Maximum sessions retained per activity+zone bucket (rolling window).
    static let rollingWindowSize   = 20
    /// Fallback rate used when insufficient data exists (mg/dL/min).
    static let defaultBurnRate     = 1.5

    // MARK: Dependencies

    private let healthStore = HKHealthStore()
    private var isObservingWorkouts = false
    private var context: NSManagedObjectContext {
        PersistenceController.shared.container.viewContext
    }

    // MARK: - Public API

    /// Returns the personalised burn rate (mg/dL/min) for a given activity and
    /// HR zone, or the default fallback when fewer than 5 sessions qualify.
    ///
    /// - Parameters:
    ///   - exerciseType: The app's `ExerciseOffsetType` (carries HK activity type).
    ///   - zone: The HR zone for the upcoming / hypothetical session.
    /// - Returns: Burn rate in mg/dL per active minute.
    func rate(for exerciseType: ExerciseOffsetType, zone: HRZone) -> Double {
        let activityRaw = Int32(exerciseType.hkActivityType.rawValue)
        return medianBurnRate(activityType: activityRaw, zone: zone)
    }

    /// Convenience overload accepting a raw HKWorkoutActivityType.
    func rate(activityType: HKWorkoutActivityType, zone: HRZone) -> Double {
        return medianBurnRate(activityType: Int32(activityType.rawValue), zone: zone)
    }

    // MARK: - Workout Ingestion (called after HealthKit sync)

    /// Evaluates a finished HKWorkout and, if it qualifies, records its
    /// observed burn rate into CoreData.
    ///
    /// - Parameter workout: A workout freshly fetched from HealthKit.
    func ingest(_ workout: HKWorkout) async {
        guard isQualifying(workout) else { return }

        let activityRaw  = Int32(workout.workoutActivityType.rawValue)
        let durationMins = workout.duration / 60.0
        let sessionDate  = workout.startDate

        // 1. Fetch average heart rate during the workout
        guard let avgHR = await averageHeartRate(during: workout) else { return }

        // 2. Classify HR zone (need user age)
        let age = userAge()
        let zone = HRZone.classify(heartRate: avgHR, age: age)

        // 3. Classify speed bin (distance activities only)
        let (speedBin, avgSpeedKmh) = speedBinAndSpeed(for: workout)

        // 4. Fetch glucose bookends
        guard let (startGlucose, startSource) = await glucoseReading(at: workout.startDate, window: 15 * 60),
              let (endGlucose, endSource)   = await glucoseReading(at: workout.endDate, window: 30 * 60)
        else { return }

        // 5. Compute burn rate; discard implausible values
        let delta    = startGlucose - endGlucose
        let burnRate = delta / durationMins

        guard burnRate > 0, burnRate < 10 else { return }   // Spec §6: outlier guard

        // 6. Persist to CoreData
        await MainActor.run { [self] in
            let record = ActivityBurnRateEntity(context: self.context)
            record.id               = UUID()
            record.activityType     = activityRaw
            record.heartRateZone    = zone.rawValue
            record.speedBin         = speedBin.rawValue
            record.averageSpeedKmh  = avgSpeedKmh
            record.startGlucose     = startGlucose
            record.endGlucose       = endGlucose
            record.burnRate         = burnRate
            record.durationMinutes  = durationMins
            record.sessionDate      = sessionDate
            record.glucoseSourceStart = startSource
            record.glucoseSourceEnd   = endSource

            try? self.context.save()
            self.pruneOldRecords(activityType: activityRaw, zone: zone)
            self.objectWillChange.send()
        }
    }

    // MARK: - Private: Median calculation

    private func medianBurnRate(activityType: Int32, zone: HRZone) -> Double {
        let request = ActivityBurnRateEntity.fetchRequest()
        request.predicate = NSPredicate(
            format: "activityType == %d AND heartRateZone == %d",
            activityType, zone.rawValue
        )
        request.sortDescriptors = [NSSortDescriptor(key: "sessionDate", ascending: false)]
        request.fetchLimit = Self.rollingWindowSize

        guard let records = try? context.fetch(request),
              records.count >= Self.minimumSessionCount
        else {
            return Self.defaultBurnRate
        }

        let sorted = records.map(\.burnRate).sorted()
        let mid    = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[mid - 1] + sorted[mid]) / 2.0
            : sorted[mid]
    }

    // MARK: - Private: Qualification filter (Spec §3)

    private func isQualifying(_ workout: HKWorkout) -> Bool {
        let durationMins = workout.duration / 60.0
        guard durationMins >= 20 else { return false }

        // Supported activity types (Spec §4)
        let supported: Set<HKWorkoutActivityType> = [
            .walking, .running, .cycling, .swimming, .hiking,
            .elliptical, .rowing, .stairClimbing, .yoga,
            .functionalStrengthTraining, .traditionalStrengthTraining,
            .highIntensityIntervalTraining, .crossTraining, .socialDance
        ]
        return supported.contains(workout.workoutActivityType)
    }

    // MARK: - Private: HealthKit helpers

    private func averageHeartRate(during workout: HKWorkout) async -> Double? {
        let hrType = HKQuantityType(.heartRate)
        let pred   = HKQuery.predicateForSamples(
            withStart: workout.startDate,
            end: workout.endDate,
            options: .strictStartDate
        )

        return await withCheckedContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: hrType,
                quantitySamplePredicate: pred,
                options: .discreteAverage
            ) { _, stats, _ in
                let bpm = stats?.averageQuantity()?.doubleValue(for: .init(from: "count/min"))
                continuation.resume(returning: bpm)
            }
            self.healthStore.execute(query)
        }
    }

    /// Returns (glucose mg/dL, source Int16) closest to `date` within `window` seconds.
    private func glucoseReading(at date: Date, window: TimeInterval) async -> (Double, Int16)? {
        let glucoseType = HKQuantityType(.bloodGlucose)
        let start = date.addingTimeInterval(-window)
        let end   = date.addingTimeInterval(window)
        let pred  = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let sort  = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)

        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: glucoseType,
                predicate: pred,
                limit: 10,
                sortDescriptors: [sort]
            ) { _, samples, _ in
                guard let samples = samples as? [HKQuantitySample], !samples.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                // Pick the sample closest in time to `date`
                let closest = samples.min(by: {
                    abs($0.startDate.timeIntervalSince(date)) < abs($1.startDate.timeIntervalSince(date))
                })!
                let mgdL  = closest.quantity.doubleValue(for: .init(from: "mg/dL"))
                // Map source bundle id to source code: 0=CGM, 1=finger-stick, 2=estimated
                let src   = self.sourceCode(for: closest)
                continuation.resume(returning: (mgdL, src))
            }
            self.healthStore.execute(query)
        }
    }

    nonisolated private func sourceCode(for sample: HKQuantitySample) -> Int16 {
        let bundle = sample.sourceRevision.source.bundleIdentifier.lowercased()
        if bundle.contains("libre") || bundle.contains("dexcom") || bundle.contains("cgm") {
            return 0  // CGM
        }
        if bundle.contains("manual") || bundle.contains("fingerstick") {
            return 1  // Manual
        }
        return 2      // Estimated / unknown
    }

    // MARK: - Private: Speed bin (Spec §5)

    private func speedBinAndSpeed(for workout: HKWorkout) -> (SpeedBin, Double) {
        let distanceActivities: Set<HKWorkoutActivityType> = [
            .walking, .running, .cycling, .hiking
        ]
        guard distanceActivities.contains(workout.workoutActivityType),
              workout.duration > 0
        else {
            return (.notApplicable, 0)
        }

        let distM   = workout.totalDistance?.doubleValue(for: .meter()) ?? 0
        let distKm  = distM / 1000.0
        let durationHours = workout.duration / 3600.0
        guard durationHours > 0 else { return (.notApplicable, 0) }
        let speedKmh = distKm / durationHours

        let bin: SpeedBin
        switch workout.workoutActivityType {
        case .walking:
            bin = speedKmh < 6 ? .slow : speedKmh <= 8 ? .medium : .fast
        case .running:
            bin = speedKmh < 9 ? .slow : speedKmh <= 12 ? .medium : .fast
        case .cycling:
            bin = speedKmh < 15 ? .slow : speedKmh <= 25 ? .medium : .fast
        default:  // hiking etc.
            bin = speedKmh < 4 ? .slow : speedKmh <= 6 ? .medium : .fast
        }
        return (bin, speedKmh)
    }

    // MARK: - Private: Rolling-window pruner (Spec §8)

    @MainActor
    private func pruneOldRecords(activityType: Int32, zone: HRZone) {
        let request = ActivityBurnRateEntity.fetchRequest()
        request.predicate = NSPredicate(
            format: "activityType == %d AND heartRateZone == %d",
            activityType, zone.rawValue
        )
        request.sortDescriptors = [NSSortDescriptor(key: "sessionDate", ascending: false)]

        guard let records = try? context.fetch(request),
              records.count > Self.rollingWindowSize
        else { return }

        // Delete the oldest beyond the cap
        records.suffix(from: Self.rollingWindowSize).forEach { self.context.delete($0) }
        try? context.save()
    }

    // MARK: - Private: User age helper

    private func userAge() -> Int {
        let request = UserDemographicsEntity.fetchRequest() as NSFetchRequest<UserDemographicsEntity>
        request.fetchLimit = 1
        if let demo = (try? context.fetch(request))?.first,
           let dob = demo.dateOfBirth {
            return Calendar.current.dateComponents([.year], from: dob, to: Date()).year ?? 40
        }
        return 40   // safe default if profile not yet entered
    }

    // MARK: - Workout ingestion observer

    /// Subscribes to the `workoutDetected` notification posted by HealthKitManager's
    /// existing exercise observer, then fetches the most-recently-saved workout from
    /// HealthKit and passes it to `ingest(_:)`.
    ///
    /// Call once from the app's startup path (after HealthKit authorisation is granted).
    /// Safe to call multiple times — subsequent calls are no-ops.
    func startObservingWorkouts() {
        guard !isObservingWorkouts else { return }
        isObservingWorkouts = true

        NotificationCenter.default.addObserver(
            forName: Notification.Name("com.diabetesfeast.workoutDetected"),
            object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task {
                await self.ingestLatestWorkout()
            }
        }

        #if DEBUG
        print("[BurnRateStore] Observing workoutDetected notifications.")
        #endif
    }

    /// Fetches the single most-recent workout from HealthKit and ingests it.
    private func ingestLatestWorkout() async {
        let workoutType = HKWorkoutType.workoutType()
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)

        let workout: HKWorkout? = await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: workoutType,
                predicate: nil,
                limit: 1,
                sortDescriptors: [sort]
            ) { _, samples, _ in
                continuation.resume(returning: (samples as? [HKWorkout])?.first)
            }
            self.healthStore.execute(query)
        }

        guard let workout else { return }
        await ingest(workout)
    }

    // MARK: - Historical backfill (first-launch)

    private static let backfillDoneKey = "burnRateBackfillDone_v3"

    /// Ingests the last 90 days of HealthKit workouts on the first launch after
    /// the v3 upgrade. Subsequent launches skip this entirely (UserDefaults flag).
    ///
    /// Call once from the app's startup path (after HealthKit authorisation is granted).
    func backfillIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: Self.backfillDoneKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.backfillDoneKey)

        Task.detached(priority: .background) { [weak self] in
            guard let self else { return }

            let workoutType = HKWorkoutType.workoutType()
            let startDate = Calendar.current.date(byAdding: .day, value: -90, to: Date()) ?? Date()
            let predicate = HKQuery.predicateForSamples(
                withStart: startDate, end: Date(), options: .strictStartDate)
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)

            let workouts: [HKWorkout] = await withCheckedContinuation { continuation in
                let query = HKSampleQuery(
                    sampleType: workoutType,
                    predicate: predicate,
                    limit: HKObjectQueryNoLimit,
                    sortDescriptors: [sort]
                ) { _, samples, _ in
                    continuation.resume(returning: (samples as? [HKWorkout]) ?? [])
                }
                self.healthStore.execute(query)
            }

            #if DEBUG
            print("[BurnRateStore] Backfill: found \(workouts.count) workouts in last 90 days.")
            #endif

            for workout in workouts {
                await self.ingest(workout)
            }

            #if DEBUG
            print("[BurnRateStore] Backfill complete.")
            #endif
        }
    }

}
