// 每段錄音的逐字稿、摘要、翻譯。對應 iOS RecordingNotes.swift 的 NotesStore（ADR 0016、0019）。
package lab.esp32bleaudio.rx

import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.io.File
import java.util.Locale
import java.util.concurrent.Executors
import lab.esp32bleaudio.core.NotesFiles
import lab.esp32bleaudio.core.RecordingFiles
import lab.esp32bleaudio.core.RecordingMeta
import lab.esp32bleaudio.core.Summarizer
import lab.esp32bleaudio.core.Summary
import lab.esp32bleaudio.core.TranslatedNotes
import lab.esp32bleaudio.core.Transcript

/** Compose 狀態只在主執行緒寫；讀檔與網路在背景。摘要要按按鈕才產生（會花錢、要網路）。 */
class NotesStore(private val context: Context, files: RecordingFiles) {
    val transcripts = mutableStateMapOf<String, Transcript>()
    val summaries = mutableStateMapOf<String, Summary>()
    /** 裝置上草稿。Android 還不能產生，從 iPhone 搬過來的錄音會有。 */
    val drafts = mutableStateMapOf<String, Summary>()
    /** 正在請 Claude 整理的錄音。 */
    val summarizing = mutableStateMapOf<String, Unit>()
    var error by mutableStateOf<String?>(null)

    // 翻譯（ML Kit）：使用者按按鈕才翻，一次一段錄音
    val translations = mutableStateMapOf<String, TranslatedNotes>()
    /** 翻譯中的錄音與進度（0–1）；負數 = 下載模型中。 */
    val translating = mutableStateMapOf<String, Float>()
    val translationErrors = mutableStateMapOf<String, String>()
    /** 已下載模型的語言；null = 還沒查。 */
    var downloaded by mutableStateOf<Set<String>?>(null); private set
    /** 長按一句翻譯的結果：原文 → 譯文（null = 翻譯中）。不存檔。 */
    var lineTranslation by mutableStateOf<Pair<String, String?>?>(null); private set

    private val notes = NotesFiles(files)
    private val keys = ApiKeyStore(context)
    /** 只記有沒有；金鑰本身要用時才解密。 */
    var hasApiKey by mutableStateOf(keys.exists); private set
    /** 測試連線的結果。 */
    var keyStatus by mutableStateOf<String?>(null); private set
    var testingKey by mutableStateOf(false); private set

    private val translator = NotesTranslator(context)
    private val prefs = context.getSharedPreferences("erh-yu", Context.MODE_PRIVATE)
    private var targetSetting by mutableStateOf(prefs.getString(TARGET_KEY, AUTO)!!)
    /** 目標語言；[AUTO] = 手機的語言（錄音已經是這個語言時改英文）。選了就記住。 */
    var translationTarget: String
        get() = targetSetting
        set(v) { targetSetting = v; prefs.edit().putString(TARGET_KEY, v).apply() }

    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor { Thread(it, "notes-io") }
    private val mlkit = Executors.newSingleThreadExecutor { Thread(it, "translate") }
    private val net = Executors.newSingleThreadExecutor { Thread(it, "claude") }

    /** 清單更新時讀一次（檔案小）。 */
    fun load(list: List<RecordingMeta>) = io.execute {
        val t = list.associate { it.id to notes.transcript(it) }
        val s = list.associate { it.id to notes.summary(it) }
        val d = list.associate { it.id to notes.draft(it) }
        val tr = list.associate { it.id to notes.translation(it) }
        main.post { transcripts.update(t); summaries.update(s); drafts.update(d); translations.update(tr) }
    }

    private fun <T : Any> MutableMap<String, T>.update(read: Map<String, T?>) =
        read.forEach { (id, v) -> if (v == null) remove(id) else put(id, v) }

    // 翻譯（ADR 0019）

    private val phoneLanguage: String get() = Locale.getDefault().toLanguageTag()

    fun targetChoices(source: String) = TranslatedNotes.choices(source, phoneLanguage).filter(translator::supports)

    /** 這段逐字稿實際要翻成什麼：設定是自動、或跟來源同語言時用預設。 */
    fun targetFor(t: Transcript): String {
        val choices = targetChoices(t.locale)
        if (translationTarget in choices) return translationTarget
        return TranslatedNotes.defaultTarget(t.locale, phoneLanguage).takeIf { it in choices } ?: choices.first()
    }

    /** 這組語言可以直接翻（不用下載）；還沒查到回 null。 */
    fun isModelReady(source: String, target: String): Boolean? = downloaded?.let { translator.isReady(it, source, target) }

    fun refreshModels() = mlkit.execute { runCatching { translator.downloaded() }.onSuccess { main.post { downloaded = it } } }

    fun isTranslationStale(m: RecordingMeta): Boolean {
        val t = transcripts[m.id] ?: return false
        return translations[m.id]?.isStale(t, summaries[m.id], drafts[m.id]) == true
    }

    fun translate(m: RecordingMeta) {
        val t = transcripts[m.id] ?: return
        if (m.id in translating) return
        val s = summaries[m.id]
        val d = drafts[m.id]
        val target = targetFor(t)
        translationErrors.remove(m.id)
        translating[m.id] = 0f
        mlkit.execute {
            val r = runCatching {
                val out = translator.translate(TranslatedNotes.items(t, s, d), t.locale, target) { p -> main.post { translating[m.id] = p ?: -1f } }
                TranslatedNotes.assemble(t, s, d, target, out).also { notes.save(m, it) }
            }
            main.post {
                translating.remove(m.id)
                r.onSuccess { translations[m.id] = it }.onFailure { translationErrors[m.id] = "翻譯失敗：${it.message}" }
            }
            refreshModels()
        }
    }

    /** 只翻一句，不存檔。 */
    fun translateLine(text: String, t: Transcript) {
        val target = targetFor(t)
        lineTranslation = text to null
        mlkit.execute {
            val r = runCatching { translator.translate(listOf(TranslatedNotes.Item("x", text)), t.locale, target) {}.getValue("x") }
            main.post { if (lineTranslation?.first == text) lineTranslation = text to r.getOrElse { "翻譯失敗：${it.message}" } }
            refreshModels()
        }
    }

    fun closeLineTranslation() { lineTranslation = null }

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

    fun shareTranslation(m: RecordingMeta) = shareText(m, "譯文", transcripts[m.id]?.let { translations[m.id]?.markdown(it) })

    private fun shareText(m: RecordingMeta, kind: String, text: String?) {
        if (text == null) return
        runCatching {
            val dir = File(context.cacheDir, "share").apply { mkdirs() }
            File(dir, "$kind-S${m.session}.${if (kind == "逐字稿") "txt" else "md"}").apply { writeText(text) }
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

    companion object {
        const val AUTO = "auto"
        private const val TARGET_KEY = "translationTarget"
    }
}
