@testable import BLEAudioKit
import XCTest

/// 位元組範例同時列在 docs/research/ble-gatt.md，韌體單元測試應使用相同的向量。
final class ProtocolV2Tests: XCTestCase {
    private func hex(_ d: Data) -> String { d.map { String(format: "%02X", $0) }.joined(separator: " ") }

    // MARK: Control

    func testCommandGoldenBytes() {
        XCTAssertEqual(hex(Command.startRecording.encode(reqID: 7)), "01 07")
        XCTAssertEqual(hex(Command.setTime(unix: 0x0102_0304, tzOffsetMin: 480).encode(reqID: 4)),
                       "04 04 04 03 02 01 E0 01")
        XCTAssertEqual(hex(Command.resend(session: 5, fromSeq: 100, toSeq: 149).encode(reqID: 9)),
                       "10 09 05 00 00 00 64 00 00 00 95 00 00 00")
        XCTAssertEqual(hex(Command.readFile(session: 3, offset: 0x200, length: 0x1000).encode(reqID: 1)),
                       "21 01 03 00 00 00 00 02 00 00 00 10 00 00")
    }

    func testCommandRoundTrip() {
        let all: [Command] = [
            .getInfo, .startRecording, .stopRecording, .getStatus, .addMarker, .unpair,
            .setTime(unix: 1_762_400_000, tzOffsetMin: -300),
            .resend(session: 1, fromSeq: 0, toSeq: 0),
            .listFiles(startIndex: 14),
            .readFile(session: 2, offset: 4096, length: 8192),
            .deleteFile(session: 9),
            .getMarkers(session: 9, startIndex: 0),
            .setFault(dropPermille: 100, disconnectAfterMs: 30000, throttlePercent: 50),
        ]
        XCTAssertEqual(Set(all.map(\.opcode.rawValue)).count, ProtocolV2.Opcode.allCases.count, "每個 opcode 都要測到")
        for (i, c) in all.enumerated() {
            guard case let .success(r) = Command.decode(c.encode(reqID: UInt8(i))) else { return XCTFail("\(c)") }
            XCTAssertEqual(r.reqID, UInt8(i))
            XCTAssertEqual(r.command, c)
        }
    }

    func testCommandDecodeErrorsKeepRequestID() {
        XCTAssertEqual(Command.decode(Data([0x01])).failure, .tooShort)
        XCTAssertEqual(Command.decode(Data([0x7F, 3])).failure, .unknownOpcode(0x7F, reqID: 3))
        // from > to
        XCTAssertEqual(Command.decode(Command.resend(session: 1, fromSeq: 9, toSeq: 8).encode(reqID: 4)).failure,
                       .badParam(.resend, reqID: 4))
        // 參數不足
        XCTAssertEqual(Command.decode(Data([0x21, 5, 1, 0, 0, 0])).failure, .badParam(.readFile, reqID: 5))
        // 範圍外
        XCTAssertEqual(Command.decode(Command.setFault(dropPermille: 1001, disconnectAfterMs: 0, throttlePercent: 0)
            .encode(reqID: 6)).failure, .badParam(.setFault, reqID: 6))
    }

    // MARK: Status

    private let sampleStatus = StatusSnapshot(state: .recording, session: 3, frames: 3000, markers: 2,
                                              batteryPercent: 81, timeValid: true, freeMinutes: 600,
                                              unsyncedFiles: 2, source: .app)

    func testStatusGoldenBytes() {
        let e = DeviceMessage.status(sampleStatus).encode()
        XCTAssertEqual(e.count, 1 + StatusSnapshot.size)
        XCTAssertEqual(hex(e), "01 01 02 03 00 00 00 B8 0B 00 00 02 00 51 58 02 02 00 01")
    }

    func testResponseGoldenBytes() {
        let ok = DeviceMessage.response(.init(opcode: .startRecording, reqID: 7, result: .ok, body: .session(3)))
        XCTAssertEqual(hex(ok.encode()), "02 01 07 00 03 00 00 00")
        let err = DeviceMessage.response(.init(opcode: .readFile, reqID: 8, result: .invalidState))
        XCTAssertEqual(hex(err.encode()), "02 21 08 03")
        XCTAssertEqual(DeviceMessage.decode(err.encode()), err)
    }

    func testDeviceMessageRoundTrip() {
        let entry = FileEntry(session: 3, startUnix: 1_762_400_000, frames: 3000, size: 180_016,
                              crc32: 0xDEAD_BEEF, markers: 2)
        let all: [DeviceMessage] = [
            .status(sampleStatus),
            .response(.init(opcode: .getInfo, reqID: 1, result: .ok,
                            body: .info(DeviceInfo(capabilities: DeviceInfo.capFaultInjection, firmware: "virtual-0.2")))),
            .response(.init(opcode: .stopRecording, reqID: 2, result: .ok, body: .session(3))),
            .response(.init(opcode: .getStatus, reqID: 3, result: .ok, body: .status(sampleStatus))),
            .response(.init(opcode: .listFiles, reqID: 4, result: .ok,
                            body: .files(total: 9, startIndex: 7, entries: [entry, FileEntry(session: 4, startUnix: 0, frames: 10, size: 0, crc32: 0, markers: 0, recording: true)]))),
            .response(.init(opcode: .readFile, reqID: 5, result: .ok, body: .readFile(length: 4096))),
            .response(.init(opcode: .getMarkers, reqID: 6, result: .ok, body: .markers(total: 2, startIndex: 0, frames: [150, 2900]))),
            .response(.init(opcode: .deleteFile, reqID: 7, result: .ok)),
            .response(.init(opcode: .startRecording, reqID: 8, result: .noSpace)),
            .sessionStarted(session: 3, startUnix: 1_762_400_000, source: .device),
            .sessionStopped(session: 3, frames: 3000, reason: .user, source: .device),
            .marker(session: 3, frame: 150, index: 1, source: .device),
            .warning(.batteryLow),
        ]
        for m in all { XCTAssertEqual(DeviceMessage.decode(m.encode()), m, "\(m)") }
    }

    func testDeviceMessageRejectsTruncatedAndUnknown() {
        XCTAssertNil(DeviceMessage.decode(Data()))
        XCTAssertNil(DeviceMessage.decode(Data([0x55])))
        let e = DeviceMessage.status(sampleStatus).encode()
        XCTAssertNil(DeviceMessage.decode(e.prefix(e.count - 1)))
    }

    func testPagingFitsMTU() {
        XCTAssertEqual(DeviceMessage.maxFileEntries(mtu: 185), 7)
        XCTAssertEqual(DeviceMessage.maxFileEntries(mtu: 23), 0)
        let entries = (0 ..< 7).map { FileEntry(session: $0, startUnix: 0, frames: 0, size: 0, crc32: 0, markers: 0) }
        let e = DeviceMessage.response(.init(opcode: .listFiles, reqID: 0, result: .ok,
                                             body: .files(total: 7, startIndex: 0, entries: entries))).encode()
        XCTAssertLessThanOrEqual(e.count, 185 - 3)
    }

    // MARK: Audio / File

    func testStreamPacketGoldenBytes() {
        let p = StreamPacket(session: 3, seq: 50, frames: [Data([0xAA, 0xBB]), Data([0xCC])])
        XCTAssertEqual(hex(p.encode()), "03 00 00 00 32 00 00 00 00 02 02 AA BB 01 CC")
        XCTAssertEqual(p.nextSeq, 52)
        XCTAssertEqual(p.offsetMs, 1000)
        XCTAssertEqual(StreamPacket.decode(p.encode()), p)
        XCTAssertNil(StreamPacket.decode(p.encode().dropLast()))
        XCTAssertEqual(p.encode().count, StreamPacket.encodedSize(frameSizes: [2, 1]))
    }

    func testFileChunkRoundTrip() {
        let c = FileChunk(session: 3, offset: 0x1234, data: Data([1, 2, 3]))
        XCTAssertEqual(hex(c.encode()), "03 00 00 00 34 12 00 00 01 02 03")
        XCTAssertEqual(FileChunk.decode(c.encode()), c)
        XCTAssertEqual(FileChunk.decode(FileChunk(session: 1, offset: 0, data: Data()).encode())?.data, Data())
        XCTAssertNil(FileChunk.decode(Data([1, 2, 3])))
    }

    func testCRC32MatchesZlib() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
        let d = Data((0 ..< 1000).map { UInt8($0 & 0xFF) })
        XCTAssertEqual(CRC32.update(CRC32.checksum(d.prefix(300)), d.suffix(700)), CRC32.checksum(d), "可分段累算（續傳用）")
    }

    func testRecordingFileHeader() {
        let h = RecordingFileHeader(session: 3, startUnix: 0x0102_0304)
        XCTAssertEqual(hex(h.encode()), "42 41 46 31 03 00 00 00 04 03 02 01 80 3E 01 14")
        XCTAssertEqual(h.encode().count, RecordingFileHeader.size)
        XCTAssertEqual(RecordingFileHeader.decode(h.encode()), h)
        var bad = h.encode(); bad[0] = 0
        XCTAssertNil(RecordingFileHeader.decode(bad))
    }
}

private extension Result {
    var failure: Failure? { if case let .failure(e) = self { e } else { nil } }
}
