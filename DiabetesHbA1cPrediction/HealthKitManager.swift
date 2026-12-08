import HealthKit
@preconcurrency import CoreData
import Foundation
import Combine

/// HealthKitManager handles all interactions with Apple HealthKit.
///
/// This class manages:
/// - Authorization requests for HealthKit data access
/// - Fetching workout and exercise data
/// - Fetching step count and active calories
/// - Fetching blood glucose readings (from CGMs and other connected monitors)
/// - Syncing HealthKit data to CoreData for local persistence
///
/// IMPORTANT: Privacy considerations
/// - Users must explicitly grant permission to read HealthKit data
/// - The app's Info.plist MUST include NSHealthShareUsageDescription key
/// - Users can revoke access at any time in Settings > Health > Data Access & Devices
/// - All HealthKit operations must happen on a background thread
/// - Glucose data from continuous glucose monitors requires explicit user permission
///
/// Example usage:
/// ```swift
/// let manager = HealthKitManager.shared
/// await manager.requestAuthorization()
/// let workouts = await manager.fetchRecentWorkouts(days: 30)
/// ```

/// Sendable struct for transferring weight data across isolation boundaries.
/// Top-level so it can be referenced without main-actor isolation.
struct WeightSampleRecord: Sendable {
    let date: Date
    let kilograms: Double
}

@MainActor
class HealthKitManager: ObservableObject {

    // MARK: - Properties

    /// Indicates whether the user has authorized HealthKit access
    @Published var isAuthorized: Bool = false

    /// Stores any authorization error messages for debugging/UI feedback
    @Published var authorizationError: String?

    /// Error message from the most recent sync operation's Core Data save
    @Published var lastSyncError: String?

    /// Shared singleton instance
    static let shared = HealthKitManager()

    /// The HKHealthStore instance for all HealthKit operations
    let healthStore = HKHealthStore()

    /// Active observer query for glucose data (kept alive for the app's lifetime)
    private var glucoseObserverQuery: HKObserverQuery?

    /// Tracks whether the glucose observer has already been started
    private var isGlucoseObserverRunning = false

    /// Active observer query for workout data (kept alive for the app's lifetime)
    private var exerciseObserverQuery: HKObserverQuery?

    /// Active observer query for step count (used to detect in-progress walks
    /// before the workout is saved to HealthKit, so nudges can be cancelled early)
    private var stepObserverQuery: HKObserverQuery?

    /// Tracks whether the step observer has already been started
    private var isStepObserverRunning = false

    /// Tracks whether the exercise observer has already been started
    private var isExerciseObserverRunning = false

    /// Minimum time between consecutive observer-triggered syncs. HealthKit's
    /// `.immediate` background delivery can call the observer far more often
    /// than a genuinely new reading exists; without this throttle, every
    /// fire forces a full Core Data merge and a full SwiftUI re-render of
    /// the entire glucose/meal/exercise history (a major contributor to the
    /// long-session memory growth seen in Instruments).
    private let minimumObserverSyncInterval: TimeInterval = 30

    /// Timestamp of the last observer-triggered sync that actually ran.
    private var lastObserverSyncDate: Date?

    // MARK: - Initialization

    private init() {
        // Private initializer to enforce singleton pattern
    }

    // MARK: - Glucose Background Observer

    /// Starts an HKObserverQuery for blood glucose data so the app is notified
    /// whenever new readings land in HealthKit (e.g. from Zukka / Dexcom).
    ///
    /// On each notification the observer automatically syncs new readings into
    /// Core Data, which causes any @FetchRequest (e.g. in DashboardView) to
    /// refresh and the stale-data banner to clear.
    ///
    /// Also enables background delivery so iOS wakes the app for updates even
    /// when it is suspended.
    ///
    /// - Parameter context: The NSManagedObjectContext to import readings into.
    /// - Note: Safe to call multiple times — subsequent calls are no-ops.
    func startGlucoseObserver(context: NSManagedObjectContext) {
        guard !isGlucoseObserverRunning else { return }
        guard let glucoseType = HKQuantityType.quantityType(forIdentifier: .bloodGlucose) else { return }

        isGlucoseObserverRunning = true

        // Enable background delivery so iOS wakes us for new glucose samples
        healthStore.enableBackgroundDelivery(for: glucoseType, frequency: .immediate) { success, error in
            #if DEBUG
            if success {
                print("[HealthKit] Background delivery enabled for blood glucose.")
            } else if let error = error {
                print("[HealthKit] Failed to enable background delivery: \(error.localizedDescription)")
            }
            #endif
        }

        // Create observer query — fires whenever glucose samples are added/deleted
        let query = HKObserverQuery(sampleType: glucoseType, predicate: nil) { [weak self] _, completionHandler, error in
            if let error = error {
                #if DEBUG
                print("[HealthKit] Observer query error: \(error.localizedDescription)")
                #endif
                completionHandler()
                return
            }

            #if DEBUG
            print("[HealthKit] Observer triggered — syncing new glucose data.")
            #endif

            // completionHandler is safe to call from any context but Apple's
            // HealthKit headers don't mark it @Sendable, so silence the warning.
            nonisolated(unsafe) let finish = completionHandler

            // Sync new readings into Core Data on the main actor
            Task { @MainActor [weak self] in
                guard let self = self else {
                    finish()
                    return
                }

                // Coalesce rapid-fire notifications. HealthKit can call this
                // observer far more often than new data actually exists, and
                // each pass forces every @FetchRequest-driven view to fully
                // re-fetch and re-render. Skipping redundant fires keeps that
                // churn bounded. (We still call `finish()` immediately so
                // HealthKit doesn't think we're stalled.)
                if let last = self.lastObserverSyncDate,
                   Date().timeIntervalSince(last) < self.minimumObserverSyncInterval {
                    finish()
                    return
                }
                self.lastObserverSyncDate = Date()

                let result = await self.syncGlucoseToCorData(context: context, days: 1)
                #if DEBUG
                if result.newImported > 0 {
                    print("[HealthKit] Auto-synced \(result.newImported) new glucose reading(s).")
                }
                #endif

                // Let Core Data fault objects that aren't currently displayed
                // back out of memory instead of holding the entire history
                // resident for the lifetime of the context.
                context.refreshAllObjects()

                // Tell HealthKit we're done processing
                finish()
            }
        }

        glucoseObserverQuery = query
        healthStore.execute(query)

        #if DEBUG
        print("[HealthKit] Glucose observer query started.")
        #endif
    }

    /// Stops the glucose observer query if running.
    func stopGlucoseObserver() {
        if let query = glucoseObserverQuery {
            healthStore.stop(query)
            glucoseObserverQuery = nil
            isGlucoseObserverRunning = false
            #if DEBUG
            print("[HealthKit] Glucose observer query stopped.")
            #endif
        }
    }

    // MARK: - Exercise Background Observer

    /// Starts an HKObserverQuery for workout data so the app is woken in the background
    /// whenever a new workout is saved to HealthKit (e.g. Apple Watch auto-detecting a walk).
    ///
    /// On each background wake, checks whether the user has exercised within the feast
    /// offset window and cancels any remaining nudge notifications if so. This prevents
    /// the T+150 "Have you exercised?" notification from firing after the user has already
    /// completed their walk — even when the app was never opened between the walk and T+150.
    ///
    /// - Note: Safe to call multiple times — subsequent calls are no-ops.
    func startExerciseObserver() {
        guard !isExerciseObserverRunning else { return }
        let workoutType = HKWorkoutType.workoutType()

        isExerciseObserverRunning = true

        // Enable background delivery so iOS wakes us when a workout is saved
        healthStore.enableBackgroundDelivery(for: workoutType, frequency: .immediate) { success, error in
            #if DEBUG
            if success {
                print("[HealthKit] Background delivery enabled for workouts.")
            } else if let error = error {
                print("[HealthKit] Failed to enable workout background delivery: \(error.localizedDescription)")
            }
            #endif
        }

        let query = HKObserverQuery(sampleType: workoutType, predicate: nil) { _, completionHandler, error in
            if let error = error {
                #if DEBUG
                print("[HealthKit] Exercise observer error: \(error.localizedDescription)")
                #endif
                completionHandler()
                return
            }

            // Signal HealthKit immediately — our check is brief enough that we
            // don't need the extended background window a delayed call would provide.
            completionHandler()

            // Call the free function defined in ExerciseReminderManager.swift.
            // ExerciseReminderManager is not referenced by type name here because
            // ExerciseReminderManager.swift lands in a separate parallel Swift
            // compilation batch (Xcode 26 batch mode), so neither the ERM type nor
            // any free function defined in that file is visible here at compile time.
            // Post a notification instead; ERM observes it in its own init().
            NotificationCenter.default.post(
                name: Notification.Name("com.diabetesfeast.workoutDetected"), object: nil)
        }

        exerciseObserverQuery = query
        healthStore.execute(query)

        #if DEBUG
        print("[HealthKit] Exercise observer query started.")
        #endif
    }

    /// Stops the exercise observer query if running.
    func stopExerciseObserver() {
        if let query = exerciseObserverQuery {
            healthStore.stop(query)
            exerciseObserverQuery = nil
            isExerciseObserverRunning = false
        }
    }

    // MARK: - Step Observer (early nudge cancellation)

    /// Starts an HKObserverQuery for step count so the app can detect an
    /// in-progress walk BEFORE the workout is saved to HealthKit.
    ///
    /// The workout observer only fires when a workout is *completed and saved*,
    /// which can be after a T+90 nudge has already fired even though the user
    /// is mid-walk.  Step data is written continuously by the pedometer, so
    /// this observer wakes the app earlier and lets ERM cancel the nudge while
    /// the user is still walking.
    ///
    /// - Note: Safe to call multiple times — subsequent calls are no-ops.
    func startStepObserver() {
        guard !isStepObserverRunning,
              let stepType = HKQuantityType.quantityType(forIdentifier: .stepCount) else { return }

        isStepObserverRunning = true

        healthStore.enableBackgroundDelivery(for: stepType, frequency: .immediate) { success, error in
            #if DEBUG
            if success {
                print("[HealthKit] Background delivery enabled for step count.")
            } else if let error = error {
                print("[HealthKit] Failed to enable step background delivery: \(error.localizedDescription)")
            }
            #endif
        }

        let query = HKObserverQuery(sampleType: stepType, predicate: nil) { _, completionHandler, error in
            guard error == nil else {
                completionHandler()
                return
            }
            // Post BEFORE calling completionHandler() so the background-execution
            // window stays open while ERM runs its async HealthKit check.
            // We then delay completionHandler() by 3 s — well within HealthKit's
            // tolerance — giving ERM's Task time to query step count and cancel
            // any pending nudge before iOS can suspend the app again.
            // (Previously completionHandler() was called first, which let iOS
            // suspend the app before the ERM Task reached removePendingNotifications.)
            NotificationCenter.default.post(
                name: Notification.Name("com.diabetesfeast.workoutDetected"), object: nil)
            // completionHandler is safe to call from any context but Apple's
            // HealthKit headers don't mark it @Sendable, so silence the warning.
            nonisolated(unsafe) let finish = completionHandler
            DispatchQueue.global().asyncAfter(deadline: .now() + 3.0) {
                finish()
            }
        }

        stepObserverQuery = query
        healthStore.execute(query)

        #if DEBUG
        print("[HealthKit] Step observer query started.")
        #endif
    }

    // MARK: - Authorization

    /// Requests read permission for HealthKit data types.
    ///
    /// This method requests access to:
    /// - Step count
    /// - Active energy burned
    /// - Apple exercise time
    /// - Blood glucose readings
    /// - Workouts
    ///
    /// - Returns: True if authorization was successful, false otherwise
    /// - Note: This is an async method that updates published properties on completion
    func requestAuthorization() async -> Bool {
        guard HKHealthStore.isHealthDataAvailable() else {
            self.authorizationError = "HealthKit is not available on this device"
            self.isAuthorized = false
            return false
        }

        // Suppress the auth dialog during automated screenshot runs.
        // Check both launch environment (most reliable) and launch arguments.
        let env = ProcessInfo.processInfo.environment
        let args = ProcessInfo.processInfo.arguments
        let isScreenshotTest = env["IS_UI_SCREENSHOT_TEST"] == "1"
            || args.contains("-FASTLANE_SNAPSHOT")
            || args.contains("-SkipHealthKitAuth")
        guard !isScreenshotTest else {
            self.isAuthorized = false
            return false
        }

        // Define the types we want to read
        var readTypes: Set<HKSampleType> = [HKWorkoutType.workoutType()]
        let quantityIdentifiers: [HKQuantityTypeIdentifier] = [
            .stepCount, .activeEnergyBurned, .appleExerciseTime,
            .distanceWalkingRunning, .bloodGlucose, .bodyMass,
            .heartRate           // needed by BurnRateStore for HR-zone classification
        ]
        for identifier in quantityIdentifiers {
            if let type = HKQuantityType.quantityType(forIdentifier: identifier) {
                readTypes.insert(type)
            }
        }

        // Include blood glucose write permission so the Health Access dialog
        // shows the write toggle on first launch (or when re-authorising).
        var shareTypes = Set<HKSampleType>()
        if let glucoseType = HKQuantityType.quantityType(forIdentifier: .bloodGlucose) {
            shareTypes.insert(glucoseType)
        }

        do {
            try await healthStore.requestAuthorization(toShare: shareTypes, read: readTypes)
            self.isAuthorized = true
            return true
        } catch {
            self.authorizationError = error.localizedDescription
            self.isAuthorized = false
            return false
        }
    }
    
    /// Legacy completion-based authorization for backward compatibility
    func requestAuthorization(completion: @escaping (Bool) -> Void) {
        Task {
            let result = await requestAuthorization()
            completion(result)
        }
    }

    // MARK: - Write Methods

    /// Writes a single fingerstick blood glucose reading to Apple Health.
    /// - Parameters:
    ///   - value: Glucose value in mg/dL
    ///   - timestamp: Time of the reading
    ///   - readingID: UUID from CoreData, stored as HKMetadataKeyExternalUUID for deduplication
    /// - Returns: true if successfully saved, false otherwise
    func writeBloodGlucoseSample(value: Double, timestamp: Date, readingID: UUID) async -> Bool {
        guard HKHealthStore.isHealthDataAvailable() else { return false }
        guard let glucoseType = HKQuantityType.quantityType(forIdentifier: .bloodGlucose) else { return false }

        let mgdL = HKUnit(from: "mg/dL")
        let quantity = HKQuantity(unit: mgdL, doubleValue: value)
        let metadata: [String: Any] = [
            HKMetadataKeyExternalUUID: readingID.uuidString,
            "DiabetesFeastSource": "Manual Finger Stick"
        ]
        let sample = HKQuantitySample(
            type: glucoseType,
            quantity: quantity,
            start: timestamp,
            end: timestamp,
            metadata: metadata
        )
        do {
            try await healthStore.save(sample)
            return true
        } catch {
            return false
        }
    }

    /// Requests HealthKit write (share) permission for blood glucose.
    /// Called when the user enables the Fingerstick → Apple Health feature.
    /// Returns true if sharing is authorised after the request; false if denied or unavailable.
    func requestBloodGlucoseWriteAuthorization() async -> Bool {
        guard HKHealthStore.isHealthDataAvailable() else { return false }
        guard let glucoseType = HKQuantityType.quantityType(forIdentifier: .bloodGlucose) else { return false }
        do {
            try await healthStore.requestAuthorization(toShare: [glucoseType], read: [])
        } catch {
            return false
        }
        // HealthKit never surfaces a "denied" error from requestAuthorization —
        // we must check the actual sharing status to know what the user chose.
        return healthStore.authorizationStatus(for: glucoseType) == .sharingAuthorized
    }

    // MARK: - Data Fetching Methods

    /// Fetches recent workouts from HealthKit.
    ///
    /// - Parameter days: Number of days back to query (default: 30)
    /// - Returns: Array of HKWorkout objects, sorted by date descending
    func fetchRecentWorkouts(days: Int = 30) async -> [HKWorkout] {
        guard isAuthorized else {
            return []
        }

        let workoutType = HKWorkoutType.workoutType()
        let calendar = Calendar.current
        let startDate = calendar.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let predicate = HKQuery.predicateForSamples(withStart: startDate, end: Date(), options: .strictStartDate)

        let sortDescriptors = [
            NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
        ]

        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: workoutType,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: sortDescriptors
            ) { _, samples, error in
                if error != nil {
                    continuation.resume(returning: [])
                    return
                }

                let workouts = (samples as? [HKWorkout]) ?? []
                continuation.resume(returning: workouts)
            }

            self.healthStore.execute(query)
        }
    }

    /// Legacy completion-based workout fetching for backward compatibility
    func fetchRecentWorkouts(days: Int = 30, completion: @escaping ([HKWorkout]) -> Void) {
        Task {
            let workouts = await fetchRecentWorkouts(days: days)
            completion(workouts)
        }
    }

    /// Fetches the total step count for a specific date.
    ///
    /// - Parameter date: The date for which to fetch step count
    /// - Returns: Total steps as a Double
    /// - Note: The returned value is the sum of all step count samples for that day
    func fetchStepCount(for date: Date) async -> Double {
        guard isAuthorized else {
            return 0
        }

        guard let stepType = HKQuantityType.quantityType(forIdentifier: .stepCount) else { return 0 }

        let calendar = Calendar.current
        let startOfDay = calendar.startOfDay(for: date)
        guard let endOfDay = calendar.date(byAdding: .day, value: 1, to: startOfDay) else { return 0 }
        let predicate = HKQuery.predicateForSamples(withStart: startOfDay, end: endOfDay, options: .strictStartDate)

        return await withCheckedContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: stepType,
                quantitySamplePredicate: predicate,
                options: .cumulativeSum
            ) { _, result, error in
                if error != nil {
                    continuation.resume(returning: 0)
                    return
                }

                guard let result = result, let sum = result.sumQuantity() else {
                    continuation.resume(returning: 0)
                    return
                }

                let steps = sum.doubleValue(for: HKUnit.count())
                continuation.resume(returning: steps)
            }

            self.healthStore.execute(query)
        }
    }

    /// Legacy completion-based step count fetching for backward compatibility
    func fetchStepCount(for date: Date, completion: @escaping (Double) -> Void) {
        Task {
            let steps = await fetchStepCount(for: date)
            completion(steps)
        }
    }

    /// Fetches total active calories burned over a specified number of days.
    ///
    /// - Parameter days: Number of days back to query (default: 30)
    /// - Returns: Total active calories as a Double
    /// - Note: Uses HKUnit.kilocalorie() for calorie measurement
    func fetchActiveCalories(days: Int = 30) async -> Double {
        guard isAuthorized else {
            return 0
        }

        guard let calorieType = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned) else { return 0 }

        let calendar = Calendar.current
        let startDate = calendar.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let predicate = HKQuery.predicateForSamples(withStart: startDate, end: Date(), options: .strictStartDate)

        return await withCheckedContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: calorieType,
                quantitySamplePredicate: predicate,
                options: .cumulativeSum
            ) { _, result, error in
                if error != nil {
                    continuation.resume(returning: 0)
                    return
                }

                guard let result = result, let sum = result.sumQuantity() else {
                    continuation.resume(returning: 0)
                    return
                }

                let calories = sum.doubleValue(for: HKUnit.kilocalorie())
                continuation.resume(returning: calories)
            }

            self.healthStore.execute(query)
        }
    }

    /// Legacy completion-based calorie fetching for backward compatibility
    func fetchActiveCalories(days: Int = 30, completion: @escaping (Double) -> Void) {
        Task {
            let calories = await fetchActiveCalories(days: days)
            completion(calories)
        }
    }

    /// Fetches total walking/running distance over a specified number of days.
    ///
    /// - Parameter days: Number of days back to query (default: 30)
    /// - Returns: Total distance in kilometers as a Double
    func fetchWalkingRunningDistance(days: Int = 30) async -> Double {
        guard isAuthorized else {
            return 0
        }

        guard let distanceType = HKQuantityType.quantityType(forIdentifier: .distanceWalkingRunning) else { return 0 }

        let calendar = Calendar.current
        let startDate = calendar.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let predicate = HKQuery.predicateForSamples(withStart: startDate, end: Date(), options: .strictStartDate)

        return await withCheckedContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: distanceType,
                quantitySamplePredicate: predicate,
                options: .cumulativeSum
            ) { _, result, error in
                if error != nil {
                    continuation.resume(returning: 0)
                    return
                }

                guard let result = result, let sum = result.sumQuantity() else {
                    continuation.resume(returning: 0)
                    return
                }

                let distanceKm = sum.doubleValue(for: HKUnit.meterUnit(with: .kilo))
                continuation.resume(returning: distanceKm)
            }

            self.healthStore.execute(query)
        }
    }

    /// Fetches blood glucose readings from HealthKit.
    ///
    /// This method retrieves glucose samples, which may come from:
    /// - Dexcom G7, FreeStyle Libre 3, or any CGM writing to Apple Health
    /// - Dexcom G6/G7 continuous glucose monitor
    /// - Other connected glucose monitors that integrate with HealthKit
    /// - Manual glucose entries by the user
    ///
    /// - Parameter days: Number of days back to query (default: 30)
    /// - Returns: Tuple of (sampled readings array, raw HealthKit sample count before filtering)
    /// - Note: Glucose values are in mg/dL (standard unit for HealthKit blood glucose data)
    func fetchGlucoseReadings(days: Int = 30) async -> (readings: [(date: Date, value: Double)], rawCount: Int) {
        guard isAuthorized else {
            return (readings: [], rawCount: 0)
        }

        guard let glucoseType = HKQuantityType.quantityType(forIdentifier: .bloodGlucose) else { return (readings: [], rawCount: 0) }

        let calendar = Calendar.current
        let startDate = calendar.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let predicate = HKQuery.predicateForSamples(withStart: startDate, end: Date(), options: .strictStartDate)

        let sortDescriptors = [
            NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
        ]

        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: glucoseType,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: sortDescriptors
            ) { _, samples, error in
                if error != nil {
                    continuation.resume(returning: (readings: [], rawCount: 0))
                    return
                }

                guard let samples = samples as? [HKQuantitySample] else {
                    continuation.resume(returning: (readings: [], rawCount: 0))
                    return
                }

                let rawCount = samples.count

                // Determine locale-appropriate glucose unit
                let region = Locale.current.region?.identifier ?? ""
                let isMgdlRegion = (region == "US" || region == "JP")

                // Read each sample directly in the unit we actually display. For mg/dL
                // regions this makes a meter's whole-number value round-trip exactly
                // (149 → 149). Previously we read mmol/L and multiplied by 18.0, which was
                // both the wrong factor (should be ~18.0156) and lossy, turning a true
                // 149 mg/dL into 148.87 → 148 on the chart.
                let mgdlUnit = HKUnit(from: "mg/dL")
                let mmolUnit = HKUnit.moleUnit(with: .milli, molarMass: HKUnitMolarMassBloodGlucose).unitDivided(by: HKUnit.liter())

                let allReadings = samples.map { sample in
                    let displayValue = isMgdlRegion
                        ? sample.quantity.doubleValue(for: mgdlUnit)
                        : sample.quantity.doubleValue(for: mmolUnit)
                    return (date: sample.startDate, value: displayValue)
                }

                // Sample CGM data to one reading per 15 minutes to avoid flooding
                // the database with thousands of readings from high-frequency CGMs
                var lastKeptDate: Date?
                let sampledReadings = allReadings
                    .sorted { $0.date < $1.date }
                    .filter { reading in
                        guard let last = lastKeptDate else {
                            lastKeptDate = reading.date
                            return true
                        }
                        let interval = reading.date.timeIntervalSince(last)
                        if interval >= 15 * 60 { // 15 minutes
                            lastKeptDate = reading.date
                            return true
                        }
                        return false
                    }

                continuation.resume(returning: (readings: sampledReadings, rawCount: rawCount))
            }

            self.healthStore.execute(query)
        }
    }
    
    /// Legacy completion-based glucose fetching for backward compatibility
    func fetchGlucoseReadings(days: Int = 30, completion: @escaping ([(date: Date, value: Double)]) -> Void) {
        Task {
            let result = await fetchGlucoseReadings(days: days)
            completion(result.readings)
        }
    }

    // MARK: - CoreData Syncing Methods
    
    /// Data structure for transferring workout data across isolation boundaries
    private struct WorkoutData: Sendable {
        let uuid: String
        let startDate: Date
        let endDate: Date
        let type: String
        let duration: Double
        let caloriesBurned: Double
        let distanceKm: Double
    }

    /// Syncs recent workouts from HealthKit to CoreData.
    ///
    /// This method:
    /// 1. Fetches workouts from HealthKit for the specified number of days
    /// 2. Checks CoreData to avoid duplicate imports (using workout UUID)
    /// 3. Creates ExerciseSessionEntity records for new workouts
    /// 4. Saves to CoreData and returns the number of newly imported workouts
    ///
    /// - Parameters:
    ///   - context: NSManagedObjectContext for CoreData operations
    ///   - days: Number of days back to sync (default: 30)
    /// - Returns: Tuple of (count: newly imported workout count, types: list of imported workout type names)
    /// - Note: Operates on a background thread; context should be created for background operations
    func syncExerciseToCorData(context: NSManagedObjectContext, days: Int = 30) async -> (count: Int, types: [String]) {
        guard isAuthorized else {
            return (0, [])
        }

        let workouts = await fetchRecentWorkouts(days: days)

        // Extract workout data into Sendable struct before crossing isolation boundary
        let workoutDataList: [WorkoutData] = workouts.map { workout in
            var calories: Double = 0
            if let activeEnergyType = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned),
               let statistics = workout.statistics(for: activeEnergyType),
               let sumQuantity = statistics.sumQuantity() {
                calories = sumQuantity.doubleValue(for: HKUnit.kilocalorie())
            }

            // Use the correct distance identifier for each workout type
            var distanceKm: Double = 0
            let distanceIdentifier: HKQuantityTypeIdentifier
            switch workout.workoutActivityType {
            case .cycling, .handCycling:
                distanceIdentifier = .distanceCycling
            case .swimming:
                distanceIdentifier = .distanceSwimming
            default:
                distanceIdentifier = .distanceWalkingRunning
            }
            if let distanceType = HKQuantityType.quantityType(forIdentifier: distanceIdentifier),
               let statistics = workout.statistics(for: distanceType),
               let sumQuantity = statistics.sumQuantity() {
                distanceKm = sumQuantity.doubleValue(for: HKUnit.meterUnit(with: .kilo))
            }

            return WorkoutData(
                uuid: workout.uuid.uuidString,
                startDate: workout.startDate,
                endDate: workout.endDate,
                type: workout.workoutActivityType.description,
                duration: workout.duration / 60.0, // Convert seconds to minutes for CoreData
                caloriesBurned: calories,
                distanceKm: distanceKm
            )
        }

        let result = await Self.importWorkoutsToCoreData(workoutDataList: workoutDataList, context: context)
        if result.count < 0 {
            self.lastSyncError = "Failed to save exercise data. Please try syncing again."
            return (0, [])
        }
        return result
    }

    /// Legacy completion-based exercise sync for backward compatibility
    func syncExerciseToCorData(context: NSManagedObjectContext, days: Int = 30, completion: @escaping (Int) -> Void) {
        Task {
            let result = await syncExerciseToCorData(context: context, days: days)
            completion(result.count)
        }
    }
    
    /// Data structure for transferring glucose data across isolation boundaries
    private struct GlucoseData: Sendable {
        let date: Date
        let value: Double
        let unit: String
    }

    /// Syncs blood glucose readings from HealthKit to CoreData.
    ///
    /// This method:
    /// 1. Fetches glucose samples from HealthKit for the specified number of days
    /// 2. Checks CoreData to avoid duplicate imports (by matching timestamps)
    /// 3. Creates GlucoseReadingEntity records for new readings
    /// 4. Saves to CoreData and returns the number of newly imported readings
    ///
    /// - Parameters:
    ///   - context: NSManagedObjectContext for CoreData operations
    ///   - days: Number of days back to sync (default: 30)
    /// - Returns: Tuple of (totalFound: readings found in HealthKit, newImported: newly imported count)
    /// - Note: Deduplication uses timestamp matching (within 1 second tolerance)
    func syncGlucoseToCorData(context: NSManagedObjectContext, days: Int = 30) async -> (totalFound: Int, newImported: Int) {
        guard isAuthorized else {
            return (0, 0)
        }

        let fetchResult = await fetchGlucoseReadings(days: days)
        let totalFound = fetchResult.rawCount

        // Convert to Sendable struct with locale-appropriate unit
        let region = Locale.current.region?.identifier ?? ""
        let unitLabel = (region == "US" || region == "JP") ? "mg/dL" : "mmol/L"
        let glucoseDataList: [GlucoseData] = fetchResult.readings.map { reading in
            GlucoseData(date: reading.date, value: reading.value, unit: unitLabel)
        }

        let count = await Self.importGlucoseToCoreData(glucoseDataList: glucoseDataList, context: context)
        if count < 0 {
            self.lastSyncError = "Failed to save glucose data. Please try syncing again."
            return (totalFound, 0)
        }
        return (totalFound, count)
    }

    /// Legacy completion-based glucose sync for backward compatibility
    func syncGlucoseToCorData(context: NSManagedObjectContext, days: Int = 30, completion: @escaping (Int) -> Void) {
        Task {
            let result = await syncGlucoseToCorData(context: context, days: days)
            completion(result.newImported)
        }
    }

    // MARK: - Private CoreData Import Helpers
    
    /// Imports workout data to CoreData (nonisolated to work with context.perform)
    /// Returns (count, types) where types is the list of newly-imported workout type names.
    private static nonisolated func importWorkoutsToCoreData(workoutDataList: [WorkoutData], context: NSManagedObjectContext) async -> (count: Int, types: [String]) {
        await withCheckedContinuation { continuation in
            context.perform {
                var count = 0
                var importedTypes: [String] = []

                for workoutData in workoutDataList {
                    // Check if this workout already exists in CoreData using its UUID
                    let fetchRequest = NSFetchRequest<ExerciseSessionEntity>(
                        entityName: "ExerciseSessionEntity"
                    )
                    fetchRequest.predicate = NSPredicate(
                        format: "notes CONTAINS %@",
                        workoutData.uuid
                    )

                    do {
                        let existingWorkouts = try context.fetch(fetchRequest)
                        if !existingWorkouts.isEmpty {
                            // Already imported, skip
                            continue
                        }
                    } catch {
                        #if DEBUG
                        print("Error checking for duplicate workout: \(error.localizedDescription)")
                        #endif
                        continue
                    }

                    // Create new ExerciseSessionEntity
                    let entity = ExerciseSessionEntity(context: context)
                    entity.id = UUID()
                    entity.startDate = workoutData.startDate
                    entity.endDate = workoutData.endDate
                    entity.type = workoutData.type
                    entity.duration = workoutData.duration
                    entity.caloriesBurned = workoutData.caloriesBurned
                    entity.distance = workoutData.distanceKm
                    // Shared intensity rule (same as manual entries): pace if distance, else cal/min vs typical
                    entity.intensity = ExerciseSessionEntity.estimatedIntensity(
                        type: workoutData.type, minutes: workoutData.duration,
                        distanceKm: workoutData.distanceKm, calories: workoutData.caloriesBurned)
                    // Store HealthKit UUID and distance in notes for reference
                    var noteParts = ["HealthKit UUID: \(workoutData.uuid)"]
                    if workoutData.distanceKm > 0 {
                        noteParts.append(String(format: "Distance: %.2f km", workoutData.distanceKm))
                    }
                    entity.notes = noteParts.joined(separator: " | ")

                    importedTypes.append(workoutData.type)
                    count += 1
                }

                // Save to CoreData
                do {
                    try context.save()
                } catch {
                    continuation.resume(returning: (-1, []))
                    return
                }

                continuation.resume(returning: (count, importedTypes))
            }
        }
    }
    
    /// Imports glucose data to CoreData (nonisolated to work with context.perform)
    private static nonisolated func importGlucoseToCoreData(glucoseDataList: [GlucoseData], context: NSManagedObjectContext) async -> Int {
        await withCheckedContinuation { continuation in
            context.perform {
                var count = 0

                // Batch deduplication: fetch all existing timestamps for this
                // date range in one query, then check each incoming reading
                // against an in-memory Set — O(1) per reading instead of one
                // round-trip per reading.
                let dates = glucoseDataList.map { $0.date }
                guard let earliest = dates.min(), let latest = dates.max() else {
                    continuation.resume(returning: 0)
                    return
                }

                let batchFetch = NSFetchRequest<GlucoseReadingEntity>(entityName: "GlucoseReadingEntity")
                batchFetch.predicate = NSPredicate(
                    format: "timestamp >= %@ AND timestamp <= %@",
                    earliest.addingTimeInterval(-1) as NSDate,
                    latest.addingTimeInterval(1) as NSDate
                )
                batchFetch.propertiesToFetch = ["timestamp"]
                batchFetch.resultType = .managedObjectResultType

                var existingTimestamps = Set<TimeInterval>()
                do {
                    let existing = try context.fetch(batchFetch)
                    existingTimestamps = Set(existing.compactMap { $0.timestamp?.timeIntervalSinceReferenceDate.rounded() })
                } catch {
                    #if DEBUG
                    print("Error batch-fetching existing glucose timestamps: \(error.localizedDescription)")
                    #endif
                }

                for glucoseData in glucoseDataList {
                    let rounded = glucoseData.date.timeIntervalSinceReferenceDate.rounded()
                    guard !existingTimestamps.contains(rounded) else { continue }

                    // Create new GlucoseReadingEntity
                    let entity = GlucoseReadingEntity(context: context)
                    entity.id = UUID()
                    entity.timestamp = glucoseData.date
                    entity.value = glucoseData.value
                    entity.unit = glucoseData.unit
                    entity.source = "HealthKit"

                    existingTimestamps.insert(rounded) // prevent duplicates within the same batch
                    count += 1
                }

                // Save to CoreData
                do {
                    try context.save()
                } catch {
                    continuation.resume(returning: -1)
                    return
                }

                continuation.resume(returning: count)
            }
        }
    }

    // MARK: - Daily Activity Sync

    /// Data structure for daily activity summaries
    private struct DailyActivityData: Sendable {
        let date: Date
        let steps: Double
        let distanceKm: Double
        let calories: Double
        let estimatedMinutes: Double
    }

    /// Fetches a daily statistic for a given quantity type over a date range.
    ///
    /// - Parameters:
    ///   - identifier: The HKQuantityTypeIdentifier to query
    ///   - unit: The HKUnit to use for the result
    ///   - start: Start date of the range
    ///   - end: End date of the range
    /// - Returns: The cumulative sum for that day, or 0 if no data
    private func fetchDailyStatistic(identifier: HKQuantityTypeIdentifier, unit: HKUnit, start: Date, end: Date) async -> Double {
        guard let quantityType = HKQuantityType.quantityType(forIdentifier: identifier) else {
            return 0
        }

        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)

        return await withCheckedContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: quantityType,
                quantitySamplePredicate: predicate,
                options: .cumulativeSum
            ) { _, result, error in
                if let error = error {
                    #if DEBUG
                    print("Error fetching \(identifier.rawValue): \(error.localizedDescription)")
                    #endif
                    continuation.resume(returning: 0)
                    return
                }
                guard let result = result, let sum = result.sumQuantity() else {
                    continuation.resume(returning: 0)
                    return
                }
                continuation.resume(returning: sum.doubleValue(for: unit))
            }
            self.healthStore.execute(query)
        }
    }

    /// Syncs daily walking/activity data from HealthKit to CoreData.
    ///
    /// Unlike `syncExerciseToCorData` which only imports formal HKWorkout records,
    /// this method fetches ambient step count, walking distance, and active calories
    /// that the iPhone records automatically during casual walking throughout the day.
    ///
    /// For each day with meaningful activity (>500 steps), it creates an
    /// ExerciseSessionEntity of type "Walking" spanning the full day.
    ///
    /// - Parameters:
    ///   - context: NSManagedObjectContext for CoreData operations
    ///   - days: Number of days back to sync (default: 30)
    /// - Returns: Tuple of (new entries created, existing entries updated)
    func syncDailyActivityToCorData(context: NSManagedObjectContext, days: Int = 30) async -> (new: Int, updated: Int) {
        guard isAuthorized else {
            return (0, 0)
        }

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())

        // Fetch all recent HealthKit workouts so we can skip days that already
        // have formal workout records (prevents duplicate exercise entries)
        let recentWorkouts = await fetchRecentWorkouts(days: days)

        var dailyDataList: [DailyActivityData] = []

        // Fetch daily stats for each day
        for dayOffset in 0..<days {
            guard let dayStart = calendar.date(byAdding: .day, value: -dayOffset, to: today),
                  let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
                continue
            }

            // Fetch steps, distance, and calories for this day
            let steps = await fetchDailyStatistic(
                identifier: .stepCount,
                unit: HKUnit.count(),
                start: dayStart,
                end: dayEnd
            )

            // Skip days with minimal activity (less than 500 steps)
            guard steps >= 500 else { continue }

            // Skip days that have any formal HealthKit workouts recorded.
            // Those workouts are already imported by syncExerciseToCorData,
            // and their steps/distance/calories are included in the daily
            // aggregates, so creating a daily activity entry would duplicate them.
            let hasWorkoutOnDay = recentWorkouts.contains { workout in
                workout.startDate >= dayStart && workout.startDate < dayEnd
            }
            guard !hasWorkoutOnDay else { continue }

            let distanceKm = await fetchDailyStatistic(
                identifier: .distanceWalkingRunning,
                unit: HKUnit.meterUnit(with: .kilo),
                start: dayStart,
                end: dayEnd
            )

            let calories = await fetchDailyStatistic(
                identifier: .activeEnergyBurned,
                unit: HKUnit.kilocalorie(),
                start: dayStart,
                end: dayEnd
            )

            // Estimate walking minutes from steps (roughly 100 steps per minute of walking)
            let estimatedMinutes = steps / 100.0

            dailyDataList.append(DailyActivityData(
                date: dayStart,
                steps: steps,
                distanceKm: distanceKm,
                calories: calories,
                estimatedMinutes: estimatedMinutes
            ))
        }

        guard !dailyDataList.isEmpty else { return (0, 0) }

        let result = await Self.importDailyActivityToCoreData(dailyDataList: dailyDataList, context: context)
        if result.new < 0 {
            self.lastSyncError = "Failed to save daily activity data. Please try syncing again."
            return (new: 0, updated: 0)
        }
        return result
    }

    /// Imports daily activity data to CoreData (nonisolated to work with context.perform)
    /// Returns a tuple: (newCount, updatedCount)
    private static nonisolated func importDailyActivityToCoreData(dailyDataList: [DailyActivityData], context: NSManagedObjectContext) async -> (new: Int, updated: Int) {
        await withCheckedContinuation { continuation in
            context.perform {
                var newCount = 0
                var updatedCount = 0
                let calendar = Calendar.current

                for activityData in dailyDataList {
                    let dayEnd = calendar.date(byAdding: .day, value: 1, to: activityData.date) ?? activityData.date

                    // Check if we already have a "Daily Walking" entry for this date
                    let fetchRequest = NSFetchRequest<ExerciseSessionEntity>(
                        entityName: "ExerciseSessionEntity"
                    )
                    fetchRequest.predicate = NSPredicate(
                        format: "notes CONTAINS %@ AND startDate >= %@ AND startDate < %@",
                        "DailyActivity",
                        activityData.date as NSDate,
                        dayEnd as NSDate
                    )

                    do {
                        let existing = try context.fetch(fetchRequest)
                        if !existing.isEmpty {
                            // Already have this day's data — update with latest values
                            if let entity = existing.first {
                                entity.duration = activityData.estimatedMinutes
                                entity.caloriesBurned = activityData.calories
                                entity.distance = activityData.distanceKm
                                entity.notes = String(format: "DailyActivity | Steps: %.0f | Distance: %.2f km", activityData.steps, activityData.distanceKm)
                                // Shared intensity rule (same as manual entries and workouts)
                                entity.intensity = ExerciseSessionEntity.estimatedIntensity(
                                    type: "Walking", minutes: activityData.estimatedMinutes,
                                    distanceKm: activityData.distanceKm, calories: activityData.calories)
                                updatedCount += 1
                            }
                            continue
                        }
                    } catch {
                        #if DEBUG
                        print("Error checking for duplicate daily activity: \(error.localizedDescription)")
                        #endif
                        continue
                    }

                    // Create new ExerciseSessionEntity for this day's ambient walking activity
                    // (workout contributions already subtracted by the caller)
                    let entity = ExerciseSessionEntity(context: context)
                    entity.id = UUID()
                    entity.startDate = activityData.date
                    entity.endDate = dayEnd
                    entity.type = "Walking"
                    entity.duration = activityData.estimatedMinutes
                    entity.caloriesBurned = activityData.calories
                    entity.distance = activityData.distanceKm
                    entity.notes = String(format: "DailyActivity | Steps: %.0f | Distance: %.2f km", activityData.steps, activityData.distanceKm)

                    // Shared intensity rule (same as manual entries and workouts)
                    entity.intensity = ExerciseSessionEntity.estimatedIntensity(
                        type: "Walking", minutes: activityData.estimatedMinutes,
                        distanceKm: activityData.distanceKm, calories: activityData.calories)

                    newCount += 1
                }

                // Save to CoreData
                do {
                    try context.save()
                } catch {
                    continuation.resume(returning: (new: -1, updated: 0))
                    return
                }

                continuation.resume(returning: (new: newCount, updated: updatedCount))
            }
        }
    }

    // MARK: - Utility Methods

    /// Checks whether HealthKit is available on the current device.
    ///
    /// HealthKit is available on iPhone 6s and later with iOS 9.0 or later.
    /// It is not available on iPad or other devices.
    ///
    /// - Returns: True if HealthKit is available, false otherwise
    static func isHealthKitAvailable() -> Bool {
        return HKHealthStore.isHealthDataAvailable()
    }

    // MARK: - Weight (Body Mass) from HealthKit

    /// Typealias so call-sites that already use `HealthKitManager.WeightSample`
    /// continue to compile after the struct was promoted to top-level scope.
    typealias WeightSample = WeightSampleRecord

    /// Fetches body-mass samples from HealthKit for the specified number of days,
    /// thinned to at most one reading per week (the latest in each 7-day bucket).
    ///
    /// - Parameter days: How many days back to query (default 120 ≈ 4 months,
    ///   enough for a 3-month delta with margin).
    /// - Returns: Array of `WeightSample` sorted oldest → newest, ≤ ~17 entries
    ///   for a 120-day window.
    func fetchWeeklyWeights(days: Int = 120) async -> [WeightSample] {
        guard isAuthorized,
              let massType = HKQuantityType.quantityType(forIdentifier: .bodyMass)
        else { return [] }

        // Capture main-actor-isolated properties before entering nonisolated closures.
        let store = healthStore

        let calendar = Calendar.current
        let endDate = Date()
        guard let startDate = calendar.date(byAdding: .day, value: -days, to: endDate) else { return [] }

        let predicate = HKQuery.predicateForSamples(withStart: startDate, end: endDate, options: .strictStartDate)
        let sortByDate = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)

        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: massType,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [sortByDate]
            ) { _, samples, error in
                guard let samples = samples as? [HKQuantitySample], error == nil else {
                    continuation.resume(returning: [])
                    return
                }

                // Thin to one sample per ISO week (keep the latest in each week)
                var weekBuckets: [Int: WeightSample] = [:]  // weekOfYear*100+year → sample
                for sample in samples {
                    let comps = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: sample.startDate)
                    let key = (comps.yearForWeekOfYear ?? 0) * 100 + (comps.weekOfYear ?? 0)
                    let kg = sample.quantity.doubleValue(for: .gramUnit(with: .kilo))
                    // Keep the latest sample in each week bucket
                    weekBuckets[key] = WeightSample(date: sample.startDate, kilograms: kg)
                }

                let sorted = weekBuckets.values.sorted { $0.date < $1.date }
                continuation.resume(returning: sorted)
            }
            store.execute(query)
        }
    }
}

// MARK: - HKWorkoutActivityType Extension

extension HKWorkoutActivityType {
    /// Provides a human-readable description of the workout activity type
    var description: String {
        switch self {
        case .americanFootball:
            return "American Football"
        case .archery:
            return "Archery"
        case .australianFootball:
            return "Australian Football"
        case .badminton:
            return "Badminton"
        case .baseball:
            return "Baseball"
        case .basketball:
            return "Basketball"
        case .bowling:
            return "Bowling"
        case .boxing:
            return "Boxing"
        case .climbing:
            return "Climbing"
        case .cricket:
            return "Cricket"
        case .crossTraining:
            return "Cross Training"
        case .cycling:
            return "Cycling"
        case .dance:
            return "Dance"
        case .cardioDance:
            return "Dance Inspired Cardio"
        case .elliptical:
            return "Elliptical"
        case .equestrianSports:
            return "Equestrian Sports"
        case .fencing:
            return "Fencing"
        case .fishing:
            return "Fishing"
        case .functionalStrengthTraining:
            return "Functional Strength Training"
        case .golf:
            return "Golf"
        case .gymnastics:
            return "Gymnastics"
        case .handball:
            return "Handball"
        case .hiking:
            return "Hiking"
        case .hockey:
            return "Hockey"
        case .hunting:
            return "Hunting"
        case .lacrosse:
            return "Lacrosse"
        case .martialArts:
            return "Martial Arts"
        case .mindAndBody:
            return "Mind and Body"
        case .mixedMetabolicCardioTraining:
            return "Mixed Metabolic Cardio Training"
        case .paddleSports:
            return "Paddle Sports"
        case .play:
            return "Play"
        case .preparationAndRecovery:
            return "Preparation and Recovery"
        case .racquetball:
            return "Racquetball"
        case .rowing:
            return "Rowing"
        case .rugby:
            return "Rugby"
        case .running:
            return "Running"
        case .sailing:
            return "Sailing"
        case .skatingSports:
            return "Skating Sports"
        case .downhillSkiing:
            return "Skiing"
        case .snowboarding:
            return "Snowboarding"
        case .soccer:
            return "Soccer"
        case .softball:
            return "Softball"
        case .squash:
            return "Squash"
        case .stairClimbing:
            return "Stair Climbing"
        case .stepTraining:
            return "Step Training"
        case .surfingSports:
            return "Surfing Sports"
        case .swimming:
            return "Swimming"
        case .tableTennis:
            return "Table Tennis"
        case .tennis:
            return "Tennis"
        case .trackAndField:
            return "Track and Field"
        case .traditionalStrengthTraining:
            return "Traditional Strength Training"
        case .volleyball:
            return "Volleyball"
        case .walking:
            return "Walking"
        case .waterFitness:
            return "Water Fitness"
        case .waterPolo:
            return "Water Polo"
        case .waterSports:
            return "Water Sports"
        case .wrestling:
            return "Wrestling"
        case .yoga:
            return "Yoga"
        case .barre:
            return "Barre"
        case .coreTraining:
            return "Core Training"
        case .pilates:
            return "Pilates"
        case .socialDance:
            return "Social Dance"
        case .flexibility:
            return "Stretching"
        case .wheelchairWalkPace:
            return "Wheelchair Walk Pace"
        case .wheelchairRunPace:
            return "Wheelchair Run Pace"
        case .taiChi:
            return "Tai Chi"
        case .mixedCardio:
            return "Mixed Cardio"
        case .handCycling:
            return "Hand Cycling"
        default:
            return "Other"
        }
    }
}
