import Combine
import SwiftUI
import HealthKit

// MARK: - UserDefaults Keys

private enum FingerstickKeys {
    static let enabled = "fingerstickHealthKitExportEnabled"
    static let consented = "fingerstickHealthKitWriteConsented"
}

// MARK: - FingerstickHealthKitManager

/// Manages the UserDefaults state for the fingerstick HealthKit write feature.
/// Separate from HealthKitManager to keep write-permission state self-contained.
class FingerstickHealthKitManager: ObservableObject {

    static let shared = FingerstickHealthKitManager()

    /// Whether the user has enabled the fingerstick → Apple Health write feature.
    /// Setting this to false also clears consent so the sheet re-appears on re-enable.
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: FingerstickKeys.enabled)
            if !isEnabled {
                // Revoke consent so the sheet shows again on re-enable
                UserDefaults.standard.set(false, forKey: FingerstickKeys.consented)
            }
        }
    }

    /// Whether the user has explicitly consented to this feature in the current
    /// enabled session. Reset whenever isEnabled goes false.
    var hasConsented: Bool {
        UserDefaults.standard.bool(forKey: FingerstickKeys.consented)
    }

    func recordConsent() {
        UserDefaults.standard.set(true, forKey: FingerstickKeys.consented)
    }

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: FingerstickKeys.enabled)
    }
}

// MARK: - JSON Import Models

struct DiabetesFeastExport: Codable {
    let glucoseReadings: [FingerstickGlucoseReading]
}

struct FingerstickGlucoseReading: Codable {
    let id: String
    let source: String
    let timestamp: Date
    let unit: String
    let value: Double
    let trend: String?
}

// MARK: - HealthKitManager extension: Fingerstick Write

extension HealthKitManager {

    /// Imports Manual Finger Stick readings from a Diabetes Feast JSON export
    /// into Apple Health. Skips readings already written to HealthKit.
    func importFingerstickReadings(from url: URL) async throws -> (imported: Int, skipped: Int) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let data = try Data(contentsOf: url)
        let export = try decoder.decode(DiabetesFeastExport.self, from: data)

        let fingerstickReadings = export.glucoseReadings.filter {
            $0.source == "Manual Finger Stick" && $0.unit == "mg/dL"
        }

        guard !fingerstickReadings.isEmpty else {
            return (imported: 0, skipped: 0)
        }

        guard let glucoseType = HKQuantityType.quantityType(forIdentifier: .bloodGlucose) else {
            throw FingerstickImportError.healthKitUnavailable
        }
        let mgdL = HKUnit(from: "mg/dL")

        var imported = 0
        var skipped = 0

        for reading in fingerstickReadings {
            // Duplicate check: 1-second window around the original timestamp
            let predicate = HKQuery.predicateForSamples(
                withStart: reading.timestamp,
                end: reading.timestamp.addingTimeInterval(1),
                options: .strictStartDate
            )

            let existing = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[HKSample], Error>) in
                let query = HKSampleQuery(
                    sampleType: glucoseType,
                    predicate: predicate,
                    limit: 1,
                    sortDescriptors: nil
                ) { _, samples, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: samples ?? []) }
                }
                self.healthStore.execute(query)
            }

            guard existing.isEmpty else {
                skipped += 1
                continue
            }

            let quantity = HKQuantity(unit: mgdL, doubleValue: reading.value)
            let metadata: [String: Any] = [
                HKMetadataKeyExternalUUID: reading.id,
                "DiabetesFeastSource": reading.source
            ]
            let sample = HKQuantitySample(
                type: glucoseType,
                quantity: quantity,
                start: reading.timestamp,
                end: reading.timestamp,
                metadata: metadata
            )

            try await healthStore.save(sample)
            imported += 1
        }

        return (imported, skipped)
    }

    /// Deletes all blood glucose samples previously written by this feature
    /// (identified by the custom DiabetesFeastSource metadata key).
    func deleteFingerstickSamplesFromHealthKit() async throws -> Int {
        guard let glucoseType = HKQuantityType.quantityType(forIdentifier: .bloodGlucose) else { return 0 }

        let predicate = HKQuery.predicateForObjects(
            withMetadataKey: "DiabetesFeastSource",
            allowedValues: ["Manual Finger Stick"]
        )

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: glucoseType,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: nil
            ) { _, samples, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let toDelete = samples ?? []
                guard !toDelete.isEmpty else {
                    continuation.resume(returning: 0)
                    return
                }
                self.healthStore.delete(toDelete) { success, deleteError in
                    if let deleteError {
                        continuation.resume(throwing: deleteError)
                    } else {
                        continuation.resume(returning: toDelete.count)
                    }
                }
            }
            self.healthStore.execute(query)
        }
    }
}

enum FingerstickImportError: LocalizedError {
    case healthKitUnavailable

    var errorDescription: String? {
        switch self {
        case .healthKitUnavailable:
            return "HealthKit is not available on this device."
        }
    }
}

// MARK: - FingerstickSettingsRow

/// A Toggle row for the Settings section in UserProfileView.
/// Manages the consent sheet, file picker, result banner, and revoke flow.
struct FingerstickSettingsRow: View {

    @StateObject private var manager = FingerstickHealthKitManager.shared
    @EnvironmentObject private var healthKitManager: HealthKitManager

    // Sheet / alert state
    @State private var showConsentSheet = false
    @State private var showFilePicker = false
    @State private var showRevokeConfirmation = false
    @State private var showRevokeDeletePrompt = false

    // Result banner
    @State private var bannerMessage: String? = nil
    @State private var bannerIsError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Toggle(isOn: Binding(
                get: { manager.isEnabled },
                set: { newValue in
                    if newValue {
                        // Always show consent sheet when turning ON
                        showConsentSheet = true
                    } else {
                        // Confirm revocation
                        showRevokeConfirmation = true
                    }
                }
            )) {
                Label("Fingerstick → Apple Health", systemImage: "drop.fill")
            }

            if manager.isEnabled {
                Button(action: { showFilePicker = true }) {
                    Label("Import from JSON Export…", systemImage: "square.and.arrow.down")
                        .font(.subheadline)
                        .foregroundColor(.accentColor)
                }
                .padding(.top, 6)
            }

            if let message = bannerMessage {
                HStack(spacing: 6) {
                    Image(systemName: bannerIsError ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundColor(bannerIsError ? .red : .green)
                    Text(message)
                        .font(.caption)
                        .foregroundColor(bannerIsError ? .red : .primary)
                }
                .padding(.top, 6)
            }
        }
        // MARK: Consent Sheet
        .sheet(isPresented: $showConsentSheet) {
            FingerstickConsentSheet(
                onEnable: {
                    manager.recordConsent()
                    manager.isEnabled = true
                },
                onCancel: {
                    // Toggle stays OFF — no state change needed
                }
            )
        }
        // MARK: File Picker
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { @MainActor in
                    await runImport(from: url)
                }
            case .failure(let error):
                showBanner("Could not open file: \(error.localizedDescription)", isError: true)
            }
        }
        // MARK: Revoke Confirmation
        .confirmationDialog(
            "Turn off Fingerstick → Apple Health?",
            isPresented: $showRevokeConfirmation,
            titleVisibility: .visible
        ) {
            Button("Turn Off", role: .destructive) {
                manager.isEnabled = false
                showRevokeDeletePrompt = true
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Your consent will be cleared. The next time you enable this, you will need to agree again.")
        }
        // MARK: Offer to delete previously written samples
        .confirmationDialog(
            "Remove previously imported readings from Apple Health?",
            isPresented: $showRevokeDeletePrompt,
            titleVisibility: .visible
        ) {
            Button("Remove from Apple Health", role: .destructive) {
                Task { @MainActor in
                    await deletePreviousSamples()
                }
            }
            Button("Keep in Apple Health", role: .cancel) { }
        } message: {
            Text("Diabetes Feast can remove the fingerstick readings it previously wrote to Apple Health. Readings added by other apps are not affected.")
        }
    }

    // MARK: - Private Helpers

    private func runImport(from url: URL) async {
        do {
            // Security-scoped resource access required for file picker results
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }

            let result = try await HealthKitManager.shared.importFingerstickReadings(from: url)
            if result.imported == 0 && result.skipped == 0 {
                showBanner("No Manual Finger Stick readings found in this file.", isError: false)
            } else if result.imported == 0 {
                showBanner("All \(result.skipped) readings already in Apple Health — nothing new to import.", isError: false)
            } else {
                let skipNote = result.skipped > 0 ? ", \(result.skipped) already present" : ""
                showBanner("\(result.imported) reading\(result.imported == 1 ? "" : "s") imported to Apple Health\(skipNote).", isError: false)
            }
        } catch {
            showBanner("Import failed: \(error.localizedDescription)", isError: true)
        }
    }

    private func deletePreviousSamples() async {
        do {
            let count = try await HealthKitManager.shared.deleteFingerstickSamplesFromHealthKit()
            if count > 0 {
                showBanner("\(count) reading\(count == 1 ? "" : "s") removed from Apple Health.", isError: false)
            }
        } catch {
            showBanner("Could not remove readings: \(error.localizedDescription)", isError: true)
        }
    }

    private func showBanner(_ message: String, isError: Bool) {
        bannerMessage = message
        bannerIsError = isError
        // Auto-dismiss after 6 seconds
        Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            await MainActor.run {
                if bannerMessage == message { bannerMessage = nil }
            }
        }
    }
}

// MARK: - FingerstickConsentSheet

private struct FingerstickConsentSheet: View {

    let onEnable: () -> Void
    let onCancel: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {

                Image(systemName: "drop.circle.fill")
                    .font(.system(size: 56))
                    .foregroundColor(.accentColor)
                    .padding(.top, 32)

                VStack(spacing: 12) {
                    Text("Write Fingerstick Readings to Apple Health")
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)

                    Text("This feature will write your manually entered fingerstick blood glucose readings to Apple Health.")
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)

                    Divider()
                        .padding(.vertical, 4)

                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundColor(.orange)
                            .font(.title3)
                        Text("**This is the only data Diabetes Feast ever writes to Apple Health.** All other app data remains stored exclusively on your iPhone.")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding()
                    .background(Color(.systemOrange).opacity(0.08))
                    .cornerRadius(10)

                    Text("Apple Health's permission screen will appear next. You can revoke this feature at any time in Settings.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                }
                .padding(.horizontal)

                Spacer()

                VStack(spacing: 12) {
                    Button(action: {
                        onEnable()
                        dismiss()
                    }) {
                        Text("Enable")
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.accentColor)
                            .foregroundColor(.white)
                            .cornerRadius(12)
                    }

                    Button(action: {
                        dismiss()
                        onCancel()
                    }) {
                        Text("Cancel")
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color(.systemGray5))
                            .foregroundColor(.primary)
                            .cornerRadius(12)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 32)
            }
            .navigationBarHidden(true)
        }
    }
}
