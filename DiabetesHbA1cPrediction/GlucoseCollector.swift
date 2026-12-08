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
import CoreData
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
    /// Timestamped trace of the BLE session, shown in the test UI for on-device debugging.
    @Published private(set) var events: [String] = []

    private var central: CBCentralManager!
    private var meter: CBPeripheral?
    private var racpChar: CBCharacteristic?

    // The record fetch is started only once BOTH the Glucose Measurement notifications
    // and the RACP indications are confirmed enabled. Writing the RACP request before
    // 0x2A18 is subscribed leaves the meter with nowhere to send readings.
    private var measurementReady = false
    private var racpReady = false
    private var fetchStarted = false

    /// A pending direct-reconnect; after a timeout we also start a scan as a fallback.
    private var connectTimeoutTask: Task<Void, Never>?

    /// Debounced import of just-written readings into Core Data (see scheduleAppSync).
    private var appSyncTask: Task<Void, Never>?

    private let healthStore = HKHealthStore()
    private let log = Logger(subsystem: "com.diabetesfeastjp.DiabetesFeast",
                             category: "GlucoseCollector")

    private static let eventTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    /// Append a timestamped line to the on-screen trace (and os_log).
    private func note(_ message: String) {
        events.append("\(Self.eventTimeFormatter.string(from: Date()))  \(message)")
        if events.count > 300 { events.removeFirst(events.count - 300) }
        log.debug("\(message, privacy: .public)")
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }

    /// Highest sequence number already imported, so we only pull *new* records.
    private var lastSyncedSequence: UInt16 {
        get { UInt16(truncatingIfNeeded: UserDefaults.standard.integer(forKey: Self.seqKey)) }
        set { UserDefaults.standard.set(Int(newValue), forKey: Self.seqKey) }
    }
    private static let seqKey = "glucoseCollector.lastSequence"
    private static let meterIDKey = "glucoseCollector.meterID"
    private static let restoreID = "com.diabetesfeastjp.DiabetesFeast.glucoseCentral"

    /// The bonded meter's peripheral identifier, persisted so we can reconnect directly
    /// (retrievePeripherals + connect) instead of scanning — which this meter only answers
    /// while in pairing mode.
    private var savedMeterID: UUID? {
        get { UserDefaults.standard.string(forKey: Self.meterIDKey).flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: Self.meterIDKey) }
    }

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
            note("Cannot start — Bluetooth state is \(central.state.rawValue) (5 = poweredOn)")
            return
        }
        measurementReady = false
        racpReady = false
        fetchStarted = false

        // Prefer a direct reconnect to the already-bonded meter: iOS holds a pending
        // connection and links up the moment the meter next advertises (e.g. when you take
        // a reading) — no pairing mode, no scan. Fall back to scanning if we have no saved
        // meter or it can't be retrieved.
        if let saved = savedMeterID,
           let known = central.retrieveConnectedPeripherals(withServices: [GLS.service])
                .first(where: { $0.identifier == saved })
                ?? central.retrievePeripherals(withIdentifiers: [saved]).first {
            meter = known
            known.delegate = self
            statusMessage = "Reconnecting…"
            note("Reconnecting to saved meter \(saved.uuidString) by identifier")
            central.connect(known)
            startConnectTimeout()
            return
        }

        beginScan()
    }

    private func beginScan() {
        statusMessage = "Scanning…"
        note("Scanning for Glucose Service 0x1808…")
        central.scanForPeripherals(withServices: [GLS.service])
    }

    /// If a direct reconnect hasn't landed shortly (meter asleep or identifier stale),
    /// also start scanning so we still find it — the pending connect stays live too.
    private func startConnectTimeout() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, !Task.isCancelled, !self.isConnected else { return }
            self.note("Direct reconnect still pending → scanning as well")
            self.beginScan()
        }
    }

    func stop() {
        connectTimeoutTask?.cancel()
        central.stopScan()
        if let meter {
            note("Disconnecting…")
            central.cancelPeripheralConnection(meter)
        }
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
    /// Write a Record Access Control Point command and log it.
    private func writeRACP(_ command: [UInt8], _ description: String) {
        guard let meter, let racpChar else { return }
        note("RACP write → \(Self.hex(command))  (\(description))")
        meter.writeValue(Data(command), for: racpChar, type: .withResponse)
    }

    /// Step 1 of the sync: ask how many stored records there are. This mirrors the
    /// exact sequence that worked by hand in LightBlue (report-count, then report-records)
    /// and gives the meter a beat after bonding before the record request.
    private func requestNumberOfRecords() {
        writeRACP([0x04, 0x01], "report number of stored records")
    }

    /// Step 2: ask for the actual records. The Guide Me rejects sequence-filtered
    /// queries (operator 0x03 → RACP response code 9, "operand not supported"), so we
    /// always request ALL records and rely on HealthKit's sync-identifier de-duplication
    /// (see writeToHealthKit) to avoid re-importing the same reading.
    private func requestStoredRecords() {
        writeRACP([0x01, 0x01], "report all stored records")
    }

    /// Interpret a Record Access Control Point indication.
    ///   0x05 = number-of-records response → follow up with the record request.
    ///   0x06 = response code (end of the record procedure).
    private func handleRACPResponse(_ bytes: [UInt8]) {
        guard let opcode = bytes.first else { return }
        switch opcode {
        case 0x05:  // Number of stored records: [0x05, operator, count_lo, count_hi]
            let count = bytes.count >= 4 ? Int(bytes[2]) | (Int(bytes[3]) << 8) : 0
            note("Meter reports \(count) stored record(s) → requesting them")
            statusMessage = "\(count) record(s) on meter…"
            requestStoredRecords()
        case 0x06:  // Response code: [0x06, operator, requestOpCode, responseCode]
            let responseCode = bytes.count >= 4 ? bytes[3] : 0
            switch responseCode {
            case 0x01:
                note("RACP procedure success")
                statusMessage = "Sync complete"
            case 0x06:
                note("RACP: no records found")
                statusMessage = "No new records"
            default:
                note("RACP response code \(responseCode)")
                statusMessage = "Sync finished (code \(responseCode))"
            }
        default:
            note("Unexpected RACP opcode \(Self.hex([opcode]))")
        }
    }

    /// Fire the sync only after both required subscriptions are confirmed, and give the
    /// meter a short settle delay after bonding before the first RACP operation.
    private func maybeStartFetch() {
        guard measurementReady, racpReady, !fetchStarted else { return }
        fetchStarted = true
        statusMessage = "Fetching records…"
        note("Measurement + RACP both subscribed → starting sync shortly")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            self?.requestNumberOfRecords()
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension GlucoseCollector: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        note("Central state → \(central.state.rawValue) (5 = poweredOn)")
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
        savedMeterID = peripheral.identifier
        statusMessage = "Connecting…"
        note("Discovered \(peripheral.name ?? "meter") (RSSI \(RSSI)) → connecting")
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectTimeoutTask?.cancel()
        central.stopScan()
        isConnected = true
        savedMeterID = peripheral.identifier   // remember for direct reconnects
        statusMessage = "Discovering services…"
        note("Connected → discovering services")
        peripheral.discoverServices([GLS.service])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        isConnected = false
        statusMessage = "Connection failed"
        note("Failed to connect: \(error?.localizedDescription ?? "unknown") → scanning")
        beginScan()
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        isConnected = false
        statusMessage = "Disconnected"
        note("Disconnected\(error.map { ": \($0.localizedDescription)" } ?? "")")
    }
}

// MARK: - CBPeripheralDelegate

extension GlucoseCollector: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error { note("Service discovery error: \(error.localizedDescription)") }
        guard let service = peripheral.services?.first(where: { $0.uuid == GLS.service }) else {
            note("Glucose Service 0x1808 not found")
            return
        }
        note("Found Glucose Service → discovering characteristics")
        peripheral.discoverCharacteristics([GLS.measurement, GLS.context, GLS.racp], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let error { note("Characteristic discovery error: \(error.localizedDescription)") }
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case GLS.measurement:
                // Subscribing to the encrypted measurement triggers iOS's pairing dialog on first use.
                note("Subscribing to Glucose Measurement 0x2A18 (may trigger iOS pairing)")
                peripheral.setNotifyValue(true, for: characteristic)
            case GLS.context:
                peripheral.setNotifyValue(true, for: characteristic)
            case GLS.racp:
                racpChar = characteristic
                note("Subscribing to RACP 0x2A52 indications")
                peripheral.setNotifyValue(true, for: characteristic)
            default:
                break
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error {
            note("Subscribe FAILED for \(characteristic.uuid): \(error.localizedDescription)")
            return
        }
        // Start the fetch only once BOTH measurement notifications and RACP indications are live.
        switch characteristic.uuid {
        case GLS.measurement:
            measurementReady = characteristic.isNotifying
            note("Measurement 0x2A18 notifying = \(characteristic.isNotifying)")
            maybeStartFetch()
        case GLS.racp:
            racpReady = characteristic.isNotifying
            note("RACP 0x2A52 indicating = \(characteristic.isNotifying)")
            maybeStartFetch()
        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error {
            note("RACP write FAILED: \(error.localizedDescription)")
        } else {
            note("RACP write acknowledged")
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error { note("Value update error for \(characteristic.uuid): \(error.localizedDescription)") }
        guard let data = characteristic.value else { return }
        switch characteristic.uuid {
        case GLS.measurement:
            note("Measurement bytes: \(Self.hex([UInt8](data)))")
            if let reading = Self.parseMeasurement(data) {
                lastReading = reading
                lastSyncedSequence = max(lastSyncedSequence, reading.sequence)
                note("Parsed seq \(reading.sequence) = \(Int(reading.milligramsPerDeciliter)) mg/dL @ \(reading.date)")
                writeToHealthKit(reading)
                statusMessage = "Read \(Int(reading.milligramsPerDeciliter)) mg/dL"
            } else {
                note("Could NOT parse measurement payload")
            }
        case GLS.context:
            note("Context bytes: \(Self.hex([UInt8](data)))")
        case GLS.racp:
            let bytes = [UInt8](data)
            note("RACP response: \(Self.hex(bytes))")
            handleRACPResponse(bytes)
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
            // The Time Offset (signed minutes) is a local-time-zone *hint*, not part of
            // the absolute instant — the Base Time is already UTC. The real Guide Me sends
            // e.g. Base 04:48 UTC with offset +544 (JST) for a 13:48-local reading. ADDING
            // the offset pushed the sample ~9h into the future, so it landed in Apple Health
            // but fell outside the "up to now" sync window and never reached the app's list.
            // iOS renders the UTC Date in the user's time zone for display, so keep the Base
            // Time as-is and just skip the 2 offset bytes.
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

        // A stable sync identifier makes re-imports idempotent: when a sample is saved
        // with a sync identifier that matches an existing one, HealthKit keeps a single
        // sample (the higher sync version) instead of creating a duplicate. We always
        // pull ALL records from the meter, so this is what prevents duplicates.
        //
        // The sync VERSION must strictly increase for a re-save to be honoured. With a
        // constant version, HealthKit remembers a sync identifier even after its sample
        // is deleted, so re-importing the same reading (e.g. after the user deletes it to
        // re-test) is silently dropped. A monotonic, wall-clock-derived version means every
        // save wins: duplicates still collapse to one sample (same identifier replaces in
        // place), but a deleted-then-reimported reading reappears.
        let meterID = meter?.identifier.uuidString ?? "accuchek-guide-me"
        let syncVersion = Int(Date().timeIntervalSince1970)
        let metadata: [String: Any] = [
            HKMetadataKeySyncIdentifier: "\(meterID)-seq\(reading.sequence)",
            HKMetadataKeySyncVersion: syncVersion
        ]
        let sample = HKQuantitySample(type: type, quantity: quantity,
                                      start: reading.date, end: reading.date,
                                      metadata: metadata)
        healthStore.save(sample) { [weak self] success, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.note("HealthKit save FAILED: \(error.localizedDescription)")
                } else {
                    self.note("HealthKit saved \(Int(reading.milligramsPerDeciliter)) mg/dL ✓")
                    // Pull the reading straight into the app's own store so the Glucose
                    // list/chart update immediately, without the user tapping Sync.
                    self.scheduleAppSync()
                }
            }
        }
    }

    /// Debounced trigger to import freshly written HealthKit readings into Core Data.
    /// A single "report all" can save several records back-to-back (seq 2, seq 3, …);
    /// coalescing means one import runs ~1 s after the last save instead of one per reading.
    private func scheduleAppSync() {
        appSyncTask?.cancel()
        appSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            await self.importHealthKitReadingsToApp()
        }
    }

    /// Mirror what the Glucose screen's Sync button does: pull recent blood-glucose
    /// samples from Apple Health into Core Data so any @FetchRequest-driven view
    /// (Dashboard glucose chart/list) refreshes right away.
    ///
    /// The Bluetooth Meter screen only authorises HealthKit through this collector, so
    /// `HealthKitManager.shared.isAuthorized` may still be false here — request it first,
    /// otherwise `syncGlucoseToCorData` guards out and nothing imports.
    private func importHealthKitReadingsToApp() async {
        let manager = HealthKitManager.shared
        if !manager.isAuthorized {
            _ = await manager.requestAuthorization()
        }
        let context = PersistenceController.shared.container.viewContext
        let result = await manager.syncGlucoseToCorData(context: context, days: 7)
        note("App sync: \(result.newImported) new reading(s) imported into Diabetes Feast")
    }
}
