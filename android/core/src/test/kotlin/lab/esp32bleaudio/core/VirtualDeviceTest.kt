package lab.esp32bleaudio.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** 對應 Swift `VirtualDeviceTests`。時間相關的測試用虛擬時間，不用 sleep。 */
class VirtualDeviceTest {
    // 錄音與串流

    @Test fun startFromAppStreamsAndStopSendsEndPacket() {
        val h = DeviceHarness()
        val d = h.device
        d.subscriberCountChanged(1)
        d.tick() // 尚未開始，不送
        h.control(Command.StartRecording, 7)
        repeat(5) { d.tick() }
        h.control(Command.StopRecording, 8)
        val t = h.transport
        val packets = t.packets
        assertEquals(listOf(0L, 1, 2, 3, 4, 5), packets.map { it.seq })
        assertTrue(packets.all { it.session == 1L })
        assertEquals(ProtocolV2.StreamFlags.SESSION_START, packets[0].flags)
        assertEquals(0, packets[1].flags)
        assertEquals(ProtocolV2.StreamFlags.SESSION_END, packets.last().flags)
        assertEquals(listOf(FakeEncoder.payload(3, 60)), packets[3].frames)

        assertEquals(listOf(7, 8), t.responses.map { it.reqId })
        assertEquals(List(2) { DeviceMessage.Body.Session(1) }, t.responses.map { it.body })
        assertTrue(DeviceMessage.SessionStarted(1, 0, Source.APP) in t.messages)
        assertTrue(DeviceMessage.SessionStopped(1, 6, StopReason.USER, Source.APP) in t.messages)
        assertEquals(StatusSnapshot.State.IDLE, t.lastStatus?.state)
        assertEquals(1, t.lastStatus?.unsyncedFiles)
        assertEquals(6, d.storedRecordings.first().frames.size)
    }

    @Test fun recordingContinuesOfflineAndStreamResumesAtCurrentFrame() {
        val h = DeviceHarness()
        val d = h.device
        d.subscriberCountChanged(1)
        h.control(Command.StartRecording)
        d.tick(); d.tick()
        d.subscriberCountChanged(0)
        assertEquals(DeviceUI.LED.SLOW_BLINK, d.ui.led)
        assertEquals(DeviceUI.Screen.Recording(0, 0, offline = true), d.ui.screen)
        d.tick(); d.tick(); d.tick()
        d.subscriberCountChanged(1)
        assertEquals(DeviceUI.LED.ON, d.ui.led)
        d.tick()
        assertEquals(listOf(0L, 1, 5), h.transport.packets.map { it.seq }, "離線期間照錄，重連後從目前 frame 繼續")
        assertEquals(6, d.recording?.frames?.size)
        assertEquals(5, h.transport.lastStatus?.frames, "重新訂閱時先送狀態快照")
    }

    @Test fun controlErrors() {
        val h = DeviceHarness()
        h.device.subscriberCountChanged(1)
        h.control(Command.StopRecording, 1)
        h.control(Command.AddMarker, 2)
        h.control(Command.StartRecording, 3)
        h.control(Command.StartRecording, 4)
        h.control(Command.ReadFile(1, 0, 0), 5) // 錄音中的段不能讀
        h.device.handleControl(Bytes(0x7F, 6))
        h.device.handleControl(Bytes(0x04, 7, 1)) // setTime 參數不足
        val r = h.transport.responses
        assertEquals(
            listOf(Result.INVALID_STATE, Result.INVALID_STATE, Result.OK, Result.INVALID_STATE, Result.INVALID_STATE,
                Result.UNKNOWN_OPCODE, Result.BAD_PARAM),
            r.map { it.result },
        )
        assertEquals(0x7F, r[5].rawOpcode)
        assertEquals(listOf(1, 2, 3, 4, 5, 6, 7), r.map { it.reqId })
    }

    @Test fun setTimeAndInfo() {
        val h = DeviceHarness()
        val d = h.device
        val unix = h.scheduler.wallMs() / 1000
        d.subscriberCountChanged(1)
        h.control(Command.GetInfo, 1)
        h.control(Command.SetTime(unix, 480), 2)
        h.control(Command.StartRecording, 3)
        val info = assertIs<DeviceMessage.Body.Info>(h.transport.responses[0].body).info
        assertEquals(ProtocolV2.VERSION_MINOR, info.protoMinor)
        assertEquals("virtual-0.2", info.firmware)
        assertNotNull(d.ui.clockMs)
        assertTrue(d.snapshot.timeValid)
        val started = h.transport.messages.filterIsInstance<DeviceMessage.SessionStarted>().first()
        assertEquals(unix, started.startUnix)
    }

    @Test fun markersFromTouchAndApp() {
        val h = DeviceHarness { markerMinIntervalMs = 0 }
        val d = h.device
        val flashes = mutableListOf<DeviceUI.Flash>()
        d.onFlash = { flashes += it }
        d.subscriberCountChanged(1)
        h.control(Command.StartRecording)
        d.tick(); d.tick()
        d.touch()
        d.tick()
        h.control(Command.AddMarker, 9)
        val markers = h.transport.messages.filterIsInstance<DeviceMessage.Marker>()
        assertEquals(listOf(2L, 3), markers.map { it.frame })
        assertEquals(listOf(1, 2), markers.map { it.index })
        assertEquals(listOf(Source.DEVICE, Source.APP), markers.map { it.source })
        assertEquals(listOf(DeviceUI.Flash.MARKER, DeviceUI.Flash.MARKER), flashes)
        assertEquals(DeviceUI.Screen.Recording(0, 2, offline = false), d.ui.screen)
    }

    @Test fun markerDebounce() {
        val h = DeviceHarness { markerMinIntervalMs = 10_000 }
        val d = h.device
        d.subscriberCountChanged(1)
        h.control(Command.StartRecording)
        d.touch(); d.touch(); d.touch()
        assertEquals(1, d.recording?.markers?.size)
        h.scheduler.advance(10_000)
        d.touch()
        assertEquals(2, d.recording?.markers?.size, "間隔夠了就可以再標記")
    }

    @Test fun minuteRolloverUpdatesScreenAndStatus() {
        val h = DeviceHarness()
        val d = h.device
        val refreshes = mutableListOf<EPaperRefresh>()
        d.subscriberCountChanged(1)
        h.control(Command.StartRecording)
        d.onUIChange = { _, r -> refreshes += r }
        repeat(3000) { d.tick() }
        assertEquals(DeviceUI.Screen.Recording(1, 0, offline = false), d.ui.screen)
        assertEquals(listOf(EPaperRefresh.PARTIAL), refreshes, "一分鐘只刷新一次")
        assertEquals(3000, h.transport.lastStatus?.frames)
    }

    // 按鍵（虛擬時間）

    @Test fun buttonShortPressStartsLongPressStops() {
        val h = DeviceHarness { shortPressMaxMs = 200; longPressMs = 300 }
        val d = h.device
        val flashes = mutableListOf<DeviceUI.Flash>()
        d.onFlash = { flashes += it }
        d.setPowerButton(true); d.setPowerButton(false)
        assertNotNull(d.recording)
        assertEquals(Source.DEVICE, d.lastSource)

        // 錄音中短按無作用
        d.setPowerButton(true); d.setPowerButton(false)
        assertNotNull(d.recording)

        // 長按：按住滿 300 ms 當下就停止（不等放開）
        d.setPowerButton(true)
        h.scheduler.advance(299)
        assertNotNull(d.recording)
        h.scheduler.advance(1)
        assertNull(d.recording)
        d.setPowerButton(false)
        assertNull(d.recording, "放開時不會再觸發短按")
        assertEquals(listOf(DeviceUI.Flash.ACK), flashes)
    }

    @Test fun holdBetweenShortAndLongDoesNothing() {
        val h = DeviceHarness { shortPressMaxMs = 50; longPressMs = 500 }
        val d = h.device
        d.setPowerButton(true)
        h.scheduler.advance(150)
        d.setPowerButton(false)
        h.scheduler.advance(500)
        assertNull(d.recording)
        assertTrue(d.poweredOn)
    }

    @Test fun longPressWhenIdlePowersOffWithFullRefresh() {
        val h = DeviceHarness { longPressMs = 50 }
        val d = h.device
        val refreshes = mutableListOf<EPaperRefresh>()
        d.onUIChange = { _, r -> refreshes += r }
        d.setPowerButton(true)
        h.scheduler.advance(150)
        d.setPowerButton(false)
        assertFalse(d.poweredOn)
        assertEquals(DeviceUI.Screen.Off(0, null, 87), d.ui.screen)
        assertEquals(EPaperRefresh.FULL, refreshes.last())
        assertEquals(listOf(false), h.transport.power)
        // 關機時短按 = 開機
        d.shortPress()
        assertTrue(d.poweredOn)
        assertEquals(listOf(false, true), h.transport.power)
    }

    @Test fun touchWhenIdleShowsInfoThenReturns() {
        val h = DeviceHarness { infoPageMs = 100 }
        val d = h.device
        d.touch()
        assertIs<DeviceUI.Screen.Info>(d.ui.screen)
        h.scheduler.advance(99)
        assertIs<DeviceUI.Screen.Info>(d.ui.screen)
        h.scheduler.advance(1)
        assertEquals(DeviceUI.Screen.Idle(0), d.ui.screen)
    }

    // 背壓

    @Test fun backpressureQueuesWithoutSkippingSeq() {
        val h = DeviceHarness()
        val d = h.device
        val t = h.transport
        d.subscriberCountChanged(1)
        h.control(Command.StartRecording)
        d.tick()
        t.accepting = false
        repeat(3) { d.tick() }
        assertEquals(3, d.pendingCount)
        t.accepting = true
        d.transportReady()
        d.tick()
        assertEquals(listOf(0L, 1, 2, 3, 4), t.packets.map { it.seq })
        assertEquals(0, d.pendingCount)
        assertTrue(d.backpressureEvents > 0)
    }

    @Test fun pendingLimitDropsOldest() {
        val h = DeviceHarness { pendingLimit = 2 }
        val d = h.device
        val t = h.transport
        d.subscriberCountChanged(1)
        h.control(Command.StartRecording)
        t.accepting = false
        repeat(4) { d.tick() }
        t.accepting = true
        d.transportReady()
        assertEquals(listOf(2L, 3), t.packets.map { it.seq })
        assertEquals(2, d.droppedLocal)
    }

    // 刷新策略

    @Test fun refreshPolicyFullEveryTenPartials() {
        val p = EPaperRefreshPolicy(10)
        val seq = List(12) { p.next(false) }
        assertEquals(1, seq.count { it == EPaperRefresh.FULL })
        assertEquals(EPaperRefresh.FULL, seq[10])
        assertEquals(EPaperRefresh.FULL, p.next(true))
    }

    /** Swift 沒有這項：開啟計時器時，虛擬時間 1 秒 = 50 個 frame。 */
    @Test fun timerTicksEvery20ms() {
        val h = DeviceHarness { usesTimer = true }
        h.device.subscriberCountChanged(1)
        h.control(Command.StartRecording)
        h.scheduler.advance(1000)
        assertEquals(50, h.device.recording?.frames?.size)
        h.control(Command.StopRecording)
        h.scheduler.advance(1000)
        assertEquals(51, h.device.storedRecordings.single().frames.size, "停止後計時器不再跑（+1 是停止時的最後一個 frame）")
    }
}
