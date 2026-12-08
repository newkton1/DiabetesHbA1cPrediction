//
//  MeterConnectPopover.swift
//  DiabetesHbA1cPrediction
//
//  Compact pop-over for taking a reading from a Bluetooth blood-glucose meter
//  (Accu-Chek Guide Me and other standard-GLS meters) straight from the Glucose
//  toolbar. This is the quick "grab my latest reading" surface.
//
//  It is deliberately separate from (and lighter than) GlucoseMeterView, which is
//  reached from CGM Setup and also exposes the raw BLE connection log for debugging.
//  Connecting here writes the reading to Apple Health and auto-imports it to the
//  Glucose chart/list (handled inside GlucoseCollector).
//

import SwiftUI

struct MeterConnectPopover: View {

    @StateObject private var collector = GlucoseCollector()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 8) {
                BluetoothRune()
                    .stroke(Color.indigo, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    .frame(width: 11, height: 18)
                Text("Bluetooth Glucometer")
                    .font(.headline)
                Spacer()
            }

            // Connection status
            HStack(spacing: 8) {
                Circle()
                    .fill(collector.isConnected ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text(LocalizedStringKey(collector.statusMessage))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            // Latest reading (appears once a record is pulled)
            if let reading = collector.lastReading {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(Int(reading.milligramsPerDeciliter))")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundColor(.primary)
                    Text("mg/dL")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(reading.date, format: .dateTime.hour().minute())
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 2)
            }

            // Primary action
            Button {
                if collector.isConnected {
                    collector.stop()
                } else {
                    collector.start()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: collector.isConnected ? "xmark.circle" : "magnifyingglass")
                    Text(collector.isConnected ? "Disconnect" : "Scan & Connect")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(collector.isConnected ? Color(.systemGray5) : Color.indigo)
                .foregroundStyle(collector.isConnected ? Color.red : Color.white)
                .clipShape(Capsule())
            }

            Text("Switch your meter on and take a reading, then tap Scan & Connect. iOS handles pairing — your reading is saved to Apple Health and added to the chart automatically.")
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .frame(width: 300)
        .task {
            await collector.requestHealthKitAuthorization()
        }
        .onDisappear {
            collector.stop()
        }
    }
}

#Preview {
    MeterConnectPopover()
}
