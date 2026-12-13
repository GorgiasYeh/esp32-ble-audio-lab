package lab.esp32bleaudio.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/** 對應 Swift `SelfTestTests`，跑在虛擬時間：等待時把時間往前推。 */
class SelfTestTest {
    private val s = ManualScheduler()

    private fun make(edit: LoopbackLink.Config.() -> Unit = {}): Pair<LoopbackLink, ProtocolSelfTest> {
        val link = LoopbackLink(s, LoopbackLink.Config().apply { device.makeEncoder = { FakeEncoder() }; edit() })
        val t = ProtocolSelfTest(link::sendControl, { link.mtu }, s::nowMs, s::wallMs, s::advance)
        link.delegate = object : DeviceLinkDelegate {
            override fun onStateChanged(link: DeviceLink, state: LinkState) {}
            override fun onAudio(link: DeviceLink, data: Bytes) { t.receiveAudio(data) }
            override fun onStatus(link: DeviceLink, data: Bytes) { t.receiveStatus(data) }
            override fun onFile(link: DeviceLink, data: Bytes) { t.receiveFile(data) }
            override fun onEvent(link: DeviceLink, event: String, detail: String) {}
        }
        link.connect()
        s.advance(1000)
        return link to t
    }

    @Test fun virtualDevicePassesEverythingAndKeepsOtherFiles() {
        val (link, t) = make()
        link.device.shortPress(); s.advance(200); link.device.longPress()
        val before = link.device.storedRecordings.map { it.session }
        val r = t.run()
        assertTrue(r.allPassed, r.markdown)
        assertEquals(22, r.checks.size)
        assertEquals(before, link.device.storedRecordings.map { it.session }, "只刪測試自己錄的那一段")
        assertTrue("通過 22、失敗 0、略過 0" in r.markdown)
    }

    @Test fun refusesToRecordWhileDeviceIsRecording() {
        val (link, t) = make()
        link.device.shortPress()
        val by = t.run().checks.associateBy { it.id }
        assertEquals(ProtocolSelfTest.Outcome.FAIL, by["3"]?.outcome)
        assertEquals(ProtocolSelfTest.Outcome.SKIP, by["10"]?.outcome)
        assertEquals(ProtocolSelfTest.Outcome.SKIP, by["17"]?.outcome)
        assertNotNull(link.device.recording, "使用者的錄音照常進行")
    }

    @Test fun smallMtuIsReported() {
        val (_, t) = make { mtu = 100 }
        val r = t.run()
        assertFalse(r.allPassed)
        assertEquals(ProtocolSelfTest.Outcome.FAIL, r.checks.first { it.id == "2" }.outcome)
    }
}
