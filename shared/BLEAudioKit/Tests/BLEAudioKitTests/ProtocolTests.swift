@testable import BLEAudioKit
import XCTest

final class ProtocolTests: XCTestCase {
    func testAudioPacketRoundTripIsLittleEndian() {
        let p = AudioPacket(seq: 0x01020304, timestamp: 0x0A0B0C0D, flags: AudioProtocol.Flags.segmentStart,
                            payload: Data(repeating: 7, count: 60))
        let e = p.encode()
        XCTAssertEqual(e.count, 70)
        XCTAssertEqual(Array(e.prefix(10)), [4, 3, 2, 1, 0x0D, 0x0C, 0x0B, 0x0A, 2, 60])
        XCTAssertEqual(AudioPacket.decode(e), p)
    }

    func testDecodeRejectsTruncatedPacket() {
        let e = AudioPacket(seq: 1, timestamp: 0, flags: 0, payload: Data(count: 60)).encode()
        XCTAssertNil(AudioPacket.decode(e.prefix(9)))
        XCTAssertNil(AudioPacket.decode(e.prefix(69)))
    }

    func testDeviceStatusRoundTrip() {
        let s = DeviceStatus(streaming: true, sent: 123_456)
        XCTAssertEqual(DeviceStatus.decode(s.encode()), s)
    }
}

final class StatsTrackerTests: XCTestCase {
    private func p(_ s: UInt32, start: Bool = false) -> AudioPacket {
        AudioPacket(seq: s, timestamp: s * 20, flags: start ? AudioProtocol.Flags.segmentStart : 0,
                    payload: Data(count: 60))
    }

    func testGapLateArrivalAndDuplicate() {
        var t = StatsTracker()
        for s: UInt32 in [0, 1, 2, 5, 3, 3, 6, 10] { t.record(p(s, start: s == 0), byteCount: 70) }
        // 5 → 缺 3,4；3 晚到補回；3 再來是重複；10 → 缺 7,8,9
        XCTAssertEqual(t.received, 8)
        XCTAssertEqual(t.lost, 4)
        XCTAssertEqual(t.outOfOrder, 1)
        XCTAssertEqual(t.duplicates, 1)
        XCTAssertEqual(t.gapEvents, 2)
        XCTAssertEqual(t.maxGap, 3)
        XCTAssertEqual(t.segments, 1)
        XCTAssertEqual(t.lastSeq, 10)
    }

    func testNewSegmentResetsExpectationButKeepsLostTotal() {
        var t = StatsTracker()
        for s: UInt32 in [0, 1, 4] { t.record(p(s, start: s == 0), byteCount: 70) }
        XCTAssertEqual(t.lost, 2)
        t.record(p(0, start: true), byteCount: 70)
        t.record(p(1), byteCount: 70)
        XCTAssertEqual(t.lost, 2)
        XCTAssertEqual(t.segments, 2)
    }

    func testJoiningMidStreamIsNotLoss() {
        var t = StatsTracker()
        for s: UInt32 in [500, 501, 502] { t.record(p(s), byteCount: 70) }
        XCTAssertEqual(t.lost, 0)
        XCTAssertEqual(t.received, 3)
    }
}
