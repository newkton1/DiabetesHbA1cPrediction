//
//  GlucoseCollector.swift
//  DiabetesHbA1cPrediction
//
//  Direct Bluetooth collector for the Accu-Chek Guide Me (and any meter that
//  exposes the standard Bluetooth Glucose Service, 0x1808). Reads finger-stick
//  readings over BLE and writes them to Apple Health — no third-party bridge
//  (mySugr) required.
//
//  Validated 2026-12-08 against a real Guide Me:
//    • Service 0x1808 with 0x2A18 (measurement, notify) and 0x2A52 (RACP, write+indicate)
//    • RACP returns spec-correct responses (0x05 count, 0x06 response-code)
//    • iOS performs bonding (PIN) automatically on first subscribe to 0x2A18 —
//      this class never sees or handles the passkey.
//    • A 149 mg/dL reading decoded exactly from 0x2A18 bytes 0B0200EA070C0804300920 0295B0F80000
//      (SFLOAT 0xB095 = 149×10⁻⁵ kg/L = 149 mg/dL; time offset +544 min = JST).
//
//  NOTE: this is a feature scaffold on branch feature/glucose-ble. Still to do:
//    • validate the bond actually persists across reconnects (LightBlue re-pairs; a
//      retained peripheral + state restoration should not)
//    • Current Time Service (0x2A2B) write to keep the meter clock synced
//    • UI wiring + settings toggle, and background-sync hardening
//
//  Info.plist / capability requirements (runtime, not needed to compile):
//    • NSBluetoothAlwaysUsageDescription
//    • UIBackgroundModes → bluetooth-central  (for background sync)
//    • HealthKit capability + NSHealthUpdateUsageDescription (app already uses HealthKit)
//

import Foundation
import Combine
import CoreBluetooth
import HealthKit
import os

// MARK: - GATT UUIDs (standard Bluetooth Glucose Service)

private enum GLS {
    static let service     = CBUUID(string: "1808")  // Glucose Service
    static let measurement = CBUUID(string: "2A18")  // Glucose Measurement — notify
    static let context     = CBUUID(string: "2A34")  // Glucose Measurement Context — notify (optional)
    static let racp        = CBUUID(string: "2A52")  // Record Access Control Point — write + indicate
}

// MARK: - Model

struct GlucoseReading: Identifiable, Equatable {
    let id = UUID()
    let sequence: UInt16
    let milligramsPerDeciliter: Double
    let date: Date
}

// MARK: - Collector

/// Scans for, connects to, and pulls stored records from a standard-GLS glucose
/// meter, then writes each reading to HealthKit.
///
/// Lifecycle: create once, `await requestHealthKitAuthorization()`, then `start()`.
/// iOS presents its own pairing dialog the first time the encrypted Glucose
/// Measurement characteristic is subscribed — this class never touches the PIN.
@MainActor
final class GlucoseCollector: NSObject, ObservableObject {

    // Observable state for UI binding.
    @Published private(set) var isConnected = false
    @Published private(set) var lastReading: GlucoseReading?
    @Published private(set) var statusMessage = "Idle"

    private var central: CBCentralManager!
    private var meter: CBPeripheral?
    private var racpChar: CBCharacteristic?

    private let healthStore = HKHealthStore()
    private let log = Logger(subsystem: "com.diabetesfeastjp.DiabetesFeast",
                             category: "GlucoseCollector")

    /// Highest sequence number already imported, so we only pull *new* records.
    private var lastSyncedSequence: UInt16 {
        get { UInt16(truncatingIfNeeded: UserDefaults.standard.integer(forKey: Self.seqKey)) }
        set { UserDefaults.standard.set(Int(newValue), forKey: Self.seqKey) }
    }
    private static let seqKey = "glucoseCollector.lastSequence"
    private static let restoreID = "com.diabetesfeastjp.DiabetesFeast.glucoseCentral"

    override init() {
        super.init()
        central = CBCentralManager(
            delegate: self,
            queue: nil, // main queue → delegate callbacks land on the main actor
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID]
        )
    }

    // MARK: Public API

    func start() {
        guard central.state == .poweredOn else {
            statusMessage = "Bluetooth not ready"
            return
        }
        statusMessage = "Scanning…"
        central.scanForPeripherals(withServices: [GLS.service])
    }

    func stop() {
        central.stopScan()
        if let meter { central.cancelPeripheralConnection(meter) }
    }

    func requestHealthKitAuthorization() async {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        let bg = HKQuantityType(.bloodGlucose)
        do {
            try await healthStore.requestAuthorization(toShare: [bg], read: [bg])
        } catch {
            log.error("HealthKit auth failed: \(error.localizedDescription)")
        }
    }

    // MARK: RACP

    /// Request every stored record newer than what we've already imported.
    /// First run (sequence 0) pulls *all* records; afterwards pulls "sequence ≥ N".
    private func requestNewRecords() {
        guard let meter, let racpChar else { return }
        let next = lastSyncedSequence &+ 1
        let command: [UInt8] = lastSyncedSequence == 0
            ? [0x01, 0x01]                                              // Report all stored records
            : [0x01, 0x03, UInt8(next & 0xFF), UInt8(next >> 8)]        // Report records, seq ≥ next
        meter.writeValue(Data(command), for: racpChar, type: .withResponse)
    }
}

// MARK: - CBCentralManagerDelegate

extension GlucoseCollector: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            start()
        } else {
            isConnected = false
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        // Reattach to a peripheral iOS reconnected for us in the background.
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           let restored = peripherals.first {
            meter = restored
            restored.delegate = self
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        central.stopScan()
        meter = peripheral
        peripheral.delegate = self
        statusMessage = "Connecting…"
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        isConnected = true
        statusMessage = "Discovering services…"
        peripheral.discoverServices([GLS.service])
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        isConnected = false
        statusMessage = "Disconnected"
    }
}

// MARK: - CBPeripheralDelegate

extension GlucoseCollector: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == GLS.service }) else { return }
        peripheral.discoverCharacteristics([GLS.measurement, GLS.context, GLS.racp], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case GLS.measurement, GLS.context:
                // Subscribing to the encrypted measurement triggers iOS's pairing dialog on first use.
                peripheral.setNotifyValue(true, for: characteristic)
            case GLS.racp:
                racpChar = characteristic
                peripheral.setNotifyValue(true, for: characteristic) // indications
            default:
                break
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        // Drive RACP only once its indications are enabled (measurement must be subscribed first).
        if characteristic.uuid == GLS.racp, characteristic.isNotifying {
            statusMessage = "Fetching records…"
            requestNewRecords()
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard let data = characteristic.value else { return }
        switch characteristic.uuid {
        case GLS.measurement:
            if let reading = Self.parseMeasurement(data) {
                lastReading = reading
                lastSyncedSequence = max(lastSyncedSequence, reading.sequence)
                writeToHealthKit(reading)
                statusMessage = "Read \(Int(reading.milligramsPerDeciliter)) mg/dL"
            }
        case GLS.racp:
            // Response Code: [0x06, operator, requestOpCode, responseCodeValue]
            //   0x01 = success, 0x06 = no records found.
            if data.count >= 4 {
                statusMessage = (data[3] == 0x01) ? "Sync complete" : "No new records"
            }
        default:
            break
        }
    }
}

// MARK: - Parsing

extension GlucoseCollector {

    /// Parse a Glucose Measurement (0x2A18) payload into mg/dL + local date.
    static func parseMeasurement(_ d: Data) -> GlucoseReading? {
        let b = [UInt8](d)
        guard b.count >= 10 else { return nil }

        let flags = b[0]
        let timeOffsetPresent    = flags & 0x01 != 0
        let concentrationPresent = flags & 0x02 != 0
        let unitsAreMolPerL      = flags & 0x04 != 0  // 0 = kg/L (mg/dL family)

        let sequence = UInt16(b[1]) | (UInt16(b[2]) << 8)

        // Base time (bytes 3..9): year(LE), month, day, hour, minute, second — stored ~UTC.
        var components = DateComponents()
        components.year   = Int(b[3]) | (Int(b[4]) << 8)
        components.month  = Int(b[5]); components.day = Int(b[6])
        components.hour   = Int(b[7]); components.minute = Int(b[8]); components.second = Int(b[9])

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        components.timeZone = calendar.timeZone
        guard var date = calendar.date(from: components) else { return nil }

        var index = 10
        if timeOffsetPresent, b.count >= index + 2 {
            // Signed minutes; user-facing time = base + offset (e.g. +540 for JST).
            let offset = Int16(bitPattern: UInt16(b[index]) | (UInt16(b[index + 1]) << 8))
            date = date.addingTimeInterval(Double(offset) * 60)
            index += 2
        }

        guard concentrationPresent, b.count >= index + 2 else { return nil }
        let raw = UInt16(b[index]) | (UInt16(b[index + 1]) << 8)
        let concentration = sfloat(raw)

        // kg/L → mg/dL = ×100_000. mol/L path (defensive; Guide Me reports kg/L):
        // mol/L → mg/dL for glucose ≈ ×18_015.
        let mgdl = unitsAreMolPerL ? concentration * 18_015 : concentration * 100_000
        return GlucoseReading(sequence: sequence,
                              milligramsPerDeciliter: mgdl.rounded(),
                              date: date)
    }

    /// IEEE-11073 16-bit SFLOAT: 4-bit signed exponent (high nibble) + 12-bit signed mantissa.
    static func sfloat(_ raw: UInt16) -> Double {
        var mantissa = Int(raw & 0x0FFF)
        var exponent = Int(raw >> 12)
        if mantissa >= 0x0800 { mantissa -= 0x1000 }
        if exponent >= 0x0008 { exponent -= 0x0010 }
        return Double(mantissa) * pow(10.0, Double(exponent))
    }
}

// MARK: - HealthKit

extension GlucoseCollector {

    func writeToHealthKit(_ reading: GlucoseReading) {
        let type = HKQuantityType(.bloodGlucose)
        let unit = HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci)) // mg/dL
        let quantity = HKQuantity(unit: unit, doubleValue: reading.milligramsPerDeciliter)
        let sample = HKQuantitySample(type: type, quantity: quantity,
                                      start: reading.date, end: reading.date)
        healthStore.save(sample) { [log] success, error in
            if let error {
                log.error("HealthKit save failed: \(error.localizedDescription)")
            }
        }
    }
}
