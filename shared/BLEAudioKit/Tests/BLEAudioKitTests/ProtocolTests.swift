@testable import BLEAudioKit
import XCTest

final class StatsTrackerTests: XCTestCase {
    private func p(_ s: UInt32, session: UInt32 = 1, count: Int = 1) -> StreamPacket {
        StreamPacket(session: session, seq: s, frames: Array(repeating: Data(count: 60), count: count))
    }

    func testGapLateArrivalAndDuplicate() {
        var t = StatsTracker()
        for s: UInt32 in [0, 1, 2, 5, 3, 3, 6, 10] { t.record(p(s), byteCount: 71) }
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

    func testMultiFramePacketsAdvanceByFrameCount() {
        var t = StatsTracker()
        t.record(p(0, count: 3), byteCount: 0)
        t.record(p(3, count: 2), byteCount: 0)
        t.record(p(7, count: 1), byteCount: 0) // 缺 5、6
        XCTAssertEqual(t.receivedFrames, 6)
        XCTAssertEqual(t.lost, 2)
        XCTAssertEqual(t.lastSeq, 7)
    }

    func testNewSessionResetsExpectationButKeepsLostTotal() {
        var t = StatsTracker()
        for s: UInt32 in [0, 1, 4] { t.record(p(s, session: 1), byteCount: 71) }
        XCTAssertEqual(t.lost, 2)
        t.record(p(0, session: 2), byteCount: 71)
        t.record(p(1, session: 2), byteCount: 71)
        XCTAssertEqual(t.lost, 2)
        XCTAssertEqual(t.segments, 2)
    }

    func testJoiningMidSessionIsNotLoss() {
        var t = StatsTracker()
        for s: UInt32 in [500, 501, 502] { t.record(p(s), byteCount: 71) }
        XCTAssertEqual(t.lost, 0)
        XCTAssertEqual(t.received, 3)
    }

    func testEmptyFinalPacketIsCounted() {
        var t = StatsTracker()
        t.record(p(0), byteCount: 71)
        t.record(StreamPacket(session: 1, seq: 1, flags: ProtocolV2.StreamFlags.sessionEnd, frames: []), byteCount: 10)
        XCTAssertEqual(t.received, 2)
        XCTAssertEqual(t.receivedFrames, 1)
        XCTAssertEqual(t.lost, 0)
    }
}
