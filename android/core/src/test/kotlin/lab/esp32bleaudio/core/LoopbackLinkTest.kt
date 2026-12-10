package lab.esp32bleaudio.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/** 對應 Swift `LoopbackLinkTests`。Swift 用真的佇列加輪詢等待；這裡用虛擬時間，每個 advance 都是確定的。 */
class LoopbackLinkTest {
    private class Recorder : DeviceLinkDelegate {
        val states = mutableListOf<LinkState>()
        val packets = mutableListOf<StreamPacket>()
        var rawAudio = 0
        val messages = mutableListOf<DeviceMessage>()
        val events = mutableListOf<String>()

        override fun onStateChanged(link: DeviceLink, state: LinkState) { states += state }
        override fun onAudio(link: DeviceLink, data: Bytes) {
            rawAudio++
            StreamPacket.decode(data)?.let { packets += it }
        }
        override fun onStatus(link: DeviceLink, data: Bytes) { DeviceMessage.decode(data)?.let { messages += it } }
        override fun onEvent(link: DeviceLink, event: String, detail: String) { events += event }

        val lastStatus get() = messages.filterIsInstance<DeviceMessage.Status>().lastOrNull()?.status
    }

    private val s = ManualScheduler()

    private fun makeLink(edit: LoopbackLink.Config.() -> Unit = {}): Pair<LoopbackLink, Recorder> {
        val cfg = LoopbackLink.Config().apply {
            connectDelayMs = 10
            device.makeEncoder = { FakeEncoder() }
            edit()
        }
        val link = LoopbackLink(s, cfg)
        val rec = Recorder()
        link.delegate = rec
        return link to rec
    }

    private fun LoopbackLink.connectNow() {
        connect()
        s.advance(10)
        assertEquals(LinkState.Ready, state)
    }

    @Test fun connectReachesReadyAndReceivesStatus() {
        val (link, rec) = makeLink()
        link.connectNow()
        assertEquals(listOf(LinkState.Connecting, LinkState.Discovering, LinkState.Ready), rec.states)
        assertEquals(247, link.mtu)
        assertEquals(listOf("connected", "mtu", "subscribed"), rec.events)
        assertEquals(StatusSnapshot.State.IDLE, rec.lastStatus?.state, "訂閱時裝置主動送狀態快照")
    }

    @Test fun endToEndRecordingAt20ms() {
        val (link, rec) = makeLink()
        link.connectNow()
        link.sendControl(Command.StartRecording.encode(1))
        s.advance(200)
        assertEquals(10, rec.packets.size, "200 ms = 10 個 frame")
        link.sendControl(Command.StopRecording.encode(2))
        s.runPending()
        assertEquals(StatusSnapshot.State.IDLE, rec.lastStatus?.state)
        assertEquals(1, rec.lastStatus?.unsyncedFiles)
        val seqs = rec.packets.map { it.seq }
        assertEquals((0L until seqs.size).toList(), seqs)
        assertNotEquals(0, rec.packets.last().flags and ProtocolV2.StreamFlags.SESSION_END)
        assertTrue("control_write" in rec.events)
    }

    @Test fun outOfRangeKeepsRecordingAndReconnects() {
        val (link, rec) = makeLink()
        link.connectNow()
        link.sendControl(Command.StartRecording.encode(1))
        s.advance(60)
        link.setOutOfRange(true)
        s.runPending()
        assertEquals(LinkState.WaitingReconnect, link.state)
        val before = rec.packets.size
        s.advance(200)
        assertEquals(before, rec.packets.size)
        assertNotNull(link.device.recording)
        assertEquals(DeviceUI.LED.SLOW_BLINK, link.device.ui.led)
        link.setOutOfRange(false)
        s.advance(100)
        assertEquals(LinkState.Ready, link.state)
        assertTrue(rec.packets.size > before + 2)
        assertTrue(rec.packets[before].seq > rec.packets[before - 1].seq + 1, "中間的 frame 只存在裝置上")
        assertTrue("disconnected" in rec.events)
    }

    @Test fun devicePowerOffDropsLinkAndPowerOnReconnects() {
        val (link, _) = makeLink()
        link.connectNow()
        link.device.longPress()
        assertEquals(LinkState.WaitingReconnect, link.state)
        link.device.shortPress()
        s.advance(10)
        assertEquals(LinkState.Ready, link.state)
    }

    @Test fun userDisconnectDoesNotStopRecording() {
        val (link, _) = makeLink()
        link.connectNow()
        link.sendControl(Command.StartRecording.encode(1))
        s.runPending()
        assertNotNull(link.device.recording)
        link.disconnect()
        s.runPending()
        assertEquals(LinkState.Idle, link.state)
        assertNotNull(link.device.recording, "狀態以裝置為準：App 斷線不影響錄音")
        assertEquals(0, link.mtu)
        link.sendControl(Command.StopRecording.encode(2))
        s.runPending()
        assertNotNull(link.device.recording, "未連線時寫不進 Control")
    }

    @Test fun smallMtuTruncatesLikeBle() {
        val (link, rec) = makeLink { mtu = 23 }
        link.connectNow()
        link.device.shortPress()
        s.advance(60)
        assertTrue(rec.rawAudio >= 3)
        assertTrue(rec.packets.isEmpty(), "71 bytes 被截成 20 bytes，解不出完整封包")
    }

    /** Swift 沒有這項：故障注入斷線後，link 自己重連並繼續收。 */
    @Test fun faultDisconnectReconnects() {
        val (link, rec) = makeLink { device.faultSeed = 7 }
        link.connectNow()
        link.sendControl(Command.SetFault(0, 1000, 0).encode(1))
        s.advance(1500)
        assertEquals(1, link.device.faultDisconnects)
        assertTrue("disconnected" in rec.events)
        s.advance(600) // faultReconnectDelay 500 + connectDelay 10
        assertEquals(LinkState.Ready, link.state)
    }
}
