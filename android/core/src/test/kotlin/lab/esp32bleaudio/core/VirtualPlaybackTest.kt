package lab.esp32bleaudio.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import lab.esp32bleaudio.core.VirtualDevice.Playback
import lab.esp32bleaudio.core.VirtualDevice.TouchZone

/** 虛擬裝置的本機試聽與同步後保留（ADR 0010）。對應 Swift `VirtualPlaybackTests`。 */
class VirtualPlaybackTest {
    private class H(edit: VirtualDevice.Config.() -> Unit = {}) {
        val h = DeviceHarness { markerMinIntervalMs = 0; edit() }
        val d get() = h.device
        val events = mutableListOf<Playback>()
        init { d.onPlayback = { events += it } }

        /** 錄 n 段，每段 frames 個 tick（session 1...n）。 */
        fun record(n: Int, frames: Int = 3) = repeat(n) {
            d.shortPress()
            repeat(frames) { d.tick() }
            d.longPress()
        }

        val started get() = events.filterIsInstance<Playback.Start>().map { it.session }
        val lastToken get() = events.filterIsInstance<Playback.Start>().last().token
    }

    @Test fun deleteFileKeepsSegmentHiddenFromApp() {
        val x = H()
        x.d.subscriberCountChanged(1)
        x.record(1)
        x.h.control(Command.DeleteFile(1), 1)
        x.h.control(Command.DeleteFile(1), 2)
        x.h.control(Command.ListFiles(0), 3)
        val r = x.h.transport.responses
        assertEquals(listOf(Result.OK, Result.NOT_FOUND, Result.OK), r.map { it.result })
        assertEquals(DeviceMessage.Body.Files(0, 0, emptyList()), r[2].body)
        assertEquals(0, x.h.transport.lastStatus?.unsyncedFiles)
        assertEquals(listOf(1L), x.d.keptRecordings.map { it.session })
        assertEquals(DeviceUI.Screen.Idle(0), x.d.ui.screen)
    }

    @Test fun infoTouchPlaysLatestIncludingKept() {
        val x = H()
        x.d.subscriberCountChanged(1)
        x.record(2)
        x.h.control(Command.DeleteFile(2)) // 最新那段已同步，仍可播
        x.d.touch() // 資訊頁
        assertTrue(assertIs<DeviceUI.Screen.Info>(x.d.ui.screen).canPlay)
        x.d.touch() // 播放最近一段
        assertEquals(listOf(2L), x.started)
        assertEquals(DeviceUI.Screen.Playing(2, 1, 2, false), x.d.ui.screen)
        assertEquals(4, (x.events.last() as Playback.Start).frames.size, "3 個 tick + 停止時最後一個 frame")
    }

    @Test fun infoTouchWithNothingToPlayStaysOnInfo() {
        val x = H()
        x.d.touch(); x.d.touch()
        assertTrue(x.events.isEmpty())
        assertFalse(assertIs<DeviceUI.Screen.Info>(x.d.ui.screen).canPlay)
    }

    @Test fun zonesSkipAndPause() {
        val x = H()
        x.record(3)
        x.d.touch(); x.d.touch()        // 播 3
        x.d.touch(TouchZone.RIGHT)      // 下一段（較舊）→ 2
        x.d.touch(TouchZone.RIGHT)      // → 1
        x.d.touch(TouchZone.RIGHT)      // 到底不動
        x.d.touch(TouchZone.LEFT)       // 上一段（較新）→ 2
        x.d.touch(TouchZone.LEFT)       // → 3
        x.d.touch(TouchZone.LEFT)       // 到頂：重播 3
        x.d.touch(TouchZone.CENTER)     // 暫停
        assertEquals(listOf(3L, 2, 1, 2, 3, 3), x.started)
        assertEquals(Playback.Pause(true), x.events.last())
        assertEquals(DeviceUI.Screen.Playing(3, 1, 3, true), x.d.ui.screen)
    }

    @Test fun finishedPlaysOlderThenReturnsToIdleAndIgnoresStaleToken() {
        val x = H()
        x.record(2)
        x.d.touch(); x.d.touch()            // 播 2
        val first = x.lastToken
        x.d.touch(TouchZone.RIGHT)          // 換到 1
        x.d.playFinished(first)             // 舊段的播完事件：丟掉
        assertEquals(1L, x.d.playingSession)
        x.d.playFinished(x.lastToken)
        assertFalse(x.d.playing)
        assertEquals(listOf(2L, 1), x.started)
        assertEquals(DeviceUI.Screen.Idle(2), x.d.ui.screen)
    }

    @Test fun powerButtonExitsPlayerWithoutRecordingOrPoweringOff() {
        val x = H()
        x.record(1)
        x.d.touch(); x.d.touch()
        x.d.shortPress()
        assertFalse(x.d.playing)
        assertNull(x.d.recording, "短按只退出播放器，不開始錄音")
        x.d.touch(); x.d.touch()
        x.d.longPress()
        assertFalse(x.d.playing)
        assertTrue(x.d.poweredOn, "長按只退出播放器，不關機")
        assertEquals(2, x.events.count { it == Playback.Stop })
    }

    @Test fun appStartRecordingStopsPlayback() {
        val x = H()
        x.d.subscriberCountChanged(1)
        x.record(1)
        x.d.touch(); x.d.touch()
        x.h.control(Command.StartRecording, 5)
        assertEquals(Result.OK, x.h.transport.responses.last().result)
        assertEquals(Playback.Stop, x.events.last())
        assertNotNull(x.d.recording)
    }

    @Test fun reclaimAfterStopDropsOldestKeptNeverUnsynced() {
        // 1 分鐘 = 3000 frames（2999 個 tick + 停止時的最後一個）；容量 3 分鐘、至少留 2 分鐘。
        val x = H { storageMinutes = 3; minFreeMinutes = 2 }
        x.d.subscriberCountChanged(1)
        x.record(1, 2999)
        x.h.control(Command.DeleteFile(1))
        assertEquals(listOf(1L), x.d.keptRecordings.map { it.session }, "還剩 2 分鐘，不回收")
        x.record(1, 2999) // 停止後只剩 1 分鐘 → 回收已同步的 1
        assertTrue(x.d.keptRecordings.isEmpty())
        assertEquals(listOf(2L), x.d.storedRecordings.map { it.session }, "未同步的段不回收")
    }

    @Test fun maxKeptFilesDropsOldest() {
        val x = H { maxKeptFiles = 2 }
        x.d.subscriberCountChanged(1)
        x.record(3)
        for (s in 1L..3L) x.h.control(Command.DeleteFile(s))
        assertEquals(listOf(2L, 3), x.d.keptRecordings.map { it.session })
    }

    @Test fun playerDefersFullRefresh() {
        val x = H()
        val refreshes = mutableListOf<EPaperRefresh>()
        x.record(3)
        x.d.touch(); x.d.touch()
        x.d.onUIChange = { _, r -> refreshes += r }
        repeat(6) { x.d.touch(TouchZone.RIGHT); x.d.touch(TouchZone.LEFT) }
        assertEquals(12, refreshes.size)
        assertFalse(EPaperRefresh.FULL in refreshes, "播放器內連續操作不插入全刷（最多累積 30 次局刷）")
    }
}
