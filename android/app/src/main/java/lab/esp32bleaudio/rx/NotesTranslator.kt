// 裝置上翻譯（ML Kit，ADR 0019、ADR 0021 H1）。對應 iOS NotesTranslator.swift。文字不離開手機；每種語言第一次要下載模型（約 30 MB）。
package lab.esp32bleaudio.rx

import android.content.Context
import android.icu.text.Transliterator
import android.net.ConnectivityManager
import com.google.android.gms.tasks.Tasks
import com.google.mlkit.common.model.RemoteModelManager
import com.google.mlkit.nl.translate.TranslateLanguage
import com.google.mlkit.nl.translate.TranslateRemoteModel
import com.google.mlkit.nl.translate.Translation
import com.google.mlkit.nl.translate.TranslatorOptions
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import lab.esp32bleaudio.core.TaiwanWording
import lab.esp32bleaudio.core.TranslatedNotes

/** 都會擋住呼叫的執行緒，在背景執行緒用。 */
class NotesTranslator(private val context: Context) {
    /** ML Kit 的語言碼；不支援回 null。中文只有一個 zh（輸出是簡體）。 */
    private fun code(id: String): String? = TranslateLanguage.fromLanguageTag(id.substringBefore('-'))

    fun supports(id: String) = code(id) != null

    /** 已下載模型的語言（ML Kit 語言碼）。英文是內建的。 */
    fun downloaded(): Set<String> =
        Tasks.await(RemoteModelManager.getInstance().getDownloadedModels(TranslateRemoteModel::class.java)).map { it.language }.toSet() + TranslateLanguage.ENGLISH

    fun isReady(downloaded: Set<String>, source: String, target: String) = code(source) in downloaded && code(target) in downloaded

    /** 回傳 id → 譯文。[progress] 是 0–1；null = 下載模型中。 */
    fun translate(items: List<TranslatedNotes.Item>, source: String, target: String, progress: (Float?) -> Unit): Map<String, String> {
        val from = requireNotNull(code(source)) { "不支援從${TranslatedNotes.displayName(source)}翻譯" }
        val to = requireNotNull(code(target)) { "不支援翻成${TranslatedNotes.displayName(target)}" }
        val client = Translation.getClient(TranslatorOptions.Builder().setSourceLanguage(from).setTargetLanguage(to).build())
        try {
            if (!isReady(downloaded(), source, target)) {
                // 沒有網路時 ML Kit 會一直等，不會報錯
                checkNotNull(context.getSystemService(ConnectivityManager::class.java).activeNetwork) { "沒有網路，無法下載翻譯模型" }
                progress(null)
                Tasks.await(client.downloadModelIfNeeded(), 5, TimeUnit.MINUTES)
            }
            val fix = if (target == "zh-Hant") Transliterator.getInstance("Simplified-Traditional") else null
            return items.withIndex().associate { (i, item) ->
                progress(i.toFloat() / items.size)
                val text = Tasks.await(client.translate(item.text))
                item.id to (fix?.let { TaiwanWording.fix(it.transliterate(text)) } ?: text)
            }
        } catch (e: ExecutionException) {
            throw e.cause ?: e
        } catch (e: TimeoutException) {
            throw IllegalStateException("下載翻譯模型逾時，請確認網路後再試", e)
        } finally {
            client.close()
        }
    }
}
