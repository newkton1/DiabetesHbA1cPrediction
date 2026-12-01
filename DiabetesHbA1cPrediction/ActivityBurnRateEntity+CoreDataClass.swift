//
//  ActivityBurnRateEntity+CoreDataClass.swift
//  DiabetesHbA1cPrediction
//
//  Stores one qualifying workout session's observed glucose burn rate.
//  BurnRateStore aggregates these records (rolling window of 20 per
//  activity+zone) to compute the personalised mg/dL-per-minute rate used
//  by the What If? calculator in SimilarImpactView and MealBuilderView.
//
//  Spec reference: DiabetesFeast v3.0 — Section 10 (Data Model)
//

import Foundation
import CoreData

@objc(ActivityBurnRateEntity)
public class ActivityBurnRateEntity: NSManagedObject {
}
