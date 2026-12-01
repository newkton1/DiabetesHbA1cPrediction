//
//  ActivityBurnRateEntity+CoreDataProperties.swift
//  DiabetesHbA1cPrediction
//
//  Properties for one qualifying workout session used to build the
//  personalised burn-rate profile.
//
//  Integer encodings
//  -----------------
//  activityType   : HKWorkoutActivityType.rawValue (UInt → stored as Int32)
//  heartRateZone  : 1 = low (<60 % HRmax), 2 = moderate (60–80 %), 3 = high (>80 %)
//  speedBin       : 0 = N/A (non-distance activity or zone-only Tier-1 path)
//                   1 = slow  (<6 km/h walk / <9 km/h run / <15 km/h cycle)
//                   2 = medium (6–8 km/h / 9–12 km/h / 15–25 km/h)
//                   3 = fast  (>8 km/h / >12 km/h / >25 km/h)
//  glucoseSource  : 0 = CGM (continuous), 1 = manual finger-stick, 2 = estimated
//

import Foundation
import CoreData

extension ActivityBurnRateEntity {

    @nonobjc public class func fetchRequest() -> NSFetchRequest<ActivityBurnRateEntity> {
        return NSFetchRequest<ActivityBurnRateEntity>(entityName: "ActivityBurnRate")
    }

    // --- Primary key ---
    @NSManaged public var id: UUID?

    // --- Activity classification (Spec §4 / §5) ---

    /// HKWorkoutActivityType.rawValue — identifies the exercise modality.
    @NSManaged public var activityType: Int32

    /// HR-zone tier (1 low / 2 moderate / 3 high).
    @NSManaged public var heartRateZone: Int16

    /// Speed bin for distance activities; 0 for non-distance modalities.
    @NSManaged public var speedBin: Int16

    /// Mean speed during this session in km/h (0 when not applicable).
    @NSManaged public var averageSpeedKmh: Double

    // --- Observed glucose response (Spec §3) ---

    /// Glucose at workout start in mg/dL.
    @NSManaged public var startGlucose: Double

    /// Glucose at workout end (or 30 min post, if workout < 20 min) in mg/dL.
    @NSManaged public var endGlucose: Double

    /// Computed burn rate = (startGlucose − endGlucose) / durationMinutes  [mg/dL/min].
    /// Stored rather than re-derived so the median calculation is a pure sort + pick.
    @NSManaged public var burnRate: Double

    // --- Session metadata ---

    /// Total active workout duration in minutes.
    @NSManaged public var durationMinutes: Double

    /// Start date/time of the workout (used for rolling-window cutoff).
    @NSManaged public var sessionDate: Date?

    // --- Glucose source reliability flags (Spec §6) ---

    /// Source of the start-glucose reading (0 = CGM, 1 = finger-stick, 2 = estimated).
    @NSManaged public var glucoseSourceStart: Int16

    /// Source of the end-glucose reading (0 = CGM, 1 = finger-stick, 2 = estimated).
    @NSManaged public var glucoseSourceEnd: Int16
}

extension ActivityBurnRateEntity: Identifiable {
}
