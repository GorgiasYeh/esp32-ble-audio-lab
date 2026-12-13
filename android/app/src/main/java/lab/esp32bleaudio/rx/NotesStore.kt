// 每段錄音的逐字稿與摘要。對應 iOS RecordingNotes.swift 的 NotesStore（ADR 0016）。
package lab.esp32bleaudio.rx

import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.io.File
import java.util.concurrent.Executors
import lab.esp32bleaudio.core.NotesFiles
import lab.esp32bleaudio.core.RecordingFiles
import lab.esp32bleaudio.core.RecordingMeta
import lab.esp32bleaudio.core.Summarizer
import lab.esp32bleaudio.core.Summary
import lab.esp32bleaudio.core.Transcript

/** Compose 狀態只在主執行緒寫；讀檔與網路在背景。摘要要按按鈕才產生（會花錢、要網路）。 */
class NotesStore(private val context: Context, files: RecordingFiles) {
    val transcripts = mutableStateMapOf<String, Transcript>()
    val summaries = mutableStateMapOf<String, Summary>()
    /** 正在請 Claude 整理的錄音。 */
    val summarizing = mutableStateMapOf<String, Unit>()
    var error by mutableStateOf<String?>(null)

    private val notes = NotesFiles(files)
    private val keys = ApiKeyStore(context)
    /** 只記有沒有；金鑰本身要用時才解密。 */
    var hasApiKey by mutableStateOf(keys.exists); private set
    /** 測試連線的結果。 */
    var keyStatus by mutableStateOf<String?>(null); private set
    var testingKey by mutableStateOf(false); private set

    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor { Thread(it, "notes-io") }
    private val net = Executors.newSingleThreadExecutor { Thread(it, "claude") }

    /** 清單更新時讀一次（檔案小）。 */
    fun load(list: List<RecordingMeta>) = io.execute {
        val read = list.map { Triple(it.id, notes.transcript(it), notes.summary(it)) }
        main.post {
            for ((id, t, s) in read) {
                if (t == null) transcripts.remove(id) else transcripts[id] = t
                if (s == null) summaries.remove(id) else summaries[id] = s
            }
        }
    }

    fun summarize(m: RecordingMeta) {
        val t = transcripts[m.id] ?: return
        if (m.id in summarizing) return
        val key = keys.load()
        if (key == null) { error = "請先到設定分頁輸入 Claude API key"; return }
        summarizing[m.id] = Unit
        net.execute {
            val r = runCatching { Summarizer(key).summarize(t, m.markers).also { s -> notes.save(m, s) } }
            main.post {
                summarizing.remove(m.id)
                r.onSuccess { summaries[m.id] = it }.onFailure { error = "摘要失敗：${it.message}" }
            }
        }
    }

    fun shareSummary(m: RecordingMeta) = shareText(m, "摘要", summaries[m.id]?.markdown)
    fun shareTranscript(m: RecordingMeta) = shareText(m, "逐字稿", transcripts[m.id]?.plainText(m.markers))

    private fun shareText(m: RecordingMeta, kind: String, text: String?) {
        if (text == null) return
        runCatching {
            val dir = File(context.cacheDir, "share").apply { mkdirs() }
            File(dir, "$kind-S${m.session}.${if (kind == "摘要") "md" else "txt"}").apply { writeText(text) }
        }.onSuccess { context.shareFile(it, "text/plain") }.onFailure { error = "分享失敗：${it.message}" }
    }

    // 金鑰

    fun saveKey(input: String) {
        runCatching { keys.save(input.trim()) }
            .onSuccess { hasApiKey = true; testKey() }
            .onFailure { keyStatus = "儲存失敗：${it.message}" }
    }

    fun deleteKey() {
        keys.delete()
        hasApiKey = false
        keyStatus = null
    }

    /** 列出一個模型，不花錢。 */
    fun testKey() {
        if (testingKey) return
        testingKey = true
        keyStatus = null
        net.execute {
            val r = runCatching { Summarizer(keys.load() ?: "").verifyKey() }
            main.post {
                testingKey = false
                if (hasApiKey) keyStatus = r.fold({ "✓ 金鑰可以用" }, { "✗ ${it.message}" })
            }
        }
    }
}
