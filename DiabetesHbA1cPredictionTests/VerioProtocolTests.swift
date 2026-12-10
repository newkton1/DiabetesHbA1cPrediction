//
//  VerioProtocolTests.swift
//  DiabetesHbA1cPredictionTests
//
//  Unit tests for the LifeScan Verio BLE protocol layer (VerioProtocol.swift).
//  These run entirely on the host — no meter, no Bluetooth, no test strips needed.
//  The command-frame vectors match a Python reference implementation (2026-12-10);
//  the CRC check value is the canonical CRC-16/CCITT-FALSE constant.
//

import Testing
import Foundation
@testable import DiabetesHbA1cPrediction

struct VerioProtocolTests {

    // MARK: - CRC

    @Test("CRC-16/CCITT-FALSE check value for \"123456789\" is 0x29B1")
    func crcCheckValue() {
        #expect(VerioCRC.ccittFalse(Array("123456789".utf8)) == 0x29B1)
    }

    @Test("CRC of empty input is the init value 0xFFFF")
    func crcEmpty() {
        #expect(VerioCRC.ccittFalse([UInt8]()) == 0xFFFF)
    }

    // MARK: - Command frames (validated vectors)

    @Test("Read-clock frame matches validated bytes")
    func frameReadClock() {
        #expect(VerioCommand.readClock.frame ==
                [0x01, 0x02, 0x09, 0x00, 0x03, 0x20, 0x02, 0x03, 0xD4, 0x92])
    }

    @Test("Highest-record-number frame matches validated bytes")
    func frameHighestRecord() {
        #expect(VerioCommand.highestRecordNumber.frame ==
                [0x01, 0x02, 0x09, 0x00, 0x03, 0x27, 0x00, 0x03, 0x26, 0x71])
    }

    @Test("Stored-record-count frame matches validated bytes")
    func frameStoredCount() {
        #expect(VerioCommand.storedRecordCount.frame ==
                [0x01, 0x02, 0x0A, 0x00, 0x03, 0x0A, 0x02, 0x06, 0x03, 0x0A, 0x3F])
    }

    @Test("Read-record-0 frame matches validated bytes")
    func frameReadRecord0() {
        #expect(VerioCommand.readRecord(0).frame ==
                [0x01, 0x02, 0x0A, 0x00, 0x03, 0xB3, 0x00, 0x00, 0x03, 0x6A, 0xF9])
    }

    @Test("Read-record-5 frame matches validated bytes")
    func frameReadRecord5() {
        #expect(VerioCommand.readRecord(5).frame ==
                [0x01, 0x02, 0x0A, 0x00, 0x03, 0xB3, 0x05, 0x00, 0x03, 0x9A, 0x12])
    }

    @Test("readRecord encodes the index little-endian")
    func readRecordIndexLE() {
        // index 0x0102 -> lo 0x02, hi 0x01
        #expect(VerioCommand.readRecord(0x0102).payload == [0xB3, 0x02, 0x01])
    }

    // MARK: - Build/parse round-trip

    @Test("A built frame parses back to its original body")
    func roundTrip() throws {
        let payload: [UInt8] = [0xB3, 0x2A, 0x00]
        let frame = VerioFrame.build(payload: payload)
        let body = try VerioFrame.parseBody(frame)
        #expect(body == payload)
    }

    // MARK: - Response parsing

    @Test("A success response parses as .data with the trailing bytes")
    func parseDataResponse() throws {
        // body = [type 0x06] + data; reuse the builder to make a valid frame.
        let frame = VerioFrame.build(payload: [0x06, 0xAA, 0xBB])
        let resp = try VerioResponse.parse(frame)
        #expect(resp.type == .data)
        #expect(resp.data == [0xAA, 0xBB])
        #expect(try resp.requireData() == [0xAA, 0xBB])
    }

    @Test("A not-supported response parses as .notSupported and requireData throws")
    func parseErrorResponse() throws {
        let frame = VerioFrame.build(payload: [0x08])
        let resp = try VerioResponse.parse(frame)
        #expect(resp.type == .notSupported)
        #expect(throws: VerioError.self) { try resp.requireData() }
    }

    // MARK: - Decoders

    @Test("Meter clock decodes LE32 seconds against the 2000 epoch")
    func decodeClock() throws {
        // seconds = 0 -> 2000-01-01 00:00:00 UTC -> unix 946684800
        let frame = VerioFrame.build(payload: [0x06, 0x00, 0x00, 0x00, 0x00])
        let data = try VerioResponse.parse(frame).requireData()
        let date = try VerioDecoder.meterTime(fromClockData: data)
        #expect(date.timeIntervalSince1970 == 946_684_800)
    }

    @Test("Record count decodes int16 LE")
    func decodeCount() throws {
        // 0x0101 = 257
        let frame = VerioFrame.build(payload: [0x06, 0x01, 0x01])
        let data = try VerioResponse.parse(frame).requireData()
        #expect(try VerioDecoder.recordCount(fromCountData: data) == 257)
    }

    @Test("An 11-byte record decodes seconds, mg/dL, and metadata")
    func decodeRecord() throws {
        // secs = 0, mg/dL = 149 (0x0095 LE = 95 00), 5 metadata bytes
        let recordData: [UInt8] = [0x00, 0x00, 0x00, 0x00,  // secs LE32
                                   0x95, 0x00,              // mg/dL int16 LE = 149
                                   0x01, 0x02, 0x03, 0x04, 0x05] // metadata
        let frame = VerioFrame.build(payload: [0x06] + recordData)
        let data = try VerioResponse.parse(frame).requireData()
        let rec = try VerioDecoder.glucoseRecord(fromRecordData: data)
        #expect(rec.milligramsPerDeciliter == 149)
        #expect(rec.date.timeIntervalSince1970 == 946_684_800)
        #expect(rec.metadata == [0x01, 0x02, 0x03, 0x04, 0x05])
    }

    // MARK: - Real hardware capture (OneTouch Verio Reflect, 2026-12-11)

    /// The actual Read-Clock response captured from a real Verio Reflect via
    /// LightBlue. Its byte[4] prefix is 0x0C (not the 0x03 of our requests), which
    /// is exactly the case the parser must tolerate. CRC and timestamp are real.
    @Test("Captured Verio Reflect clock response parses as data and decodes the live time")
    func capturedClockResponse() throws {
        let frame: [UInt8] = [0x01, 0x02, 0x0C, 0x00, 0x0C, 0x06,
                              0xC9, 0x6D, 0xAE, 0x32,        // LE32 seconds = 0x32AE6DC9
                              0x03, 0xB0, 0x5B]              // ETX + CRC 0x5BB0 LE
        let resp = try VerioResponse.parse(frame)        // must not reject prefix 0x0C
        #expect(resp.type == .data)
        #expect(resp.data == [0xC9, 0x6D, 0xAE, 0x32])

        let date = try VerioDecoder.meterTime(fromClockData: resp.requireData())
        // 0x32AE6DC9 = 850292169 raw seconds; + 2000-epoch 946684800.
        #expect(date.timeIntervalSince1970 == 850_292_169 + 946_684_800)
    }

    // MARK: - Error handling

    @Test("A corrupted CRC is rejected")
    func rejectsBadCRC() {
        var frame = VerioCommand.readClock.frame
        frame[frame.count - 1] ^= 0xFF  // flip the CRC high byte
        #expect(throws: VerioError.self) { try VerioFrame.parseBody(frame) }
    }

    @Test("A wrong length field is rejected")
    func rejectsBadLength() {
        var frame = VerioCommand.readClock.frame
        frame[2] = 0xFF  // bogus size
        #expect(throws: VerioError.self) { try VerioFrame.parseBody(frame) }
    }

    @Test("A too-short frame is rejected")
    func rejectsShortFrame() {
        #expect(throws: VerioError.self) { try VerioFrame.parseBody([0x01, 0x02, 0x03]) }
    }
}
