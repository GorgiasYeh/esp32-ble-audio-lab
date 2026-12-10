package lab.esp32bleaudio.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/** 每個 frame 內容不同，方便看出放錯位置（對應 Swift `FakeEncoder.payload`）。 */
private fun frame(i: Int) = Bytes(ByteArray(60) { (i + it).toByte() })

/** 對應 Swift `FrameAssemblerTests`。 */
class FrameAssemblerTest {
    @Test fun insertGapRecoverDuplicate() {
        val a = FrameAssembler(1)
        assertEquals(FrameAssembler.InsertResult.NEW, a.insert(0, frame(0)))
        assertEquals(FrameAssembler.InsertResult.NEW, a.insert(3, frame(3)))
        assertEquals(2, a.missingCount)
        assertEquals(FrameAssembler.InsertResult.RECOVERED, a.insert(1, frame(1)))
        assertEquals(FrameAssembler.InsertResult.DUPLICATE, a.insert(1, frame(1)))
        assertEquals(1, a.missingCount)
        a.extend(6)
        assertEquals(3, a.missingCount)
        assertEquals(listOf(2L..2L, 4L..5L), a.missingRanges(mergeGap = 0, limit = 5))
        assertEquals(listOf(2L..5L), a.missingRanges(limit = 5), "只隔 1 個就合併成一個請求")

        val decoded = Baf.decode(a.encodeBaf(7))!!
        assertEquals(7, decoded.header.startUnix)
        assertEquals(listOf(false, false, true, false, true, true), decoded.frames.map { it.size == 0 }, "缺的寫 len = 0")
    }

    @Test fun missingRangesMergeNearbyAndCapLength() {
        val a = FrameAssembler(1)
        // 缺 2、5（中間只隔 2 個 → 合併）、30（隔太遠 → 另一段）
        for (i in 0 until 40) if (i !in listOf(2, 5, 30)) a.insert(i.toLong(), frame(i))
        assertEquals(listOf(2L..5L, 30L..30L), a.missingRanges(mergeGap = 8, limit = 5))
        assertEquals(listOf(2L..2L, 5L..5L, 30L..30L), a.missingRanges(mergeGap = 1, limit = 5))

        val b = FrameAssembler(1)
        b.insert(500, frame(500)) // 中途才連上：開頭 500 個都缺
        assertEquals(listOf(0L..199L, 200L..399L, 400L..499L), b.missingRanges(maxLength = 200, limit = 3))
    }
}

/** 對應 Swift `ResendClientTests`。時間用毫秒直接傳入。 */
class ResendClientTest {
    @Test fun requestsOneRangeAtATimeUntilComplete() {
        val a = FrameAssembler(3)
        for (i in listOf(0, 1, 300) + (5..20)) a.insert(i.toLong(), frame(i))
        val c = ResendClient()
        val sent = mutableListOf<Command>()
        c.send = { sent += it }
        val t0 = 1_000_000L
        c.poll(a, t0)
        c.poll(a, t0) // 進行中，不重複
        assertEquals(listOf<Command>(Command.Resend(3, 2, 4)), sent)

        // 補傳到範圍最後一個 → 立刻要下一段
        for (i in 2..4) a.insert(i.toLong(), frame(i))
        c.handleResent(StreamPacket(3, 2, 1, (2..4).map(::frame)), a, t0)
        assertEquals(Command.Resend(3, 21, 220), sent.last(), "每次最多 200 個 frame")

        // 最後一包遺失：閒置逾時後重新檢查
        for (i in 21..100) a.insert(i.toLong(), frame(i))
        c.handleResent(StreamPacket(3, 21, 1, listOf(frame(21))), a, t0)
        c.poll(a, t0 + 1_000)
        assertEquals(2, sent.size)
        c.poll(a, t0 + 3_000)
        assertEquals(Command.Resend(3, 101, 299), sent.last())
        assertEquals(3, c.requests)
    }

    @Test fun errorsBusyAndLinkDown() {
        val a = FrameAssembler(3)
        a.insert(5, frame(5))
        val c = ResendClient()
        val sent = mutableListOf<Command>()
        c.send = { sent += it }
        val t0 = 1_000_000L
        c.poll(a, t0)
        c.handleResponse(DeviceMessage.Response(Opcode.RESEND, 1, Result.BUSY), t0)
        c.poll(a, t0 + 500)
        assertEquals(1, sent.size, "busy：等一下再試")
        c.poll(a, t0 + 1_100)
        assertEquals(2, sent.size)

        c.linkDown()
        assertNull(c.inFlight)
        c.poll(a, t0 + 2_000)
        c.handleResponse(DeviceMessage.Response(Opcode.RESEND, 3, Result.NOT_FOUND), t0)
        c.poll(a, t0 + 10_000)
        assertEquals(3, sent.size, "裝置找不到這段：不再要（結束後由讀檔補齊）")
    }
}
