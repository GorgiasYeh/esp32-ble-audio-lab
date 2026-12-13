// 手機上的錄音檔：中繼資料、即時串流存檔、同步回來的完整檔合併。對應 iOS：LiveRecorder.swift、RecordingStore.swift。
// 檔案格式跟 iOS 完全相同（ADR 0021 I1）：`S12-20261210-160411.baf` + 同名 `.json`。
package lab.esp32bleaudio.core

import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** 一段錄音的中繼資料，與 `.baf` 放在一起（同名 `.json`）。欄位名稱與型別跟 iOS 的 `RecordingMeta` 相同。 */
@Serializable
data class RecordingMeta(
    val fileName: String,
    val session: Long,
    val deviceName: String,
    /** 裝置時間（unix 秒）；裝置未對時為 0，改用 receivedAt 顯示。 */
    val startUnix: Long,
    /** Swift `Date` 的預設編碼：從 2001-01-01 UTC 起的秒數。用 [receivedAtMs] 讀。 */
    val receivedAt: Double,
    val frames: Long,
    val lostFrames: Long,
    val markers: List<Long>,
    /** 收到 sessionStopped（知道總長度）。 */
    val complete: Boolean,
    /** 中途才連上（開頭的 frame 只在裝置上，由讀檔補齊）。 */
    val joinedLate: Boolean,
    val size: Long,
    val crc32: Long,
    /** 由讀檔取得的完整檔（裝置上的正本，已驗 CRC）；即時串流存的為 null。 */
    val syncedFromDevice: Boolean? = null,
    /** 即時串流階段由補傳（F4）補回的 frame 數。 */
    val recoveredFrames: Long? = null,
) {
    val id: String get() = fileName
    val receivedAtMs: Long get() = Math.round((receivedAt + SWIFT_EPOCH) * 1000)
    val startMs: Long get() = if (startUnix > 0) startUnix * 1000 else receivedAtMs
    val durationMs: Long get() = frames * ProtocolV2.FRAME_MS

    companion object {
        private const val SWIFT_EPOCH = 978_307_200L
        fun swiftDate(unixMs: Long): Double = unixMs / 1000.0 - SWIFT_EPOCH
    }
}

/** 錄音資料夾的讀寫。 */
class RecordingFiles(val directory: File) {
    // 不認得的欄位略過、null 不寫出（Swift 的 Optional 也是省略）
    private val json = Json { ignoreUnknownKeys = true; explicitNulls = false }

    init { directory.mkdirs() }

    fun baf(m: RecordingMeta) = File(directory, m.fileName)
    private fun metaFile(m: RecordingMeta) = File(directory, m.fileName.removeSuffix(".baf") + ".json")

    /** 全部錄音，新的在前。順便清掉舊版留下的重複檔。讀不懂的 `.json` 略過。 */
    fun list(): List<RecordingMeta> {
        val all = readAll()
        val dups = duplicates(all).toSet()
        dups.forEach(::delete)
        return all.filter { it !in dups }.sortedByDescending { it.receivedAt }
    }

    private fun readAll(): List<RecordingMeta> = directory.listFiles().orEmpty().filter(::isMetaFile)
        .mapNotNull { f -> runCatching { json.decodeFromString<RecordingMeta>(f.readText()) }.getOrNull() }
        // 檔名來自 JSON 內容：只接受純檔名，避免讀寫到資料夾外面
        .filter { File(it.fileName).name == it.fileName && it.fileName.endsWith(".baf") }

    fun saveMeta(m: RecordingMeta) = writeAtomic(metaFile(m), json.encodeToString(RecordingMeta.serializer(), m).toByteArray())
    fun saveBaf(m: RecordingMeta, data: Bytes) = writeAtomic(baf(m), data.raw())

    /** 錄音與同名的所有附屬檔（中繼資料、逐字稿、摘要、翻譯）一起刪。 */
    fun delete(m: RecordingMeta) {
        val base = m.fileName.removeSuffix(".baf")
        directory.listFiles().orEmpty().filter { it.isFile && it.name.startsWith("$base.") }.forEach { it.delete() }
    }

    /**
     * 把從裝置讀回、已驗 CRC 的完整檔併進錄音清單（ADR 0005：裝置檔與 App 正本同格式，直接覆蓋）。
     * 同一段已有即時串流存的檔就換掉它（補齊斷線缺口、中途才連上的開頭）；沒有就新增一筆。
     */
    fun merge(p: FileSyncClient.Pulled, deviceName: String, nowMs: Long): RecordingMeta {
        val file = requireNotNull(Baf.decode(p.data)) { ".baf 格式錯誤" }
        // 同裝置、同段號、開始時間相同（或即時串流沒拿到開始時間），且還沒被同步過的才算同一段。
        val existing = readAll().filter {
            it.session == p.entry.session && (it.deviceName == deviceName || it.deviceName.isEmpty()) &&
                it.syncedFromDevice != true && (it.startUnix == p.entry.startUnix || it.startUnix == 0L)
        }.maxByOrNull { it.receivedAt }
        val startMs = if (p.entry.startUnix > 0) p.entry.startUnix * 1000 else nowMs
        val base = existing ?: newMeta(p.entry.session, deviceName, p.entry.startUnix, startMs, nowMs, joinedLate = false)
        val m = base.copy(
            startUnix = p.entry.startUnix,
            frames = file.frames.size.toLong(),
            lostFrames = file.frames.count { it.size == 0 }.toLong(),
            markers = p.markers,
            complete = true,
            joinedLate = false,
            size = p.data.size.toLong(),
            crc32 = p.entry.crc32,
            syncedFromDevice = true,
        )
        saveBaf(m, p.data)
        saveMeta(m)
        return m
    }

    companion object {
        /** meta 是 `S12-….json`；逐字稿、摘要、草稿、翻譯是 `S12-….xxx.json`（兩個副檔名），不算（ADR 0019）。 */
        fun isMetaFile(f: File): Boolean = f.name.endsWith(".json") && '.' !in f.name.removeSuffix(".json")

        fun newMeta(session: Long, deviceName: String, startUnix: Long, nameMs: Long, receivedMs: Long, joinedLate: Boolean) =
            RecordingMeta(
                // Locale.ROOT：檔名的數字不能跟著系統語言變
                fileName = "S$session-${SimpleDateFormat("yyyyMMdd-HHmmss", Locale.ROOT).format(Date(nameMs))}.baf",
                session = session, deviceName = deviceName, startUnix = startUnix,
                receivedAt = RecordingMeta.swiftDate(receivedMs), frames = 0, lostFrames = 0, markers = emptyList(),
                complete = false, joinedLate = joinedLate, size = 0, crc32 = 0,
            )

        /** 即時串流那份與裝置同步那份內容完全相同（段號、大小、CRC 都一樣）：回傳可以刪掉的即時串流那份。 */
        fun duplicates(metas: List<RecordingMeta>): List<RecordingMeta> {
            val synced = metas.filter { it.syncedFromDevice == true }.map { Triple(it.session, it.size, it.crc32) }.toSet()
            return metas.filter { it.syncedFromDevice != true && it.size > 0 && Triple(it.session, it.size, it.crc32) in synced }
        }

        /** 先寫暫存檔再改名：寫到一半 App 被終止，舊檔還在。 */
        internal fun writeAtomic(f: File, data: ByteArray) {
            val tmp = File(f.parentFile, f.name + ".tmp")
            tmp.writeBytes(data)
            java.nio.file.Files.move(tmp.toPath(), f.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING,
                java.nio.file.StandardCopyOption.ATOMIC_MOVE)
        }
    }
}

/**
 * 把即時串流與補傳（F4）存成 `.baf`（ADR 0005：Opus 原始資料當正本）。
 * frame 依 seq 放在記憶體（[FrameAssembler]），補傳晚到的也放得回原位；缺的寫 len = 0。
 * 錄音中每 10 秒、結束時整檔重寫（ADR 0006）。只在單一執行緒上使用。
 */
class LiveRecorder(private val files: RecordingFiles, private val scheduler: Scheduler) {
    var meta: RecordingMeta? = null; private set
    var assembler: FrameAssembler? = null; private set
    /** 每段開始時才讀：App 啟動時還沒連上裝置，名稱是空字串。 */
    var deviceName: () -> String = { "" }
    /** 一段結束（完整或中斷）時呼叫。 */
    var onFinish: ((RecordingMeta) -> Unit)? = null
    var onError: ((Throwable) -> Unit)? = null
    private val startTimes = HashMap<Long, Long>()
    private var lastSaveMs = 0L
    /** 剛收到 sessionStopped 的段：背壓時最後幾包音訊會比事件晚到，不能當成新的一段（否則清單多一筆殘段）。 */
    private var stoppedSession: Long? = null

    // 裝置事件

    fun sessionStarted(session: Long, startUnix: Long) {
        startTimes[session] = startUnix
        stoppedSession = null
        if (meta?.session != session) finish(complete = false)
        if (meta == null) begin(session, joinedLate = false)
    }

    /** 即時串流封包。回傳是否在前面留下新缺口。 */
    fun handle(p: StreamPacket): Boolean {
        if (p.session == stoppedSession) return false
        if (meta?.session != p.session) {
            finish(complete = false)
            begin(p.session, joinedLate = p.seq > 0)
        }
        val a = assembler ?: return false
        val before = a.missingCount
        p.frames.forEachIndexed { i, f -> a.insert(p.seq + i, f) }
        sync()
        return a.missingCount > before
    }

    /** 補傳封包（flags bit0）：只放進目前這一段。 */
    fun handleResent(p: StreamPacket) {
        val a = assembler?.takeIf { it.session == p.session } ?: return
        p.frames.forEachIndexed { i, f -> a.insert(p.seq + i, f) }
        sync()
    }

    fun marker(session: Long, frame: Long) {
        val m = meta?.takeIf { it.session == session } ?: return
        meta = m.copy(markers = m.markers + frame)
        save()
    }

    fun sessionStopped(session: Long, frames: Long) {
        stoppedSession = session
        if (meta?.session != session) return
        assembler?.extend(frames.toInt())
        finish(complete = true)
    }

    /** 裝置狀態：沒在錄、或已換到別段，就把手上這段收尾（斷線期間結束的段，再從裝置讀完整檔）。 */
    fun status(s: StatusSnapshot) {
        if (s.state == StatusSnapshot.State.RECORDING && s.session == stoppedSession) stoppedSession = null
        val m = meta ?: return
        if (s.state == StatusSnapshot.State.IDLE || s.session != m.session) finish(complete = false)
    }

    /** 每秒呼叫：錄音中每 10 秒存一次（App 被終止也留得下大部分）。 */
    fun periodicSave() {
        if (meta == null || scheduler.nowMs() - lastSaveMs < 10_000) return
        writeFile()
        save()
    }

    // 內部

    private fun begin(session: Long, joinedLate: Boolean) {
        val now = scheduler.wallMs()
        assembler = FrameAssembler(session)
        meta = RecordingFiles.newMeta(session, deviceName(), startTimes[session] ?: 0, now, now, joinedLate)
        writeFile()
        save()
    }

    private fun finish(complete: Boolean) {
        if (meta == null) return
        sync()
        meta = meta?.copy(complete = complete)
        writeFile()
        save()
        val done = meta
        meta = null
        assembler = null
        done?.let { onFinish?.invoke(it) }
    }

    private fun sync() {
        val a = assembler ?: return
        meta = meta?.copy(frames = a.count.toLong(), lostFrames = a.missingCount.toLong(), recoveredFrames = a.recoveredCount.toLong())
    }

    private fun writeFile() {
        val m = meta ?: return
        val data = assembler?.encodeBaf(m.startUnix) ?: return
        runCatching { files.saveBaf(m, data) }
            .onSuccess { meta = m.copy(size = data.size.toLong(), crc32 = CRC32.checksum(data)) }
            .onFailure { onError?.invoke(it) }
    }

    private fun save() {
        lastSaveMs = scheduler.nowMs()
        meta?.let { m -> runCatching { files.saveMeta(m) }.onFailure { onError?.invoke(it) } }
    }
}
