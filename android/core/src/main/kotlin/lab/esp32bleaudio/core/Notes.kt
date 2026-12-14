// 逐字稿與摘要的檔案格式（ADR 0016）。對應 Swift：NotesKit/Transcript.swift、Summary.swift，JSON 欄位完全相同，錄音可以在兩個平台之間搬。
package lab.esp32bleaudio.core

import java.io.File
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.Locale
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json

/** Swift 的 `.iso8601`：`2026-11-17T08:00:00Z`。只到秒；有小數 Swift 會讀不進來。 */
object IsoSeconds : KSerializer<Instant> {
    override val descriptor = PrimitiveSerialDescriptor("IsoSeconds", PrimitiveKind.STRING)
    override fun serialize(encoder: Encoder, value: Instant) = encoder.encodeString(value.truncatedTo(ChronoUnit.SECONDS).toString())
    override fun deserialize(decoder: Decoder): Instant = Instant.parse(decoder.decodeString())
}

/** encodeDefaults：Swift 的 Codable 要求 `version` 一定要在檔案裡。 */
internal val notesJson = Json { ignoreUnknownKeys = true; explicitNulls = false; encodeDefaults = true; prettyPrint = true }

/** 現在時間（到秒）：記憶體裡的值跟存檔再讀回來的一樣，才能用來比對「摘要是不是用這份逐字稿產生的」。 */
fun nowSeconds(): Instant = Instant.now().truncatedTo(ChronoUnit.SECONDS)

@Serializable
data class Transcript(
    val version: Int = 1,
    /** 辨識語言（BCP 47，例如 zh-TW）。 */
    val locale: String,
    /** 辨識引擎（例如 apple-speechtranscriber）。 */
    val engine: String,
    @Serializable(IsoSeconds::class) val createdAt: Instant,
    /** 錄音長度（秒），用來判斷逐字稿是不是對應目前的檔案（同步後檔案可能變長）。 */
    val audioDuration: Double,
    /** 辨識花了多久（秒）。 */
    val elapsed: Double,
    val segments: List<Segment>,
) {
    /** 一句。時間是從錄音開頭算的秒數。 */
    @Serializable
    data class Segment(val start: Double, val end: Double, val text: String)

    /** 逐字稿與標記排在同一條時間軸上（摘要的輸入、畫面都用這個）。 */
    sealed interface Line {
        val time: Double
        /** [index] = 在 `segments` 裡的位置（對應譯文）。 */
        data class Sentence(val index: Int, val segment: Segment) : Line { override val time get() = segment.start }
        /** 第幾個標記（從 1 起算）。 */
        data class Mark(val index: Int, override val time: Double) : Line
    }

    /** [markerFrames] 是 frame 序號（`RecordingMeta.markers`）。同一時間的標記排在句子前面。 */
    fun lines(markerFrames: List<Long>): List<Line> {
        val marks = ArrayDeque(markerFrames.sorted().mapIndexed { i, f -> Line.Mark(i + 1, f * ProtocolV2.FRAME_MS / 1000.0) })
        val out = ArrayList<Line>()
        segments.forEachIndexed { i, s ->
            while (marks.isNotEmpty() && marks.first().time <= s.start) out += marks.removeFirst()
            out += Line.Sentence(i, s)
        }
        return out + marks
    }

    /** 純文字版：每句一行、前面加時間，標記獨立一行。 */
    fun plainText(markerFrames: List<Long> = emptyList()): String = lines(markerFrames).joinToString("\n") {
        when (it) {
            is Line.Sentence -> "[${timestamp(it.time)}] ${it.segment.text}"
            is Line.Mark -> "[標記 ${it.index} @ ${timestamp(it.time)}]"
        }
    }

    /** 錄音檔換過（例如從裝置同步回較長的版本）。 */
    fun isStale(m: RecordingMeta): Boolean = kotlin.math.abs(audioDuration - m.durationMs / 1000.0) > 0.5

    companion object {
        /** `mm:ss`；超過一小時是 `h:mm:ss`。 */
        fun timestamp(t: Double): String {
            val s = maxOf(0, t.toInt())
            return if (s >= 3600) "%d:%02d:%02d".format(Locale.ROOT, s / 3600, s / 60 % 60, s % 60)
            else "%02d:%02d".format(Locale.ROOT, s / 60, s % 60)
        }
    }
}

@Serializable
data class Summary(
    val version: Int = 1,
    val content: Content,
    /** 實際產生回應的模型（被安全分類器拒絕、改由備援模型回答時會不同）。 */
    val model: String,
    @Serializable(IsoSeconds::class) val createdAt: Instant,
    /** 用的是哪一版逐字稿（逐字稿重轉後，摘要就過期了）。 */
    @Serializable(IsoSeconds::class) val transcriptCreatedAt: Instant,
    val inputTokens: Long,
    val outputTokens: Long,
) {
    @Serializable
    data class Section(val heading: String, val points: List<String>)

    /** 模型產生的內容（跟送出的 JSON schema 一一對應）。 */
    @Serializable
    data class Content(
        val title: String, val overview: String, val sections: List<Section>,
        val todos: List<String>, val decisions: List<String>,
    ) {
        fun markdown(heading: String = title): String = buildString {
            append("# $heading\n\n$overview\n")
            for (s in sections) { append("\n## ${s.heading}\n"); s.points.forEach { append("- $it\n") } }
            if (decisions.isNotEmpty()) { append("\n## 決議\n"); decisions.forEach { append("- $it\n") } }
            if (todos.isNotEmpty()) { append("\n## 待辦\n"); todos.forEach { append("- [ ] $it\n") } }
        }
    }

    fun isStale(t: Transcript): Boolean = transcriptCreatedAt != t.createdAt

    /** 分享用。 */
    val markdown: String get() = content.markdown()
}

/** 錄音旁邊的檔案：`S12.baf` → `S12.transcript.json`、`S12.summary.json`、`S12.translation.json`。讀不到或壞掉回 null。 */
class NotesFiles(private val recordings: RecordingFiles) {
    private fun file(m: RecordingMeta, kind: String) = File(recordings.directory, m.fileName.removeSuffix(".baf") + ".$kind.json")

    fun transcript(m: RecordingMeta): Transcript? = read(file(m, "transcript"), Transcript.serializer())
    fun summary(m: RecordingMeta): Summary? = read(file(m, "summary"), Summary.serializer())
    /** 裝置上草稿：這支手機產生的（`summary-nano`），或從 iPhone 搬過來的（`summary-apple`）；都有就用新的。 */
    fun draft(m: RecordingMeta): Summary? =
        listOf("summary-nano", "summary-apple").mapNotNull { read(file(m, it), Summary.serializer()) }.maxByOrNull { it.createdAt }
    fun translation(m: RecordingMeta): TranslatedNotes? = read(file(m, "translation"), TranslatedNotes.serializer())
    fun save(m: RecordingMeta, t: Transcript) = write(m, "transcript", Transcript.serializer(), t)
    fun save(m: RecordingMeta, s: Summary) = write(m, "summary", Summary.serializer(), s)
    fun saveDraft(m: RecordingMeta, s: Summary) = write(m, "summary-nano", Summary.serializer(), s)
    fun save(m: RecordingMeta, t: TranslatedNotes) = write(m, "translation", TranslatedNotes.serializer(), t)

    private fun <T> read(f: File, s: KSerializer<T>): T? =
        if (f.exists()) runCatching { notesJson.decodeFromString(s, f.readText()) }.getOrNull() else null

    /** 錄音在處理期間被刪掉就不寫，免得留下孤兒檔。 */
    private fun <T> write(m: RecordingMeta, kind: String, s: KSerializer<T>, v: T) {
        if (recordings.baf(m).exists()) RecordingFiles.writeAtomic(file(m, kind), notesJson.encodeToString(s, v).toByteArray())
    }
}
