//
//  GlucoseMeterView.swift
//  DiabetesHbA1cPrediction
//
//  Live test / control screen for the direct Bluetooth glucose-meter collector
//  (GlucoseCollector). Lets the user connect to a standard-GLS meter such as the
//  Accu-Chek Guide Me, pull its stored readings over Bluetooth, and write them to
//  Apple Health — with no third-party bridge.
//
//  Pushed from CGMSetupView → "Direct Bluetooth" path. On first connect iOS shows
//  its own pairing dialog; this screen never handles the PIN.
//
//  NOTE: Bluetooth hardware is unavailable in the iOS Simulator, so a real end-to-end
//  test must be run on a physical iPhone with the meter nearby.
//

import SwiftUI

struct GlucoseMeterView: View {

    @StateObject private var collector = GlucoseCollector()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                headerCard
                statusCard
                if let reading = collector.lastReading {
                    readingCard(reading)
                }
                controls
                disclaimer
                Spacer(minLength: 24)
            }
            .padding(.horizontal)
            .padding(.top, 8)
        }
        .navigationTitle("Bluetooth Meter")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // Ask for HealthKit write access up front so the first reading can be saved.
            await collector.requestHealthKitAuthorization()
        }
        .onDisappear {
            collector.stop()
        }
    }

    // MARK: - Header

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.title3)
                    .foregroundColor(.blue)
                Text("Direct meter connection")
                    .font(.headline)
            }
            Text("Connect to a Bluetooth blood glucose meter (such as the Accu-Chek Guide Me) and import its stored readings straight into Diabetes Feast and Apple Health — no other app required.")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGray6))
        .cornerRadius(12)
    }

    // MARK: - Status

    private var statusCard: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill((collector.isConnected ? Color.green : Color.gray).opacity(0.15))
                    .frame(width: 40, height: 40)
                Image(systemName: collector.isConnected ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                    .font(.system(size: 18))
                    .foregroundColor(collector.isConnected ? .green : .gray)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(collector.isConnected ? "Connected" : "Not connected")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text(LocalizedStringKey(collector.statusMessage))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding()
        .background(Color(.systemBackground))
        .cornerRadius(12)
        .shadow(color: Color.black.opacity(0.06), radius: 4, x: 0, y: 2)
    }

    // MARK: - Latest reading

    private func readingCard(_ reading: GlucoseReading) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Latest reading")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)
                .textCase(.uppercase)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(Int(reading.milligramsPerDeciliter))")
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .foregroundColor(.primary)
                Text("mg/dL")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Text(reading.date, format: .dateTime.year().month().day().hour().minute())
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.07))
        .cornerRadius(12)
    }

    // MARK: - Controls

    private var controls: some View {
        VStack(spacing: 12) {
            Button {
                collector.start()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                    Text("Scan & Connect")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding()
                .background(Color.blue)
                .foregroundStyle(.white)
                .clipShape(Capsule())
            }
            .disabled(collector.isConnected)

            Button {
                collector.stop()
            } label: {
                Text("Disconnect")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color(.systemGray5))
                    .foregroundStyle(collector.isConnected ? Color.red : Color.secondary)
                    .clipShape(Capsule())
            }
            .disabled(!collector.isConnected)
        }
    }

    // MARK: - Disclaimer

    private var disclaimer: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .frame(width: 18)
                .padding(.top, 1)
            Text("Bluetooth is unavailable in the iOS Simulator — run this on your iPhone with the meter switched on and nearby. On first connect, iOS will show its own pairing request.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(Color.secondary.opacity(0.07))
        .cornerRadius(8)
    }
}

// MARK: - Preview

#Preview {
    NavigationStack {
        GlucoseMeterView()
    }
}
