package lab.esp32bleaudio.core

import java.util.UUID
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertTrue

/** 假的 Android GATT：一次只收一個請求，跟 BluetoothGatt 一樣；結果由測試觸發。 */
private class FakeGatt : GattClient {
    val calls = mutableListOf<String>()
    var busy = false
    override var name = "BLEAudio-TEST"
    override var bonded = true

    private fun op(s: String): Boolean {
        if (busy) return false
        busy = true
        calls += s
        return true
    }
    override fun connect(auto: Boolean): Boolean { calls += if (auto) "connect-auto" else "connect"; return true }
    override fun close() { calls += "close"; busy = false }
    override fun createBond(): Boolean { calls += "bond"; return true }
    override fun requestMtu(mtu: Int) = op("mtu")
    override fun discoverServices() = op("discover")
    override fun read(characteristic: UUID) = op("read ${short(characteristic)}")
    override fun subscribe(characteristic: UUID) = op("sub ${short(characteristic)}")
    override fun write(characteristic: UUID, data: Bytes) = op("write ${data.hex()}")
}

private fun short(u: UUID) = when (u) {
    ProtocolV2.AUDIO_UUID -> "audio"; ProtocolV2.STATUS_UUID -> "status"; ProtocolV2.FILE_UUID -> "file"; else -> "$u"
}

class GattLinkTest {
    private val s = ManualScheduler()
    private val g = FakeGatt()
    private val link = GattLink(s)
    private val events = mutableListOf<String>()
    private val states = mutableListOf<LinkState>()

    init {
        link.delegate = object : DeviceLinkDelegate {
            override fun onStateChanged(link: DeviceLink, state: LinkState) { states += state }
            override fun onAudio(link: DeviceLink, data: Bytes) { events += "audio" }
            override fun onStatus(link: DeviceLink, data: Bytes) { events += "status" }
            override fun onEvent(link: DeviceLink, event: String, detail: String) { events += event }
        }
        link.setTarget(g)
        link.connect()
        s.runPending()
    }

    /** 完成目前的請求。 */
    private fun reply(block: GattLink.() -> Unit) { g.busy = false; link.block(); s.runPending() }

    private fun finishSetUp() {
        reply { onServices(true) }
        reply { onRead(ProtocolV2.STATUS_UUID, Bytes.EMPTY, ok = true, authError = false) }
        for (c in listOf(ProtocolV2.STATUS_UUID, ProtocolV2.FILE_UUID, ProtocolV2.AUDIO_UUID)) reply { onSubscribed(c, true, false) }
    }

    private fun ready() {
        reply { onConnected() }
        reply { onMtu(517, true) }
        finishSetUp()
        assertEquals(LinkState.Ready, link.state)
    }

    @Test fun bondedDeviceSetsUpOneRequestAtATimeReadingStatusBeforeSubscribing() {
        ready()
        assertEquals(listOf("connect", "mtu", "discover", "read status", "sub status", "sub file", "sub audio"), g.calls)
        assertEquals(listOf(LinkState.Connecting, LinkState.Discovering, LinkState.Ready), states)
        assertEquals(517, link.mtu)
    }

    @Test fun firstConnectionPairsBeforeAnythingElse() {
        g.bonded = false
        reply { onConnected() }
        assertEquals(listOf("connect", "bond"), g.calls)
        s.advance(20_000) // 使用者慢慢比對數字
        reply { onBond(true) }
        assertEquals("mtu", g.calls.last())
        assertTrue("paired" in events)
    }

    @Test fun rejectedPairingStopsInsteadOfPromptingAgain() {
        g.bonded = false
        reply { onConnected() }
        reply { onDisconnected(19) } // 裝置在一般模式：拒絕後直接斷線
        s.advance(120_000)
        assertEquals(LinkState.Idle, link.state)
        assertTrue("pairing_failed" in events)
        assertEquals(1, g.calls.count { it.startsWith("connect") }, "不自動重連")
    }

    @Test fun controlWritesWaitForEachOther() {
        ready()
        link.sendControl(Bytes(byteArrayOf(1))); link.sendControl(Bytes(byteArrayOf(2))); s.runPending()
        assertEquals("write 01", g.calls.last())
        reply { onWritten(ProtocolV2.CONTROL_UUID, 0) }
        assertEquals("write 02", g.calls.last())
    }

    @Test fun rejectedRequestIsRetried() {
        reply { onConnected() }
        g.busy = true // 系統自己還在忙（例如配對後的 service discovery）
        link.onMtu(517, true); s.runPending()
        assertEquals("mtu", g.calls.last())
        s.advance(500)
        g.busy = false
        s.advance(200)
        assertEquals("discover", g.calls.last())
    }

    @Test fun reconnectsDirectlyThenInBackground() {
        ready()
        g.calls.clear()
        reply { onDisconnected(8) }
        assertEquals(LinkState.WaitingReconnect, link.state)
        s.advance(500)
        assertEquals(listOf("close", "connect"), g.calls)
        reply { onDisconnected(133) } // 直接連線逾時
        s.advance(200)
        assertEquals("connect-auto", g.calls.last())
        assertEquals(1, events.count { it == "disconnected" })
        ready()
    }

    @Test fun userDisconnectDoesNotReconnect() {
        ready()
        link.disconnect(); s.advance(60_000)
        assertEquals(LinkState.Idle, link.state)
        assertEquals("close", g.calls.last())
        link.onNotify(ProtocolV2.AUDIO_UUID, Bytes.EMPTY); s.runPending()
        assertFalse("audio" in events, "關掉之後的 notify 不理會")
    }

    @Test fun lostPairingIsReportedAndStops() {
        reply { onConnected() }
        reply { onMtu(517, true) }
        reply { onServices(true) }
        reply { onRead(ProtocolV2.STATUS_UUID, Bytes.EMPTY, ok = false, authError = true) }
        s.advance(60_000)
        assertEquals(LinkState.Idle, link.state)
        assertTrue("pairing_lost" in events)
        assertEquals("close", g.calls.last())
    }

    @Test fun repeatedEarlyDropsWarnAndBackOff() {
        repeat(3) {
            reply { onConnected() }
            g.busy = false; link.onDisconnected(19); s.runPending()
            s.advance(10_000)
        }
        assertEquals(1, events.count { it == "pairing_suspect" })
        assertEquals("connect", g.calls.last(), "還是繼續重連")
    }

    @Test fun serviceChangedRediscoversAndWaitsWhileMissing() {
        ready()
        link.sendControl(Bytes(byteArrayOf(1))); s.runPending()
        reply { onServiceChanged() }
        assertEquals(LinkState.Discovering, link.state)
        assertEquals("discover", g.calls.last())
        link.onWritten(ProtocolV2.CONTROL_UUID, 0); s.runPending() // 舊請求晚到的結果
        assertEquals("discover", g.calls.last())
        reply { onServices(false) }
        s.advance(3000)
        assertEquals(2, g.calls.takeLastWhile { it == "discover" }.size)
        finishSetUp()
        assertEquals(LinkState.Ready, link.state)
    }

    @Test fun stuckRequestRestartsConnection() {
        reply { onConnected() }
        s.advance(35_500)
        assertTrue("op_timeout" in events)
        assertEquals("connect", g.calls.last())
    }

    @Test fun bluetoothOffThenOn() {
        ready()
        link.setUnavailable("藍牙關閉"); s.runPending()
        assertIs<LinkState.Unavailable>(link.state)
        s.advance(10_000)
        assertEquals("close", g.calls.last())
        link.setUnavailable(null); s.runPending()
        assertEquals("connect", g.calls.last())
    }
}
