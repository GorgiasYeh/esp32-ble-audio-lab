package lab.esp32bleaudio.core

import kotlin.test.Test
import kotlin.test.assertEquals

/** 對應 Swift `StatsTrackerTests`（ProtocolTests.swift）。 */
class StatsTrackerTest {
    private fun p(s: Long, session: Long = 1, count: Int = 1) =
        StreamPacket(session, s, 0, List(count) { Bytes(ByteArray(60)) })

    @Test fun gapLateArrivalAndDuplicate() {
        val t = StatsTracker()
        for (s in listOf(0L, 1, 2, 5, 3, 3, 6, 10)) t.record(p(s), 71)
        // 5 → 缺 3,4；3 晚到補回；3 再來是重複；10 → 缺 7,8,9
        assertEquals(8, t.received)
        assertEquals(4, t.lost)
        assertEquals(1, t.outOfOrder)
        assertEquals(1, t.duplicates)
        assertEquals(2, t.gapEvents)
        assertEquals(3, t.maxGap)
        assertEquals(1, t.segments)
        assertEquals(10, t.lastSeq)
    }

    @Test fun multiFramePacketsAdvanceByFrameCount() {
        val t = StatsTracker()
        t.record(p(0, count = 3), 0)
        t.record(p(3, count = 2), 0)
        t.record(p(7, count = 1), 0) // 缺 5、6
        assertEquals(6, t.receivedFrames)
        assertEquals(2, t.lost)
        assertEquals(7, t.lastSeq)
    }

    @Test fun newSessionResetsExpectationButKeepsLostTotal() {
        val t = StatsTracker()
        for (s in listOf(0L, 1, 4)) t.record(p(s, session = 1), 71)
        assertEquals(2, t.lost)
        t.record(p(0, session = 2), 71)
        t.record(p(1, session = 2), 71)
        assertEquals(2, t.lost)
        assertEquals(2, t.segments)
    }

    @Test fun joiningMidSessionIsNotLoss() {
        val t = StatsTracker()
        for (s in listOf(500L, 501, 502)) t.record(p(s), 71)
        assertEquals(0, t.lost)
        assertEquals(3, t.received)
    }

    @Test fun emptyFinalPacketIsCounted() {
        val t = StatsTracker()
        t.record(p(0), 71)
        t.record(StreamPacket(1, 1, ProtocolV2.StreamFlags.SESSION_END, emptyList()), 10)
        assertEquals(2, t.received)
        assertEquals(1, t.receivedFrames)
        assertEquals(0, t.lost)
    }

    /** Swift 沒有這項：補傳封包扣回 lost、算進 recovered。 */
    @Test fun resentPacketRecoversLoss() {
        val t = StatsTracker()
        for (s in listOf(0L, 4)) t.record(p(s), 71)
        assertEquals(3, t.lost)
        t.recordResent(StreamPacket(1, 1, ProtocolV2.StreamFlags.RESEND, List(2) { Bytes(1) }), 20)
        assertEquals(1, t.lost)
        assertEquals(2, t.recovered)
        assertEquals(1, t.resentPackets)
    }
}
