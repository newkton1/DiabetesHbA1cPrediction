//
//  SelectedFoodRow.swift
//  DiabetesHbA1cPrediction
//
//  Row component for displaying a selected food item with quantity controls
//

import SwiftUI

/// Row view for displaying a selected food item with quantity adjustment controls
struct SelectedFoodRow: View {
    let selectedFood: SelectedFoodItem
    let onIncrement: () -> Void
    let onDecrement: () -> Void
    let onDelete: () -> Void

    /// Whether the quantity is at the minimum allowed value (0.25)
    private var isAtMin: Bool {
        selectedFood.quantity <= 0.25 + 0.01
    }

    /// Whether the quantity is at the maximum allowed value (4.0)
    private var isAtMax: Bool {
        selectedFood.quantity >= 4.0 - 0.01
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Food info
            VStack(alignment: .leading, spacing: 4) {
                Text(selectedFood.foodItem.name)
                    .font(.headline)

                HStack(spacing: 8) {
                    // Reuses the same "%lld g carbs" / "%lld cal" catalog keys
                    // already translated and in use elsewhere (e.g. the food
                    // search selected-count banner) — this row was building
                    // the equivalent text via plain interpolation instead,
                    // which can never localize.
                    Text(String(format: NSLocalizedString("%lld g carbs", comment: ""), Int64(selectedFood.totalCarbs)))
                        .font(.caption)
                        .foregroundColor(.orange)

                    Text(String(format: NSLocalizedString("%lld cal", comment: ""), Int64(selectedFood.totalCalories)))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Text(String(format: NSLocalizedString("%@ %@ per serving", comment: ""),
                            String(format: "%.1f", selectedFood.foodItem.servingSize),
                            NSLocalizedString(selectedFood.foodItem.servingUnit, comment: "")))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            // Quantity stepper with fractional support
            Stepper(
                onIncrement: isAtMax ? nil : onIncrement,
                onDecrement: isAtMin ? nil : onDecrement
            ) {
                Text(String(format: NSLocalizedString("%@ serving", comment: ""), ServingFormatter.displayString(for: selectedFood.quantity)))
                    .font(.body)
                    .fontWeight(.semibold)
            }
        }
        .padding(.vertical, 8)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive, action: onDelete) {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private static let thousandsFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        return f
    }()

    /// Format number: only use comma separator for values >= 10,000
    private func formatNumber(_ value: Int) -> String {
        if value >= 10000 {
            return Self.thousandsFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
        }
        return "\(value)"
    }
}

/// Compact version for summary displays
struct SelectedFoodCompactRow: View {
    let selectedFood: SelectedFoodItem
    
    var body: some View {
        HStack {
            Text(selectedFood.foodItem.name)
                .font(.subheadline)
            
            Spacer()
            
            Text(ServingFormatter.displayString(for: selectedFood.quantity))
                .font(.caption)
                .foregroundColor(.secondary)
            
            Text("\(Int(selectedFood.totalCarbs)) g")
                .font(.caption)
                .fontWeight(.medium)
                .foregroundColor(.orange)
        }
    }
}

#Preview {
    let sampleFood = FoodItem(
        name: "White Rice",
        category: "Grains & Cereals",
        servingSize: 1,
        servingUnit: "cup cooked",
        calories: 206,
        carbohydrates: 45,
        protein: 4.3,
        fat: 0.4,
        fiber: 0.6,
        glycemicIndex: 73
    )
    let selectedFood = SelectedFoodItem(foodItem: sampleFood, quantity: 2)
    
    return List {
        SelectedFoodRow(
            selectedFood: selectedFood,
            onIncrement: {},
            onDecrement: {},
            onDelete: {}
        )
    }
}
