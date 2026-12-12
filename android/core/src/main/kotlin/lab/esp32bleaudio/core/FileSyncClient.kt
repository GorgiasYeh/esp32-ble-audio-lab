// App 端的檔案同步（F5，ble-gatt.md「傳檔」流程）。對應 Swift：FileSyncClient.swift。
package lab.esp32bleaudio.core

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream

/**
 * listFiles（分頁）→ 每個已結束的段 readFile（從已收到的 bytes 續傳）→ 驗 CRC32 → getMarkers → 交給 App 存檔 → deleteFile。
 * 收到一半的檔案存在 [partialDirectory]，斷線或 App 重開後從同一個 offset 繼續。
 * 不碰傳輸層：由外部轉送 Control 回應與 File 分塊，並提供送指令的方法。只能在單一執行緒上使用。
 */
class FileSyncClient(
    private val partialDirectory: File,
    private val clock: () -> Long = { System.nanoTime() / 1_000_000 },
) {
    data class Pulled(val entry: FileEntry, val data: Bytes, val markers: List<Long>)

    sealed interface Phase {
        data object Idle : Phase
        data object Listing : Phase
        data class Reading(val session: Long, val received: Int, val total: Int) : Phase
        data class Markers(val session: Long) : Phase
        data class Deleting(val session: Long) : Phase
    }

    /** fileIndex：這一輪第幾個檔案（從 1 起）。 */
    data class Progress(val phase: Phase, val fileIndex: Int, val fileCount: Int)

    /** 送 Control 指令（外部負責 req_id）。 */
    var send: ((Command) -> Unit)? = null
    /** 檔案驗證完成。回傳 true 表示 App 已存好，才會要求裝置刪除。 */
    var onPulled: ((Pulled) -> Boolean)? = null
    var onProgress: ((Progress) -> Unit)? = null
    var onLog: ((String) -> Unit)? = null
    /** 沒有進度多久就重送目前這一步（斷線、分塊遺失）。 */
    var stallTimeoutMs = 3_000L

    var phase: Phase = Phase.Idle
        private set(v) { field = v; report() }
    var completedCount = 0; private set
    var bytesReceived = 0L; private set
    var resumedCount = 0; private set
    var crcFailures = 0; private set
    /** 發現缺塊（或裝置傳完但還沒收滿）而立刻重讀的次數。 */
    var rereadCount = 0; private set

    private val listed = ArrayList<FileEntry>()
    private val queue = ArrayDeque<FileEntry>()
    private var current: FileEntry? = null
    private var partial = ByteArrayOutputStream()
    private val markers = ArrayList<Long>()
    private var lastProgressMs = clock()
    private val retriedAfterCrc = HashSet<Long>()
    private var roundCount = 0
    private var needsAnotherRound = false
    /** 已送 readFile、還沒收到回應：這段時間的缺塊可能是舊傳輸留下的，不重複要求。 */
    private var awaitingReadAck = false

    init { partialDirectory.mkdirs() }

    // 外部事件

    /** 開始一輪同步（已在同步中則等這輪結束後再跑一輪）。 */
    fun start() {
        if (phase != Phase.Idle) { needsAnotherRound = true; return }
        needsAnotherRound = false
        listed.clear()
        queue.clear()
        roundCount = 0
        phase = Phase.Listing
        lastProgressMs = clock()
        send?.invoke(Command.ListFiles(0))
    }

    /** 連線中斷：停在目前位置（收到的部分已在磁碟上），重連後再 [start]。 */
    fun linkDown() {
        if (phase != Phase.Idle) onLog?.invoke("同步暫停（斷線）：${describe(phase)}")
        current = null
        queue.clear()
        awaitingReadAck = false
        phase = Phase.Idle
    }

    fun handleResponse(r: DeviceMessage.Response) {
        val op = r.opcode ?: return
        val p = phase
        when {
            op == Opcode.LIST_FILES && p == Phase.Listing -> {
                val b = r.body as? DeviceMessage.Body.Files
                if (r.result != Result.OK || b == null) return fail("listFiles ${r.result}")
                listed += b.entries
                lastProgressMs = clock()
                val next = b.startIndex + b.entries.size
                if (next < b.total && b.entries.isNotEmpty()) {
                    send?.invoke(Command.ListFiles(next))
                } else {
                    queue += listed.filter { !it.recording }
                    roundCount = queue.size
                    onLog?.invoke("裝置有 ${listed.size} 個檔案，${queue.size} 個可同步")
                    nextFile()
                }
            }
            op == Opcode.READ_FILE && p is Phase.Reading -> {
                awaitingReadAck = false
                val b = r.body as? DeviceMessage.Body.ReadFile
                if (r.result != Result.OK || b == null) {
                    if (r.result == Result.BUSY) return // 等逾時再試
                    onLog?.invoke("readFile session=${p.session} 失敗：${r.result}，略過")
                    return nextFile()
                }
                lastProgressMs = clock()
                if (b.length == 0L) verify()
            }
            op == Opcode.GET_MARKERS && p is Phase.Markers -> {
                val b = r.body as? DeviceMessage.Body.Markers
                if (r.result != Result.OK || b == null) {
                    onLog?.invoke("getMarkers session=${p.session} 失敗：${r.result}")
                    return deliver()
                }
                markers += b.frames
                lastProgressMs = clock()
                val next = b.startIndex + b.frames.size
                if (next < b.total && b.frames.isNotEmpty()) send?.invoke(Command.GetMarkers(p.session, next)) else deliver()
            }
            op == Opcode.DELETE_FILE && p is Phase.Deleting -> {
                if (r.result != Result.OK) onLog?.invoke("deleteFile session=${p.session} 失敗：${r.result}")
                current?.let(::removePartial)
                completedCount++
                nextFile()
            }
        }
    }

    fun handleChunk(c: FileChunk) {
        val p = phase as? Phase.Reading ?: return
        if (c.session != p.session) return
        // 分塊必須連續。跳號（中間有塊遺失）就丟掉，並立刻從缺的地方重讀（裝置以新的 readFile 取代舊的傳輸）。
        if (c.offset != partial.size().toLong()) {
            if (c.offset > partial.size()) reread(p.session, "缺塊 offset ${partial.size()}")
            return
        }
        val d = c.data.raw()
        partial.write(d, 0, d.size)
        appendToDisk(d)
        bytesReceived += d.size
        lastProgressMs = clock()
        phase = p.copy(received = partial.size())
        if (partial.size() >= p.total) verify()
    }

    /** 裝置的狀態顯示沒有在傳檔（Status flags bit2 = 0）：若還沒收滿，代表最後幾塊遺失，立刻重讀。 */
    fun deviceTransferIdle() {
        val p = phase as? Phase.Reading ?: return
        if (p.received < p.total) reread(p.session, "裝置已傳完，還差 ${p.total - p.received} bytes")
    }

    /** 定期呼叫（例如每秒）：卡住太久就重送目前這一步。 */
    fun tick(now: Long = clock()) {
        if (phase == Phase.Idle || now - lastProgressMs <= stallTimeoutMs) return
        lastProgressMs = now
        when (val p = phase) {
            Phase.Listing -> { phase = Phase.Idle; start() }
            is Phase.Reading -> {
                onLog?.invoke("讀檔逾時，從 ${p.received} 續傳 session=${p.session}")
                resumedCount++
                readFile(p.session, p.received)
            }
            is Phase.Markers -> send?.invoke(Command.GetMarkers(p.session, markers.size))
            is Phase.Deleting -> send?.invoke(Command.DeleteFile(p.session))
            Phase.Idle -> {}
        }
    }

    // 流程

    private fun reread(session: Long, reason: String) {
        if (awaitingReadAck) return
        rereadCount++
        lastProgressMs = clock()
        onLog?.invoke("$reason，從 ${partial.size()} 重讀 session=$session")
        readFile(session, partial.size())
    }

    private fun readFile(session: Long, offset: Int) {
        awaitingReadAck = true
        send?.invoke(Command.ReadFile(session, offset.toLong(), 0))
    }

    private fun nextFile() {
        val e = queue.removeFirstOrNull()
        if (e == null) {
            current = null
            phase = Phase.Idle
            if (needsAnotherRound) start()
            return
        }
        current = e
        markers.clear()
        partial = ByteArrayOutputStream().apply { partialFile(e).takeIf { it.exists() }?.let { write(it.readBytes()) } }
        if (partial.size() > e.size) { partial.reset(); removePartial(e) }
        if (partial.size() > 0) {
            resumedCount++
            onLog?.invoke("續傳 session=${e.session}：已有 ${partial.size()} / ${e.size} bytes")
        }
        phase = Phase.Reading(e.session, partial.size(), e.size.toInt())
        lastProgressMs = clock()
        if (partial.size().toLong() == e.size) verify() else readFile(e.session, partial.size())
    }

    private fun verify() {
        val e = current ?: return
        val crc = CRC32.checksum(Bytes(partial.toByteArray()))
        if (crc != e.crc32) {
            crcFailures++
            removePartial(e)
            if (retriedAfterCrc.add(e.session)) {
                onLog?.invoke("CRC 不符 session=%d（%08X ≠ %08X），整檔重讀".format(e.session, crc, e.crc32))
                queue.addFirst(e)
            } else {
                onLog?.invoke("CRC 再次不符 session=${e.session}，略過")
            }
            return nextFile()
        }
        lastProgressMs = clock()
        phase = Phase.Markers(e.session)
        send?.invoke(Command.GetMarkers(e.session, 0))
    }

    private fun deliver() {
        val e = current ?: return
        val saved = onPulled?.invoke(Pulled(e, Bytes(partial.toByteArray()), markers.toList())) ?: false
        if (!saved) {
            onLog?.invoke("App 未能存檔 session=${e.session}，保留在裝置上")
            return nextFile()
        }
        lastProgressMs = clock()
        phase = Phase.Deleting(e.session)
        send?.invoke(Command.DeleteFile(e.session))
    }

    private fun fail(why: String) {
        onLog?.invoke("同步失敗：$why")
        phase = Phase.Idle
    }

    private fun report() {
        val index = if (phase == Phase.Idle) 0 else roundCount - queue.size
        onProgress?.invoke(Progress(phase, index, roundCount))
    }

    private fun describe(p: Phase): String = when (p) {
        Phase.Idle -> "idle"
        Phase.Listing -> "列檔"
        is Phase.Reading -> "讀 session=${p.session} ${p.received}/${p.total}"
        is Phase.Markers -> "讀標記 session=${p.session}"
        is Phase.Deleting -> "刪除 session=${p.session}"
    }

    // 未完成的檔案（續傳用）

    /** 以 session + 開始時間 + CRC 命名：裝置上的檔案若換了內容（例如虛擬裝置重開後 session 重複），就不會接錯。 */
    private fun partialFile(e: FileEntry) = File(partialDirectory, "S%d-%d-%08X.part".format(e.session, e.startUnix, e.crc32))

    private fun appendToDisk(d: ByteArray) {
        val e = current ?: return
        runCatching { FileOutputStream(partialFile(e), true).use { it.write(d) } }
    }

    private fun removePartial(e: FileEntry) { partialFile(e).delete() }
}
