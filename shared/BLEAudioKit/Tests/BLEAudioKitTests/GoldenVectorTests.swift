@testable import BLEAudioKit
import XCTest

/// 協定 v0.2 的跨語言位元組範例：由 Swift 實作產生，韌體（`firmware/components/bap_proto`）的 host 測試逐行比對。
/// 檔案：`firmware/components/bap_proto/test/vectors.txt`（進版控）。
/// - 一般執行：產生的內容必須與檔案相同，否則失敗（代表 Swift 端改了協定，韌體還沒跟上）。
/// - 改協定後更新檔案：`UPDATE_VECTORS=1 swift test --filter GoldenVectorTests`。
/// 每個向量的「輸入」同時寫在這裡與 C 測試（`test_bap_proto.c`），名稱就是兩邊的約定。
final class GoldenVectorTests: XCTestCase {
    static let vectorsURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("firmware/components/bap_proto/test/vectors.txt")

    // 共用的輸入
    static let status = StatusSnapshot(state: .recording, session: 3, frames: 3000, markers: 2, batteryPercent: 81,
                                       charging: false, timeValid: true, syncing: false, freeMinutes: 600,
                                       unsyncedFiles: 2, source: .app)
    static let statusIdle = StatusSnapshot(state: .idle, session: 0, frames: 0, markers: 0, batteryPercent: 100,
                                           charging: true, timeValid: false, syncing: true, freeMinutes: 65535,
                                           unsyncedFiles: 0, source: .device)
    static let entry = FileEntry(session: 3, startUnix: 0x6543_2100, frames: 3000, size: 180_016, crc32: 0xCBF4_3926,
                                 markers: 2, recording: false)
    static let entryRecording = FileEntry(session: 4, startUnix: 0, frames: 51, size: 3076, crc32: 0, markers: 0,
                                          recording: true)

    static func vectors() -> [(String, Data)] {
        func resp(_ op: ProtocolV2.Opcode, _ req: UInt8, _ r: ProtocolV2.Result = .ok,
                  _ body: DeviceMessage.Body = .none) -> Data {
            DeviceMessage.response(.init(opcode: op, reqID: req, result: r, body: body)).encode()
        }
        var v: [(String, Data)] = [
            // Control（App → 裝置）
            ("cmd.getInfo", Command.getInfo.encode(reqID: 1)),
            ("cmd.startRecording", Command.startRecording.encode(reqID: 7)),
            ("cmd.stopRecording", Command.stopRecording.encode(reqID: 8)),
            ("cmd.getStatus", Command.getStatus.encode(reqID: 2)),
            ("cmd.setTime", Command.setTime(unix: 0x0102_0304, tzOffsetMin: 480).encode(reqID: 4)),
            ("cmd.setTime.negativeTz", Command.setTime(unix: 1_793_949_940, tzOffsetMin: -300).encode(reqID: 5)),
            ("cmd.addMarker", Command.addMarker.encode(reqID: 3)),
            ("cmd.unpair", Command.unpair.encode(reqID: 6)),
            ("cmd.resend", Command.resend(session: 5, fromSeq: 100, toSeq: 149).encode(reqID: 9)),
            ("cmd.listFiles", Command.listFiles(startIndex: 2).encode(reqID: 10)),
            ("cmd.readFile", Command.readFile(session: 3, offset: 0x200, length: 0x1000).encode(reqID: 1)),
            ("cmd.deleteFile", Command.deleteFile(session: 3).encode(reqID: 11)),
            ("cmd.getMarkers", Command.getMarkers(session: 3, startIndex: 43).encode(reqID: 12)),
            ("cmd.setFault", Command.setFault(dropPermille: 100, disconnectAfterMs: 10000, throttlePercent: 25).encode(reqID: 13)),

            // 回應（Status kind 0x02）
            ("resp.getInfo", resp(.getInfo, 0, .ok, .info(DeviceInfo(capabilities: 0, firmware: "esp32-0.1.0")))),
            ("resp.getInfo.capFault", resp(.getInfo, 1, .ok, .info(DeviceInfo(capabilities: 1, firmware: "virtual-0.2")))),
            ("resp.startRecording", resp(.startRecording, 7, .ok, .session(3))),
            ("resp.stopRecording", resp(.stopRecording, 8, .ok, .session(3))),
            ("resp.getStatus", resp(.getStatus, 2, .ok, .status(statusIdle))),
            ("resp.setTime", resp(.setTime, 4)),
            ("resp.addMarker.invalidState", resp(.addMarker, 3, .invalidState)),
            ("resp.readFile", resp(.readFile, 1, .ok, .readFile(length: 0x1000))),
            ("resp.readFile.invalidState", resp(.readFile, 8, .invalidState)),
            ("resp.readFile.notFound", resp(.readFile, 9, .notFound)),
            ("resp.listFiles", resp(.listFiles, 10, .ok, .files(total: 3, startIndex: 1, entries: [entry, entryRecording]))),
            ("resp.listFiles.empty", resp(.listFiles, 11, .ok, .files(total: 0, startIndex: 0, entries: []))),
            ("resp.getMarkers", resp(.getMarkers, 12, .ok, .markers(total: 2, startIndex: 0, frames: [51, 3000]))),
            ("resp.deleteFile", resp(.deleteFile, 11)),
            ("resp.unpair", resp(.unpair, 6)),
            ("resp.resend", resp(.resend, 9)),
            ("resp.setFault.unsupported", resp(.setFault, 13, .unsupported)),
            ("resp.startRecording.noSpace", resp(.startRecording, 14, .noSpace)),
            ("resp.unknownOpcode",
             DeviceMessage.response(.init(rawOpcode: 0x7F, reqID: 5, result: .unknownOpcode)).encode()),
            ("resp.tooShort",
             DeviceMessage.response(.init(rawOpcode: 0x03, reqID: 0, result: .badParam)).encode()),

            // 狀態與事件
            ("status", DeviceMessage.status(status).encode()),
            ("status.idle", DeviceMessage.status(statusIdle).encode()),
            ("event.sessionStarted", DeviceMessage.sessionStarted(session: 3, startUnix: 0x0102_0304, source: .app).encode()),
            ("event.sessionStopped", DeviceMessage.sessionStopped(session: 3, frames: 3000, reason: .user, source: .device).encode()),
            ("event.sessionStopped.storageFull",
             DeviceMessage.sessionStopped(session: 9, frames: 12, reason: .storageFull, source: .auto).encode()),
            ("event.marker", DeviceMessage.marker(session: 3, frame: 51, index: 1, source: .device).encode()),
            ("event.warning", DeviceMessage.warning(.storageNearlyFull).encode()),

            // Audio / File / .baf
            ("audio", StreamPacket(session: 3, seq: 50, flags: 0, frames: [Data([0xAA, 0xBB]), Data([0xCC])]).encode()),
            ("audio.start", StreamPacket(session: 1, seq: 0, flags: ProtocolV2.StreamFlags.sessionStart,
                                         frames: [Data([0x01, 0x02, 0x03])]).encode()),
            ("audio.end.empty", StreamPacket(session: 1, seq: 154, flags: ProtocolV2.StreamFlags.sessionEnd, frames: []).encode()),
            ("audio.resend", StreamPacket(session: 0x0102_0304, seq: 0x0001_0000, flags: ProtocolV2.StreamFlags.resend,
                                          frames: [Data([0x10]), Data(), Data([0x20, 0x21])]).encode()),
            ("file", FileChunk(session: 3, offset: 0x1234, data: Data([1, 2, 3])).encode()),
            ("file.empty", FileChunk(session: 7, offset: 0, data: Data()).encode()),
            ("baf.header", RecordingFileHeader(session: 3, startUnix: 0x0102_0304).encode()),
        ]
        // CRC32：4 bytes little-endian
        func le32(_ x: UInt32) -> Data { var w = ByteWriter(); w.u32(x); return w.data }
        v.append(("crc32.check", le32(CRC32.checksum(Data("123456789".utf8)))))
        v.append(("crc32.bytes0to255", le32(CRC32.checksum(Data((0 ... 255).map { UInt8($0) })))))
        v.append(("crc32.empty", le32(CRC32.checksum(Data()))))
        // 一個完整的小 .baf：header + 3 個 frame（第二個是 len = 0 的佔位）
        let baf = BAF.encode(header: RecordingFileHeader(session: 2, startUnix: 0),
                             frames: [Data([0x11, 0x22]), Data(), Data([0x33])])
        v.append(("baf.file", baf))
        v.append(("baf.file.crc32", le32(CRC32.checksum(baf))))
        // 分頁上限（u8 一筆）
        for mtu in [185, 247, 515] {
            v.append(("page.fileEntries.mtu\(mtu)", Data([UInt8(DeviceMessage.maxFileEntries(mtu: mtu))])))
            v.append(("page.markerFrames.mtu\(mtu)", Data([UInt8(DeviceMessage.maxMarkerFrames(mtu: mtu))])))
        }
        return v
    }

    /// 裝置端解碼的判定：輸入 → ok / too_short / unknown_opcode / bad_param（帶 opcode、req_id）。
    static let decodeCases: [(name: String, input: [UInt8])] = [
        ("decode.empty", []),
        ("decode.oneByte", [0x03]),
        ("decode.getStatus", [0x03, 0x02]),
        ("decode.getStatus.extraBytes", [0x03, 0x02, 0xFF]),
        ("decode.unknown", [0x7F, 0x05]),
        ("decode.setTime.short", [0x04, 0x06, 0x01]),
        ("decode.setTime.ok", [0x04, 0x04, 0x04, 0x03, 0x02, 0x01, 0xE0, 0x01]),
        ("decode.resend.fromGreaterThanTo", [0x10, 0x09, 5, 0, 0, 0, 10, 0, 0, 0, 9, 0, 0, 0]),
        ("decode.resend.ok", [0x10, 0x09, 5, 0, 0, 0, 9, 0, 0, 0, 9, 0, 0, 0]),
        ("decode.readFile.short", [0x21, 0x01, 3, 0, 0, 0, 0, 2, 0, 0]),
        ("decode.listFiles.ok", [0x20, 0x0A, 0x02, 0x00]),
        ("decode.getMarkers.short", [0x23, 0x0C, 3, 0, 0, 0, 43]),
        ("decode.deleteFile.ok", [0x22, 0x0B, 3, 0, 0, 0]),
        ("decode.setFault.dropTooLarge", [0x30, 0x0D, 0xE9, 0x03, 0, 0, 0, 0, 0]),   // 1001‰
        ("decode.setFault.throttleTooLarge", [0x30, 0x0D, 0, 0, 0, 0, 0, 0, 101]),
        ("decode.setFault.ok", [0x30, 0x0D, 0xE8, 0x03, 0x10, 0x27, 0, 0, 100]),
    ]

    static func decodeLine(_ input: [UInt8]) -> String {
        switch Command.decode(Data(input)) {
        case let .success((req, cmd)):
            return String(format: "ok op=%02X req=%02X", cmd.opcode.rawValue, req)
        case .failure(.tooShort):
            return String(format: "bad_param op=%02X req=00", input.first ?? 0)
        case let .failure(.unknownOpcode(op, req)):
            return String(format: "unknown_opcode op=%02X req=%02X", op, req)
        case let .failure(.badParam(op, req)):
            return String(format: "bad_param op=%02X req=%02X", op.rawValue, req)
        }
    }

    static func render() -> String {
        func hex(_ d: some Sequence<UInt8>) -> String { d.map { String(format: "%02X", $0) }.joined(separator: " ") }
        var lines = [
            "# 協定 v0.2 位元組範例（由 shared/BLEAudioKit/Tests/BLEAudioKitTests/GoldenVectorTests.swift 產生，勿手改）",
            "# 更新：UPDATE_VECTORS=1 swift test --filter GoldenVectorTests",
            "# 格式：<名稱> = <hex>；解碼判定：<名稱> = <輸入 hex> -> <結果>",
            "",
        ]
        for (name, data) in vectors() { lines.append("\(name) = \(hex(data))") }
        lines.append("")
        for c in decodeCases { lines.append("\(c.name) = \(hex(c.input)) -> \(decodeLine(c.input))") }
        return lines.joined(separator: "\n") + "\n"
    }

    func testVectorsFileMatchesSwiftImplementation() throws {
        let text = Self.render()
        if ProcessInfo.processInfo.environment["UPDATE_VECTORS"] == "1" {
            try FileManager.default.createDirectory(at: Self.vectorsURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try text.write(to: Self.vectorsURL, atomically: true, encoding: .utf8)
            return
        }
        let onDisk = try String(contentsOf: Self.vectorsURL, encoding: .utf8)
        XCTAssertEqual(onDisk, text, "vectors.txt 與 Swift 實作不同；確認協定改動後用 UPDATE_VECTORS=1 重產")
    }

    /// 與 ble-gatt.md「位元組範例」一節相同（文件、Swift、C 三方一致）。
    func testDocumentedExamplesAreIncluded() {
        let v = Dictionary(uniqueKeysWithValues: Self.vectors())
        func hex(_ s: String) -> Data { Data(s.split(separator: " ").map { UInt8($0, radix: 16)! }) }
        XCTAssertEqual(v["cmd.startRecording"], hex("01 07"))
        XCTAssertEqual(v["cmd.setTime"], hex("04 04 04 03 02 01 E0 01"))
        XCTAssertEqual(v["cmd.resend"], hex("10 09 05 00 00 00 64 00 00 00 95 00 00 00"))
        XCTAssertEqual(v["resp.startRecording"], hex("02 01 07 00 03 00 00 00"))
        XCTAssertEqual(v["resp.readFile.invalidState"], hex("02 21 08 03"))
        XCTAssertEqual(v["status"], hex("01 01 02 03 00 00 00 B8 0B 00 00 02 00 51 58 02 02 00 01"))
        XCTAssertEqual(v["audio"], hex("03 00 00 00 32 00 00 00 00 02 02 AA BB 01 CC"))
        XCTAssertEqual(v["baf.header"], hex("42 41 46 31 03 00 00 00 04 03 02 01 80 3E 01 14"))
        XCTAssertEqual(v["crc32.check"], hex("26 39 F4 CB"))
    }
}
