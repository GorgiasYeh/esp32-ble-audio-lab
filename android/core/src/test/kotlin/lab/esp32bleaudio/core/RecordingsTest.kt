package lab.esp32bleaudio.core

import java.io.File
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class RecordingsTest {
    private val dir = tempDir()
    private val files = RecordingFiles(dir)
    private val s = ManualScheduler()

    @AfterTest fun cleanup() { dir.deleteRecursively() }

    /** Swift `JSONEncoder` 對 iOS `RecordingMeta` 的實際輸出（2026-12-12 用 swiftc 跑出來的）。 */
    private val swiftJson = """{"fileName":"S3-20261210-160411.baf","receivedAt":818582651.5,"startUnix":1796889851,"deviceName":"VirtualDevice","crc32":4000000000,"lostFrames":2,"markers":[149,300],"recoveredFrames":5,"complete":true,"size":49000,"frames":809,"joinedLate":false,"session":3}"""

    private fun packet(session: Long, seq: Long, n: Int = 1, flags: Int = 0) =
        StreamPacket(session, seq, flags, List(n) { frame(seq.toInt() + it) })

    private fun pulled(session: Long, startUnix: Long, frames: Int): FileSyncClient.Pulled {
        val data = Baf.encode(RecordingFileHeader(session, startUnix), List(frames, ::frame))
        return FileSyncClient.Pulled(FileEntry(session, startUnix, frames.toLong(), data.size.toLong(), CRC32.checksum(data), 1), data, listOf(2))
    }

    @Test fun readsSwiftMetadataAndRoundTrips() {
        File(dir, "S3-20261210-160411.json").writeText(swiftJson)
        val m = files.list().single()
        assertEquals(1_796_889_851_500, m.receivedAtMs)
        assertEquals(4_000_000_000, m.crc32)
        assertNull(m.syncedFromDevice)
        files.saveMeta(m.copy(syncedFromDevice = true))
        assertEquals(m.copy(syncedFromDevice = true), files.list().single())
        files.saveMeta(m)
        assertFalse("syncedFromDevice" in File(dir, "S3-20261210-160411.json").readText(), "null 省略，跟 Swift 的 Optional 一樣")
    }

    @Test fun ignoresSidecarsBrokenFilesAndPathEscapes() {
        File(dir, "S3-20261210-160411.transcript.json").writeText("{}")
        File(dir, "broken.json").writeText("{")
        File(dir, "evil.json").writeText(swiftJson.replace("S3-20261210-160411.baf", "../evil.baf"))
        assertTrue(files.list().isEmpty())
    }

    @Test fun deleteRemovesSidecarsButNotSimilarNames() {
        val m = files.merge(pulled(1, 1000, 3), "D", 5_000_000)
        val base = m.fileName.removeSuffix(".baf")
        File(dir, "$base.transcript.json").writeText("{}")
        File(dir, "$base-2.baf").writeText("other")
        files.delete(m)
        assertEquals(listOf("$base-2.baf"), dir.list()!!.toList())
    }

    @Test fun recorderFillsGapFromResendAndPadsTail() {
        val r = LiveRecorder(files, s)
        r.sessionStarted(1, 1000)
        assertFalse(r.handle(packet(1, 0, 2)))
        assertTrue(r.handle(packet(1, 4)), "2、3 缺")
        r.handleResent(packet(1, 2, 1, ProtocolV2.StreamFlags.RESEND))
        r.marker(1, 4)
        r.sessionStopped(1, 6)
        val m = files.list().single()
        assertEquals(listOf(6L, 2L, 1L), listOf(m.frames, m.lostFrames, m.recoveredFrames), "缺 3 與尾巴 5")
        assertTrue(m.complete)
        assertEquals(listOf(4L), m.markers)
        val baf = Bytes(files.baf(m).readBytes())
        assertEquals(CRC32.checksum(baf), m.crc32)
        assertEquals(listOf(frame(0), frame(1), frame(2), Bytes.EMPTY, frame(4), Bytes.EMPTY), Baf.decode(baf)!!.frames)
    }

    /** 背壓時最後幾包音訊比 sessionStopped 晚到：不能多出一筆殘段（Swift 版沒有擋）。 */
    @Test fun lateAudioAfterStopDoesNotCreateAnotherRecording() {
        val r = LiveRecorder(files, s)
        r.sessionStarted(1, 1000)
        r.handle(packet(1, 0))
        r.sessionStopped(1, 3)
        s.advance(1000) // 檔名以秒為單位：沒擋住的話會是另一個檔
        r.handle(packet(1, 1))
        r.status(StatusSnapshot())
        assertEquals(1, files.list().size)
        r.sessionStarted(1, 2000) // 裝置重開後段號重複：照常開新的一段
        r.handle(packet(1, 0))
        assertEquals(2, files.list().size)
    }

    @Test fun periodicSaveEvery10Seconds() {
        val r = LiveRecorder(files, s)
        r.handle(packet(1, 5))
        assertTrue(r.meta!!.joinedLate)
        s.advance(9_999); r.periodicSave()
        assertEquals(0, files.list().single().frames)
        s.advance(1); r.periodicSave()
        assertEquals(6, files.list().single().frames)
    }

    @Test fun mergeReplacesLiveCopyOfSameSessionOnly() {
        val r = LiveRecorder(files, s)
        r.deviceName = { "D" }
        r.sessionStarted(1, 1000)
        r.handle(packet(1, 0)); r.handle(packet(1, 4))
        r.sessionStopped(1, 6)
        val m = files.merge(pulled(1, 1000, 6), "D", s.wallMs())
        assertEquals(m, files.list().single(), "換掉即時串流那份")
        assertEquals(0, m.lostFrames)
        assertEquals(true, m.syncedFromDevice)
        files.merge(pulled(1, 9999, 6), "D", s.wallMs())
        files.merge(pulled(1, 1000, 6), "Other", s.wallMs() + 5000)
        assertTrue(files.list().count() >= 2, "開始時間不同是另一段")
    }

    @Test fun duplicatesPreferSyncedCopy() {
        val live = RecordingFiles.newMeta(1, "", 0, 0, 0, false).copy(size = 10, crc32 = 5)
        val synced = live.copy(fileName = "b.baf", syncedFromDevice = true)
        assertEquals(listOf(live), RecordingFiles.duplicates(listOf(live, synced)))
        assertTrue(RecordingFiles.duplicates(listOf(live.copy(crc32 = 6), synced)).isEmpty())
    }
}
