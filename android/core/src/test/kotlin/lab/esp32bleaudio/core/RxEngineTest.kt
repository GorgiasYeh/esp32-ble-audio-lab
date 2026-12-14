package lab.esp32bleaudio.core

import java.io.File
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** 端到端：虛擬裝置 + LoopbackLink + App 端邏輯，全部跑在虛擬時間上。 */
class RxEngineTest {
    private val root = tempDir()
    private val s = ManualScheduler()
    private val files = RecordingFiles(File(root, "recordings"))

    @AfterTest fun cleanup() { root.deleteRecursively() }

    private fun make(edit: LoopbackLink.Config.() -> Unit = {}): Pair<LoopbackLink, RxEngine> {
        val link = LoopbackLink(s, LoopbackLink.Config().apply { device.faultSeed = 42; edit() })
        val e = RxEngine(link, s, files, File(root, "logs"))
        e.connect()
        s.advance(1000)
        assertTrue(e.snapshot.ready)
        return link to e
    }

    private fun RxEngine.record(ms: Long) {
        startRecording(); s.advance(ms)
        stopRecording(); s.runPending()
    }

    private fun frames(m: RecordingMeta) = Baf.decode(Bytes(files.baf(m).readBytes()))!!.frames

    @Test fun recordThenSyncReplacesLiveFileAndDeletesOnDevice() {
        val (link, e) = make()
        assertEquals(true, e.snapshot.device?.timeValid, "連上就對時")
        e.startRecording(); s.advance(2000)
        assertEquals(99, e.snapshot.liveFile?.frames) // 快照每秒更新一次，這次更新排在同一毫秒的第 100 個 frame 之前
        e.addMarker(); s.advance(1000)
        e.stopRecording(); s.advance(5000)
        val m = files.list().single()
        assertEquals(true, m.syncedFromDevice)
        assertEquals(151, m.frames)
        assertEquals(listOf(100L), m.markers)
        assertEquals(List(151, ::frame), frames(m))
        assertTrue(link.device.storedRecordings.isEmpty())
        assertEquals(0, e.snapshot.device?.unsyncedFiles)
        assertNull(e.snapshot.lastError)
    }

    /** 轉文字靠這個自動開始：即時那段結束一次，換成裝置的完整檔再一次。 */
    @Test fun savedRecordingsAreReportedForTranscription() {
        val (link, e) = make()
        val saved = ArrayList<RecordingMeta>()
        e.onRecordingSaved = { saved += it }
        e.startRecording(); s.advance(1000)
        link.setOutOfRange(true); s.advance(1000)
        link.setOutOfRange(false); s.advance(3000)
        e.stopRecording(); s.advance(20_000)
        assertEquals(listOf(null, true), saved.map { it.syncedFromDevice })
        assertEquals(1, saved.map { it.id }.toSet().size, "同一段錄音")
        assertEquals(files.list().single(), saved.last())
    }

    /** P4 驗收條件（ADR 0007）：10% 掉包 + 隨機斷線下錄完，最終檔案缺 0 frame。 */
    @Test fun dropsAndDisconnectsStillEndWithEveryFrame() {
        val (_, e) = make()
        e.setFault(VirtualDevice.Fault(dropPermille = 100, disconnectAfterMs = 10_000))
        e.record(60_000)
        s.advance(120_000)
        val snap = e.snapshot
        assertTrue(snap.disconnects > 2, "斷線 ${snap.disconnects} 次")
        assertTrue(snap.resendRequests > 0)
        val m = files.list().single()
        assertEquals(true, m.syncedFromDevice)
        assertEquals(0, m.lostFrames)
        assertEquals(List(3001, ::frame), frames(m))
    }

    /** 只靠補傳（錄音中還沒同步）就把缺口補回來。 */
    @Test fun resendFillsGapWhileStillRecording() {
        val (link, e) = make()
        e.startRecording(); s.advance(1000)
        link.setOutOfRange(true); s.advance(3000)
        link.setOutOfRange(false); s.advance(3000)
        val live = assertNotNull(e.snapshot.liveFile)
        assertEquals(0, live.lostFrames)
        assertTrue(live.recoveredFrames!! >= 150, "補回 ${live.recoveredFrames}")
        assertEquals(0, e.snapshot.lost)
        assertEquals(1, files.list().size)
    }

    @Test fun throttledStopLeavesOneRecording() {
        val (_, e) = make()
        e.setFault(VirtualDevice.Fault(throttlePercent = 80))
        e.record(5000)
        s.advance(60_000)
        val m = files.list().single()
        assertEquals(0, m.lostFrames)
        assertEquals(251, m.frames)
    }

    @Test fun commandsWhileDisconnectedReportErrorAndLogIsWritten() {
        val (_, e) = make()
        e.disconnect(); s.runPending()
        e.startRecording(); s.runPending()
        assertEquals("未連線，無法送出指令", e.snapshot.lastError)
        val first = e.snapshot.logFile
        e.newLogFile(); s.runPending()
        assertTrue(first != e.snapshot.logFile)
        val rows = File(root, "logs/$first").readLines()
        assertEquals(StatsLogger.HEADER, rows[0])
        assertTrue(rows.any { ",subscribed," in it })
        val columns = StatsLogger.HEADER.split(",").size
        assertTrue(rows.drop(1).all { it.substringBefore('"').split(",").size == columns }, "每列欄位數相同")
    }

    @Test fun unpairRunsCleanupOnceAndStaysDisconnected() {
        val (_, e) = make()
        var done = 0
        e.unpair { done++ }; e.unpair { done++ }
        s.advance(5000)
        assertEquals(1, done)
        assertEquals(LinkState.Idle, e.snapshot.link)
        e.unpair { done++ }; s.runPending() // 沒連線也能清手機這邊
        assertEquals(2, done)
    }

    @Test fun switchingLinkFinishesLiveRecordingAndIgnoresOldLink() {
        val (old, e) = make()
        e.startRecording(); s.advance(1000)
        val new = LoopbackLink(s, LoopbackLink.Config().apply { device.name = "Second" })
        e.switchLink(new); s.advance(1000)
        assertEquals("Second", e.snapshot.deviceName)
        assertTrue(e.snapshot.ready)
        assertEquals(LinkState.Idle, old.state)
        assertNull(e.snapshot.liveFile, "新裝置沒在錄，舊的那段收尾")
        assertEquals(1, files.list().size)
        assertEquals(false, e.snapshot.recording)
        old.connect(); s.advance(1000)
        old.device.shortPress(); s.advance(2000) // 舊裝置自己又錄起來：跟 App 無關
        assertNull(e.snapshot.liveFile)
        assertEquals(1, files.list().size)
    }
}
