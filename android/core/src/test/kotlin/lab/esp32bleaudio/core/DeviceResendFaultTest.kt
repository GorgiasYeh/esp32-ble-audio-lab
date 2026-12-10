package lab.esp32bleaudio.core

import kotlin.math.abs
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertTrue

/** 對應 Swift `DeviceResendFaultTests`（ResendFaultTests.swift 的裝置端部分）。 */
class DeviceResendFaultTest {
    private fun harness() = DeviceHarness { faultSeed = 1 }

    @Test fun resendPacksFramesWithFlag() {
        val h = harness()
        val d = h.device
        d.subscriberCountChanged(1)
        d.shortPress()
        repeat(9) { d.tick() } // frames 0...8
        h.transport.audio.clear()
        h.control(Command.Resend(1, 2, 8), 5)
        while (d.resending) d.pumpFile()
        val packets = h.transport.packets
        assertTrue(packets.all { it.flags == ProtocolV2.StreamFlags.RESEND })
        assertEquals(listOf(2L, 5, 8), packets.map { it.seq }, "MTU 247：每包 3 個 60 bytes 的 frame")
        assertEquals((2..8).map(::frame), packets.flatMap { it.frames })
        assertEquals(Result.OK, h.transport.responses.last().result)
        assertEquals(7, d.resendFramesSent)
    }

    @Test fun resendErrorsAndStoredSession() {
        val h = harness()
        val d = h.device
        d.subscriberCountChanged(1)
        d.shortPress()
        repeat(4) { d.tick() }
        h.control(Command.Resend(9, 0, 1), 1)
        h.control(Command.Resend(1, 0, 4), 2) // 目前只有 4 個 frame
        d.longPress()
        h.transport.audio.clear()
        h.control(Command.Resend(1, 0, 4), 3) // 已結束的段也能補
        while (d.resending) d.pumpFile()
        assertEquals(listOf(Result.NOT_FOUND, Result.BAD_PARAM, Result.OK), h.transport.responses.map { it.result })
        assertEquals(5, h.transport.packets.flatMap { it.frames }.size)
    }

    @Test fun liveHasPriorityOverResend() {
        val h = harness()
        val d = h.device
        val t = h.transport
        d.subscriberCountChanged(1)
        d.shortPress()
        repeat(6) { d.tick() }
        t.accepting = false
        d.tick() // 即時 frame 卡在背壓佇列
        h.control(Command.Resend(1, 0, 5))
        assertEquals(6, t.audio.size)
        t.accepting = true
        d.pumpFile()
        val p = t.packets
        assertEquals(6, p[6].seq, "先補送即時 frame")
        assertEquals(0, p[6].flags and ProtocolV2.StreamFlags.RESEND)
        assertEquals(ProtocolV2.StreamFlags.RESEND, p[7].flags)
    }

    @Test fun setFaultDropAndThrottle() {
        val h = harness()
        val d = h.device
        val t = h.transport
        d.subscriberCountChanged(1)
        h.control(Command.GetInfo, 1)
        h.control(Command.SetFault(1000, 0, 0), 2)
        d.shortPress()
        repeat(10) { d.tick() }
        assertTrue(t.audio.isEmpty(), "全部丟掉")
        assertEquals(10, d.faultDrops)
        assertEquals(0, d.pendingCount, "丟掉 ≠ 背壓，seq 照走")

        h.control(Command.SetFault(0, 0, 100), 3)
        repeat(5) { d.tick() }
        assertTrue(t.audio.isEmpty())
        assertEquals(5, d.pendingCount, "降速 100%：全部卡在背壓佇列")

        h.control(Command.SetFault(0, 0, 0), 4)
        d.tick()
        assertEquals((10L..15L).toList(), t.packets.map { it.seq }, "解除後補送背壓佇列，不跳號")
        assertEquals(List(4) { Result.OK }, t.responses.map { it.result })
        val info = assertIs<DeviceMessage.Body.Info>(t.responses[0].body).info
        assertEquals(1, info.capabilities and ProtocolV2.Capabilities.FAULT_INJECTION)
    }

    @Test fun dropRateIsRoughlyAsConfigured() {
        val h = harness()
        val d = h.device
        d.subscriberCountChanged(1)
        h.control(Command.SetFault(100, 0, 0))
        d.shortPress()
        repeat(2000) { d.tick() }
        val rate = d.faultDrops / 2000.0
        assertTrue(abs(rate - 0.1) <= 0.03, "掉包率 $rate")
        assertEquals(2000, h.transport.audio.size + d.faultDrops)
    }

    /** Swift 沒有這項：同一個種子跟 Swift SplitMix64 產生同樣的數列（故障注入可跨平台重現）。 */
    @Test fun splitMixMatchesReferenceValues() {
        val r = SplitMix64(1)
        // SplitMix64(seed = 1) 的前三個輸出（參考實作的公認值）
        assertEquals(listOf(0x910A2DEC89025CC1uL, 0xBEEB8DA1658EEC67uL, 0xF893A2EEFB32555EuL), List(3) { r.next().toULong() })
    }

    @Test fun faultDisconnectFiresAfterRandomizedDelay() {
        val h = harness()
        val d = h.device
        val drops = mutableListOf<String>()
        d.transport = object : VirtualDeviceTransport by h.transport {
            override fun dropConnection(reason: String) { drops += reason }
        }
        d.subscriberCountChanged(1)
        h.control(Command.SetFault(0, 1000, 0))
        h.scheduler.advance(499)
        assertTrue(drops.isEmpty(), "最早 0.5 倍")
        h.scheduler.advance(1001)
        assertEquals(listOf("fault"), drops, "最晚 1.5 倍")
        assertEquals(1, d.faultDisconnects)
    }
}
