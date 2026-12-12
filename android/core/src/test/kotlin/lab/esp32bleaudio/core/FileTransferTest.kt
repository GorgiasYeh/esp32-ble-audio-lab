package lab.esp32bleaudio.core

import java.io.File
import java.nio.file.Files
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertTrue
import kotlin.test.fail

fun tempDir(): File = Files.createTempDirectory("erhyu").toFile()

/** 裝置端 listFiles / readFile / deleteFile / getMarkers。對應 Swift `DeviceFileTests`。 */
class DeviceFileTest {
    private fun harness(edit: VirtualDevice.Config.() -> Unit = {}) = DeviceHarness { markerMinIntervalMs = 0; edit() }

    /** 錄 n 段，每段 frames 個 frame、第 1 個 frame 時加一個標記。 */
    private fun record(d: VirtualDevice, n: Int, frames: Int) = repeat(n) {
        d.shortPress()
        d.tick()
        d.touch()
        repeat(frames - 1) { d.tick() }
        d.longPress()
    }

    private val FakeTransport.chunks get() = files.mapNotNull(FileChunk::decode)
    private fun join(c: List<FileChunk>) = c.fold(Bytes.EMPTY) { a, x -> a + x.data }
    private fun slice(b: Bytes, r: IntRange) = Bytes(b.toByteArray().sliceArray(r))

    @Test fun listFilesPagesAndIncludesActiveRecording() {
        val h = harness(); val d = h.device
        h.transport.maxNotifyLength = 182 // MTU 185 → 每頁 7 筆
        d.subscriberCountChanged(1)
        record(d, 8, 3)
        d.shortPress() // 第 9 段錄音中
        h.control(Command.ListFiles(0), 1)
        h.control(Command.ListFiles(7), 2)
        val pages = h.transport.responses.map { assertIs<DeviceMessage.Body.Files>(it.body) }
        assertEquals(listOf(9, 9), pages.map { it.total })
        assertEquals(7, pages[0].entries.size)
        assertEquals(listOf(8L, 9), pages[1].entries.map { it.session })
        assertEquals(listOf(false, true), pages[1].entries.map { it.recording })
        val e = pages[0].entries[0]
        assertEquals(4, e.frames, "停止時多一個最後的 frame")
        assertEquals(1, e.markers)
        assertEquals(CRC32.checksum(d.storedRecordings[0].fileData), e.crc32)
        assertEquals(d.storedRecordings[0].fileData.size.toLong(), e.size)
    }

    @Test fun readFileSendsContiguousChunksWithBackpressure() {
        val h = harness { fileChunksPerPump = 3 }; val d = h.device; val t = h.transport
        t.maxNotifyLength = 40 // 每塊 32 bytes
        d.subscriberCountChanged(1)
        record(d, 1, 20)
        h.control(Command.ReadFile(1, 0, 0), 5)
        assertTrue(d.transferring)
        assertEquals(true, t.lastStatus?.syncing)
        assertEquals(DeviceUI.LED.SYNC_PULSE, d.ui.led)
        assertIs<DeviceUI.Screen.Syncing>(d.ui.screen)
        d.pumpFile()
        t.acceptingFiles = false
        d.pumpFile()
        t.acceptingFiles = true
        while (d.transferring) d.pumpFile()
        val file = d.storedRecordings[0].fileData
        assertEquals(DeviceMessage.Body.ReadFile(file.size.toLong()), t.responses.last().body)
        assertTrue(t.chunks.all { it.data.size <= 32 })
        assertEquals(t.chunks.indices.map { it * 32L }, t.chunks.map { it.offset }, "連續、不重複")
        assertEquals(file, join(t.chunks))
        assertEquals(false, t.lastStatus?.syncing)
        assertEquals(DeviceUI.Screen.Idle(1), d.ui.screen)
    }

    @Test fun readFileOffsetAndLength() {
        val h = harness(); val d = h.device
        d.subscriberCountChanged(1)
        record(d, 1, 10)
        h.control(Command.ReadFile(1, 100, 50))
        while (d.transferring) d.pumpFile()
        val file = d.storedRecordings[0].fileData
        h.control(Command.ReadFile(1, file.size.toLong(), 0))
        assertEquals(100, h.transport.chunks.first().offset)
        assertEquals(slice(file, 100..149), join(h.transport.chunks))
        assertEquals(DeviceMessage.Body.ReadFile(0), h.transport.responses.last().body, "從檔尾讀：長度 0，立刻結束")
        assertFalse(d.transferring)
    }

    @Test fun fileErrors() {
        val h = harness(); val d = h.device
        d.subscriberCountChanged(1)
        record(d, 1, 5)
        d.shortPress() // session 2 錄音中
        val cmds = listOf(
            Command.ReadFile(9, 0, 0), Command.ReadFile(2, 0, 0), Command.ReadFile(1, 99_999, 0), Command.ReadFile(1, 0, 0),
            Command.ReadFile(1, 0, 0), Command.DeleteFile(2), Command.DeleteFile(9), Command.GetMarkers(9, 0),
        )
        cmds.forEachIndexed { i, c -> h.control(c, i + 1) }
        assertEquals(
            listOf(Result.NOT_FOUND, Result.INVALID_STATE, Result.BAD_PARAM, Result.OK, Result.OK, Result.INVALID_STATE,
                Result.NOT_FOUND, Result.NOT_FOUND),
            h.transport.responses.map { it.result }, "第二個 readFile 取代第一個",
        )
    }

    @Test fun deleteAndMarkers() {
        val h = harness(); val d = h.device
        d.subscriberCountChanged(1)
        d.shortPress()
        d.tick(); d.touch(); d.tick(); d.tick(); d.touch()
        d.longPress()
        h.control(Command.GetMarkers(1, 0), 1)
        h.control(Command.GetMarkers(1, 1), 2)
        h.control(Command.DeleteFile(1), 3)
        val r = h.transport.responses
        assertEquals(DeviceMessage.Body.Markers(2, 0, listOf(1, 3)), r[0].body)
        assertEquals(DeviceMessage.Body.Markers(2, 1, listOf(3)), r[1].body)
        assertEquals(Result.OK, r[2].result)
        assertTrue(d.storedRecordings.isEmpty())
        assertEquals(0, h.transport.lastStatus?.unsyncedFiles)
    }

    @Test fun disconnectCancelsTransfer() {
        val h = harness(); val d = h.device
        d.subscriberCountChanged(1)
        record(d, 1, 50)
        h.control(Command.ReadFile(1, 0, 0))
        d.pumpFile()
        d.subscriberCountChanged(0)
        assertFalse(d.transferring)
        assertEquals(1, d.storedRecordings.size, "沒傳完就不刪")
    }
}

/** App 端，手動模擬裝置回應。對應 Swift `FileSyncClientTests`。 */
class FileSyncClientTest {
    private val dir = tempDir()
    private var now = 0L
    private val sent = mutableListOf<Command>()
    private val raw = ByteArray(1000) { (it % 251).toByte() }
    private val file = Bytes(raw)
    private val entry = FileEntry(4, 1000, 10, 1000, CRC32.checksum(file), 1)

    @AfterTest fun cleanup() { dir.deleteRecursively() }

    private fun client() = FileSyncClient(dir) { now }.also { it.send = { c -> sent += c } }
    private fun ok(op: Opcode, body: DeviceMessage.Body = DeviceMessage.Body.None) = DeviceMessage.Response(op, 0, Result.OK, body)
    private fun chunks(from: Int, to: Int) = (from until to step 100).map {
        FileChunk(4, it.toLong(), Bytes(raw.copyOfRange(it, minOf(it + 100, to))))
    }
    private fun FileSyncClient.listed(vararg e: FileEntry) =
        handleResponse(ok(Opcode.LIST_FILES, DeviceMessage.Body.Files(e.size, 0, e.toList())))
    private fun FileSyncClient.reading(n: Long) = handleResponse(ok(Opcode.READ_FILE, DeviceMessage.Body.ReadFile(n)))
    private fun FileSyncClient.noMarkers() = handleResponse(ok(Opcode.GET_MARKERS, DeviceMessage.Body.Markers(0, 0, emptyList())))

    @Test fun fullFlowWithPagingVerifyMarkersAndDelete() {
        val c = client()
        val pulled = mutableListOf<FileSyncClient.Pulled>()
        c.onPulled = { pulled += it; true }
        c.start()
        assertEquals(Command.ListFiles(0), sent.last())
        c.handleResponse(ok(Opcode.LIST_FILES, DeviceMessage.Body.Files(2, 0, listOf(entry))))
        assertEquals(Command.ListFiles(1), sent.last(), "還有下一頁")
        c.handleResponse(ok(Opcode.LIST_FILES, DeviceMessage.Body.Files(2, 1, listOf(FileEntry(5, 0, 3, 0, 0, 0, recording = true)))))
        assertEquals(Command.ReadFile(4, 0, 0), sent.last(), "錄音中的段不讀")
        c.reading(1000)
        chunks(0, 1000).forEach(c::handleChunk)
        assertEquals(Command.GetMarkers(4, 0), sent.last())
        c.handleResponse(ok(Opcode.GET_MARKERS, DeviceMessage.Body.Markers(1, 0, listOf(7))))
        assertEquals(file, pulled.single().data)
        assertEquals(listOf(7L), pulled.single().markers)
        assertEquals(Command.DeleteFile(4), sent.last())
        c.handleResponse(ok(Opcode.DELETE_FILE))
        assertEquals(FileSyncClient.Phase.Idle, c.phase)
        assertEquals(1, c.completedCount)
        assertTrue(dir.list().orEmpty().isEmpty(), "收完清掉暫存")
    }

    @Test fun resumeFromPartialAfterAppRestart() {
        client().run {
            start(); listed(entry); reading(1000)
            chunks(0, 400).forEach(::handleChunk)
            linkDown()
        }
        // App 重開：新的 client，同一個暫存資料夾
        val c = client()
        var pulled: Bytes? = null
        c.onPulled = { pulled = it.data; true }
        c.start(); c.listed(entry)
        assertEquals(Command.ReadFile(4, 400, 0), sent.last(), "從已收到的 400 bytes 續傳")
        assertEquals(1, c.resumedCount)
        c.reading(600)
        chunks(400, 1000).forEach(c::handleChunk)
        c.noMarkers()
        assertEquals(file, pulled)
    }

    @Test fun gapRereadsImmediatelyAndStallTimeoutRetries() {
        val c = client()
        c.start(); c.listed(entry); c.reading(1000)
        val cs = chunks(0, 1000)
        c.handleChunk(cs[0])
        c.handleChunk(cs[2]) // 跳號：丟掉，立刻重讀
        c.handleChunk(cs[3]) // 舊傳輸的殘留：不重複要求
        assertEquals(FileSyncClient.Phase.Reading(4, 100, 1000), c.phase)
        assertEquals(Command.ReadFile(4, 100, 0), sent.last())
        assertEquals(1, c.rereadCount)
        val n = sent.size
        now = 3000; c.tick()
        assertEquals(n, sent.size)
        now = 3001; c.tick()
        assertEquals(n + 1, sent.size, "逾時重送")
        assertEquals(Command.ReadFile(4, 100, 0), sent.last())
    }

    @Test fun crcMismatchRereadsOnceThenSkipsWithoutDeleting() {
        val c = client()
        c.onPulled = { fail("CRC 不符不該交給 App") }
        c.start(); c.listed(entry.copy(crc32 = entry.crc32 xor 1))
        repeat(2) {
            assertEquals(Command.ReadFile(4, 0, 0), sent.last())
            c.reading(1000)
            chunks(0, 1000).forEach(c::handleChunk)
        }
        assertEquals(2, c.crcFailures)
        assertEquals(FileSyncClient.Phase.Idle, c.phase)
        assertFalse(Command.DeleteFile(4) in sent)
    }

    @Test fun notSavedKeepsFileOnDevice() {
        val c = client()
        c.onPulled = { false }
        c.start(); c.listed(entry); c.reading(1000)
        chunks(0, 1000).forEach(c::handleChunk)
        c.noMarkers()
        assertFalse(Command.DeleteFile(4) in sent)
        assertEquals(FileSyncClient.Phase.Idle, c.phase)
    }
}
