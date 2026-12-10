//
//  VerioProtocol.swift
//  DiabetesHbA1cPrediction
//
//  Pure protocol layer for LifeScan OneTouch "Verio"-family meters over BLE
//  (Verio Reflect / Verio Flex / Ultra Plus Reflect). These meters do NOT speak
//  the standard Bluetooth Glucose Service (0x1808) — the 0x1808 they advertise is
//  a dead decoy. Real traffic is a proprietary framed protocol on a custom GATT
//  service. This file is the transport-independent core: frame builder, CRC,
//  command set, and response parser. No CoreBluetooth dependency, so it is fully
//  unit-testable on the host (see VerioProtocolTests.swift).
//
//  The CoreBluetooth transport (CBCentralManager, the write→0x81-ACK→notify
//  command queue, record-sync loop → HealthKit) is a separate layer still to be
//  built — mirror GlucoseCollector.swift. This layer is what it will call to
//  build command bytes and decode notifications.
//
//  Protocol sources (community reverse-engineering, not an official spec):
//    • gl49 / glucobridge FINDINGS.md (BLE, service AF9DF7A1…, cites xDrip VerioHelper)
//    • protocols.glucometers.tech — LifeScan shared binary protocol (wired Verio)
//  Verified here: the CRC-16/CCITT-FALSE check value 0x29B1 for "123456789"
//  (VerioProtocolTests), and these frames match a Python reference computed 2026-12-10:
//    • Read RTC            20 02        → 01 02 09 00 03 20 02 03 D4 92
//    • Highest record no.  27 00        → 01 02 09 00 03 27 00 03 26 71
//    • Stored record count 0A 02 06     → 01 02 0A 00 03 0A 02 06 03 0A 3F
//    • Read record 0       B3 00 00     → 01 02 0A 00 03 B3 00 00 03 6A F9
//    • Read record 5       B3 05 00     → 01 02 0A 00 03 B3 05 00 03 9A 12
//
//  HARDWARE-VALIDATED against a real OneTouch Verio Reflect via LightBlue
//  (2026-12-11):
//    • Characteristic UUIDs confirmed: AF9DF7A2… = Write, AF9DF7A3… = Notify.
//    • CRC covers the 0x02…trailing-0x03 core (the leading 0x01 BLE byte excluded) —
//      confirmed: the meter accepted our Read-Clock request and the response CRC
//      validates with this coverage.
//    • Read-Clock (20 02) returned a valid 0x06 data frame:
//        01 02 0C 00 0C 06 C9 6D AE 32 03 B0 5B
//      decoding to the meter's live local time 2026-12-11 08:16:09.
//    • NOTE: a response's byte[4] prefix is 0x0C, not the 0x03 of our requests —
//      the parser must not assert it (see parseBody). This diverges from the
//      community notes and was only caught on real hardware.
//
//  Still meter-dependent / to refine later:
//    • Meter stores LOCAL wall-clock time; epoch 946684800 vs 946684799 is a ~1s
//      detail. Timezone handling belongs in the transport/HealthKit layer.
//

import Foundation

// MARK: - GATT addressing

/// GATT identifiers for the Verio custom service. Strings (not CBUUID) to keep
/// this layer CoreBluetooth-free; the transport layer wraps them in CBUUID.
///
/// Characteristic UUIDs confirmed on a real OneTouch Verio Reflect via LightBlue
/// (2026-12-11): A2 = Write / Write Without Response, A3 = Notify.
enum VerioGATT {
    /// Custom service that carries the proprietary protocol.
    static let serviceUUID = "AF9DF7A1-E595-11E3-96B4-0002A5D5C51B"

    /// Write characteristic (properties: Write, Write Without Response).
    static let writeCharacteristicUUID  = "AF9DF7A2-E595-11E3-96B4-0002A5D5C51B"

    /// Notify characteristic (properties: Notify) — subscribe before writing.
    static let notifyCharacteristicUUID = "AF9DF7A3-E595-11E3-96B4-0002A5D5C51B"

    /// Single-byte link-level acknowledgement exchanged in both directions
    /// (meter ACKs each command write; host ACKs each data frame).
    static let ackByte: UInt8 = 0x81
}

// MARK: - Errors

enum VerioError: Error, Equatable {
    case frameTooShort(Int)
    case badHeader(expected: [UInt8], got: [UInt8])
    case badLength(declared: Int, actual: Int)
    case missingEndMarker(UInt8)
    case crcMismatch(expected: UInt16, computed: UInt16)
    case emptyBody
    case unexpectedResponseType(UInt8)
    case truncatedPayload(expected: Int, got: Int)
}

// MARK: - CRC-16/CCITT-FALSE

/// CRC-16/CCITT-FALSE: poly 0x1021, init 0xFFFF, no input/output reflection,
/// xorout 0x0000. Canonical check value for ASCII "123456789" is 0x29B1.
enum VerioCRC {
    static func ccittFalse<S: Sequence>(_ bytes: S) -> UInt16 where S.Element == UInt8 {
        var crc: UInt16 = 0xFFFF
        for byte in bytes {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                if crc & 0x8000 != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }
}

// MARK: - Frame builder / parser

/// A Verio application frame:
///
///     01 02 <size> 00 <prefix> <body…> 03 <crcLo> <crcHi>
///
/// `01` is the BLE link byte; `02` is STX; `size` = body.count + 7 (counts every
/// byte after the leading `01`); `00` is link-control; `<prefix>` is a
/// command-prefix / message-type byte (we send `0x03`; a Verio Reflect data
/// response uses `0x0C`, confirmed on hardware); `03` is the end marker; CRC is
/// little-endian over the `02…trailing-03` core (the leading `01` excluded). In a
/// *response* the first body byte is the response type (see `VerioResponseType`)
/// and the remainder is data; a *request* body is the raw command payload.
enum VerioFrame {
    static let linkByte: UInt8      = 0x01
    static let stx: UInt8           = 0x02
    static let linkControl: UInt8   = 0x00
    /// Command-prefix byte we send in requests. Responses carry a different value
    /// in this position (e.g. 0x0C for a data response) — see `parseBody`.
    static let requestPrefix: UInt8 = 0x03
    /// End-of-frame marker (ETX).
    static let marker: UInt8        = 0x03
    /// Fixed overhead around the body: 02, size, 00, prefix, 03, crcLo, crcHi.
    static let overhead             = 7

    /// Build a complete on-wire frame for a command payload.
    static func build(payload: [UInt8]) -> [UInt8] {
        let size = UInt8(truncatingIfNeeded: payload.count + overhead)
        var core: [UInt8] = [stx, size, linkControl, requestPrefix]
        core.append(contentsOf: payload)
        core.append(marker)
        let crc = VerioCRC.ccittFalse(core)
        return [linkByte] + core + [UInt8(crc & 0xFF), UInt8(crc >> 8)]
    }

    /// Validate structure + CRC and return the body bytes (command payload for a
    /// request echo, or `[type] + data` for a response).
    static func parseBody(_ frame: [UInt8]) throws -> [UInt8] {
        // Minimum: 01 02 size 00 03 03 crcLo crcHi = 8 bytes (empty body).
        guard frame.count >= 8 else { throw VerioError.frameTooShort(frame.count) }

        let header = Array(frame[0..<2])
        guard header == [linkByte, stx] else {
            throw VerioError.badHeader(expected: [linkByte, stx], got: header)
        }

        let size = Int(frame[2])
        // Total frame length is 1 (link byte) + size.
        guard frame.count == size + 1 else {
            throw VerioError.badLength(declared: size + 1, actual: frame.count)
        }
        // frame[3] is link-control (always 0x00). frame[4] is a command-prefix /
        // message-type field that VARIES — 0x03 in our requests, 0x0C in a real
        // Verio Reflect data response (captured 2026-12-11) — so it must NOT be
        // asserted here; the length, end marker, and CRC below guarantee integrity.
        guard frame[3] == linkControl else {
            throw VerioError.badHeader(expected: [linkControl], got: [frame[3]])
        }

        let bodyCount = size - overhead
        guard bodyCount >= 0, frame.count >= 5 + bodyCount + 3 else {
            throw VerioError.truncatedPayload(expected: 5 + max(bodyCount, 0) + 3,
                                              got: frame.count)
        }
        let body = Array(frame[5..<(5 + bodyCount)])

        let endMarker = frame[5 + bodyCount]
        guard endMarker == marker else { throw VerioError.missingEndMarker(endMarker) }

        // CRC covers the core: stx … trailing marker (indices 1 … end-2).
        let core = Array(frame[1..<(frame.count - 2)])
        let computed = VerioCRC.ccittFalse(core)
        let declared = UInt16(frame[frame.count - 2]) | (UInt16(frame[frame.count - 1]) << 8)
        guard declared == computed else {
            throw VerioError.crcMismatch(expected: declared, computed: computed)
        }
        return body
    }
}

// MARK: - Response envelope

/// First body byte of a response frame.
enum VerioResponseType: UInt8 {
    case data          = 0x06
    case notAllowed    = 0x07
    case notSupported  = 0x08
    case notUnderstood = 0x09
}

/// A parsed response: its type and the data bytes that follow the type byte.
struct VerioResponse: Equatable {
    let type: VerioResponseType
    let data: [UInt8]

    /// Parse a full on-wire response frame.
    static func parse(_ frame: [UInt8]) throws -> VerioResponse {
        let body = try VerioFrame.parseBody(frame)
        guard let first = body.first else { throw VerioError.emptyBody }
        guard let type = VerioResponseType(rawValue: first) else {
            throw VerioError.unexpectedResponseType(first)
        }
        return VerioResponse(type: type, data: Array(body.dropFirst()))
    }

    /// Throw unless the response is a success (`0x06`) frame.
    func requireData() throws -> [UInt8] {
        guard type == .data else { throw VerioError.unexpectedResponseType(type.rawValue) }
        return data
    }
}

// MARK: - Command set

/// The commands we send. Each exposes its raw `payload` and a ready-to-write
/// `frame`. Record indices/counts are little-endian UInt16.
enum VerioCommand {
    /// Read the meter's real-time clock. Response data: LE32 seconds (meter epoch).
    case readClock
    /// Highest record number. (Reflect answers 2 bytes; Flex 4. May under-report —
    /// the transport layer should probe a little past it.)
    case highestRecordNumber
    /// Number of stored results. Response data: int16 LE count.
    case storedRecordCount
    /// Read a single record by index. Response data: an 11-byte record (see decoder).
    case readRecord(UInt16)

    var payload: [UInt8] {
        switch self {
        case .readClock:            return [0x20, 0x02]
        case .highestRecordNumber:  return [0x27, 0x00]
        case .storedRecordCount:    return [0x0A, 0x02, 0x06]
        case .readRecord(let n):    return [0xB3, UInt8(n & 0xFF), UInt8(n >> 8)]
        }
    }

    var frame: [UInt8] { VerioFrame.build(payload: payload) }
}

// MARK: - Decoders

/// A single stored glucose result.
struct VerioGlucoseRecord: Equatable {
    let date: Date
    let milligramsPerDeciliter: Int
    /// 5 trailing metadata bytes — meal/control-solution flags etc., not yet fully
    /// decoded. Filter control-solution tests here once the flag bit is confirmed.
    let metadata: [UInt8]
}

enum VerioDecoder {
    /// Meter epoch: seconds since 2000-01-01 00:00:00 UTC.
    /// (gl49 uses 946684799; the clean 2000-epoch is 946684800. One second — resolve
    /// against a live meter. Kept as a constant so it is a one-line fix.)
    static let epochOffset: TimeInterval = 946_684_800

    private static func uint32LE(_ b: ArraySlice<UInt8>) -> UInt32 {
        let a = Array(b)
        return UInt32(a[0]) | (UInt32(a[1]) << 8) | (UInt32(a[2]) << 16) | (UInt32(a[3]) << 24)
    }

    private static func int16LE(_ b: ArraySlice<UInt8>) -> Int16 {
        let a = Array(b)
        return Int16(bitPattern: UInt16(a[0]) | (UInt16(a[1]) << 8))
    }

    /// Decode the meter clock from a `readClock` response's data (LE32 seconds).
    static func meterTime(fromClockData data: [UInt8]) throws -> Date {
        guard data.count >= 4 else { throw VerioError.truncatedPayload(expected: 4, got: data.count) }
        let secs = uint32LE(data[0..<4])
        return Date(timeIntervalSince1970: TimeInterval(secs) + epochOffset)
    }

    /// Decode a record count from a `storedRecordCount` response's data (int16 LE).
    static func recordCount(fromCountData data: [UInt8]) throws -> Int {
        guard data.count >= 2 else { throw VerioError.truncatedPayload(expected: 2, got: data.count) }
        return Int(UInt16(data[0]) | (UInt16(data[1]) << 8))
    }

    /// Decode an 11-byte record: LE32 seconds, int16 mg/dL, 5 metadata bytes.
    static func glucoseRecord(fromRecordData data: [UInt8]) throws -> VerioGlucoseRecord {
        guard data.count >= 11 else { throw VerioError.truncatedPayload(expected: 11, got: data.count) }
        let secs = uint32LE(data[0..<4])
        let mgdl = Int(int16LE(data[4..<6]))
        let metadata = Array(data[6..<11])
        return VerioGlucoseRecord(
            date: Date(timeIntervalSince1970: TimeInterval(secs) + epochOffset),
            milligramsPerDeciliter: mgdl,
            metadata: metadata
        )
    }
}
