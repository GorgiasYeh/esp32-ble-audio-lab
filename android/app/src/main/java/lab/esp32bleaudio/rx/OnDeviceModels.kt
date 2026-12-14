// 手機上的模型：語音辨識（ML Kit GenAI Speech）與文字模型（Gemini Nano）。把 Google 的 API 包成 :core 的 SpeechEngine / LocalModel（ADR 0021 E1、G1）。
// 這裡的函式都會擋住呼叫的執行緒，在背景執行緒用。
package lab.esp32bleaudio.rx

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.ParcelFileDescriptor
import com.google.mlkit.genai.common.DownloadStatus
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.common.GenAiException
import com.google.mlkit.genai.common.audio.AudioSource
import com.google.mlkit.genai.prompt.Generation
import com.google.mlkit.genai.prompt.TextPart
import com.google.mlkit.genai.prompt.generateContentRequest
import com.google.mlkit.genai.speechrecognition.SpeechRecognition
import com.google.mlkit.genai.speechrecognition.SpeechRecognizer
import com.google.mlkit.genai.speechrecognition.SpeechRecognizerOptions
import com.google.mlkit.genai.speechrecognition.SpeechRecognizerResponse
import com.google.mlkit.genai.speechrecognition.speechRecognizerOptions
import com.google.mlkit.genai.speechrecognition.speechRecognizerRequest
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale
import kotlin.concurrent.thread
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.runBlocking
import lab.esp32bleaudio.core.AudioFormat
import lab.esp32bleaudio.core.LocalModel
import lab.esp32bleaudio.core.NeedsForeground
import lab.esp32bleaudio.core.SpeechEngine

enum class ModelState { CHECKING, UNSUPPORTED, NEEDS_PERMISSION, NEEDS_DOWNLOAD, DOWNLOADING, READY }

private fun modelState(status: Int) = when (status) {
    FeatureStatus.AVAILABLE -> ModelState.READY
    FeatureStatus.DOWNLOADABLE -> ModelState.NEEDS_DOWNLOAD
    FeatureStatus.DOWNLOADING -> ModelState.DOWNLOADING
    else -> ModelState.UNSUPPORTED
}

/** [onProgress] 是 0–1；不知道大小時是 null。 */
private suspend fun download(flow: Flow<DownloadStatus>, status: suspend () -> Int, onProgress: (Float?) -> Unit) {
    var total = 0L
    var failure: GenAiException? = null
    onProgress(null)
    flow.collect {
        when (it) {
            is DownloadStatus.DownloadStarted -> total = it.bytesToDownload
            is DownloadStatus.DownloadProgress -> if (total > 0) onProgress((it.totalBytesDownloaded.toFloat() / total).coerceIn(0f, 1f))
            is DownloadStatus.DownloadFailed -> failure = it.e
            else -> {}
        }
    }
    // 語音模型：系統會跳出自己的視窗問要不要下載，但 API 5 秒後就回報失敗（2026-12-14 模擬器實測），所以再等使用者按、等它下載
    repeat(60) {
        if (status() == FeatureStatus.AVAILABLE) return
        if (failure != null && "retried" !in failure?.message.orEmpty()) throw IllegalStateException("下載模型失敗：${failure?.message}", failure)
        delay(2000)
    }
    error("模型還沒下載好。請在系統跳出的視窗按「下載」，完成後再試一次")
}

/** 轉成看得懂的訊息；不能在背景用的換成 [NeedsForeground]，讓佇列等 App 回到前景。 */
private fun readable(e: GenAiException): Exception = when (e.errorCode) {
    GenAiException.ErrorCode.BACKGROUND_USE_BLOCKED -> NeedsForeground()
    GenAiException.ErrorCode.PER_APP_BATTERY_USE_QUOTA_EXCEEDED -> IllegalStateException("今天用量到系統上限了，晚點再試", e)
    GenAiException.ErrorCode.BUSY -> IllegalStateException("手機的模型正在忙，晚點再試", e)
    GenAiException.ErrorCode.NOT_ENOUGH_DISK_SPACE -> IllegalStateException("手機空間不足，無法下載模型", e)
    else -> e
}

private suspend fun <T> retryWhenBusy(block: suspend () -> T): T {
    for (wait in listOf(2L, 5L, 15L, 30L)) {
        try { return block() } catch (e: GenAiException) {
            if (e.errorCode != GenAiException.ErrorCode.BUSY) throw readable(e)
            delay(maxOf(e.retryDelay?.toMillis() ?: 0, wait * 1000).coerceAtMost(60_000))
        }
    }
    return try { block() } catch (e: GenAiException) { throw readable(e) }
}

/** 台灣華語語音辨識。有 Gemini 版（Advanced）就用，沒有就用一般版（Basic）。 */
class MlKitSpeech(private val context: Context, private val language: String = LANGUAGE) {
    private fun client(mode: Int): SpeechRecognizer = SpeechRecognition.getClient(speechRecognizerOptions {
        locale = Locale.forLanguageTag(language)
        preferredMode = mode
    })

    private fun mode(): Pair<Int, Int> = runBlocking {
        val modes = listOf(SpeechRecognizerOptions.Mode.MODE_ADVANCED, SpeechRecognizerOptions.Mode.MODE_BASIC)
        modes.map { m -> m to client(m).use { it.checkStatus() } }.let { all -> all.firstOrNull { it.second != FeatureStatus.UNAVAILABLE } ?: all.last() }
    }

    fun state(): ModelState {
        val s = runCatching { modelState(mode().second) }.getOrDefault(ModelState.UNSUPPORTED)
        return if (s != ModelState.UNSUPPORTED && !hasPermission(context)) ModelState.NEEDS_PERMISSION else s
    }

    /** 需要時先下載模型，再把引擎交給 [block]。 */
    fun <T> use(onDownload: (Float?) -> Unit, block: (SpeechEngine) -> T): T {
        val (mode, status) = mode()
        check(status != FeatureStatus.UNAVAILABLE) { "這支手機不支援繁體中文語音辨識" }
        return client(mode).use { r ->
            if (status != FeatureStatus.AVAILABLE) runBlocking { download(r.download(), { r.checkStatus() }, onDownload) }
            block(Engine(r, if (mode == SpeechRecognizerOptions.Mode.MODE_ADVANCED) "mlkit-speech-advanced" else "mlkit-speech-basic"))
        }
    }

    /**
     * 用串流模式，不用文件建議的整檔模式：整檔模式會漏掉一半以上的字，也不給時間（2026-12-14 實測，錯字率 55% 對 1%）。
     * 串流模式原本要求即時速度；放慢到 [SPEED] 倍速送，引擎來不及時寫入端會自動等（pipe 滿了），10 分鐘的錄音沒有漏。
     */
    private class Engine(private val r: SpeechRecognizer, override val name: String) : SpeechEngine {
        override fun recognize(decode: (sink: (ShortArray) -> Unit) -> Unit, heard: (SpeechEngine.Heard) -> Unit) = runBlocking<Unit> {
            val (read, write) = ParcelFileDescriptor.createPipe()
            var failure: GenAiException? = null
            var decodeError: Throwable? = null
            val feeder = thread(name = "speech-feed") {
                // 引擎先停的話這裡會寫失敗，一樣算沒做完
                runCatching { ParcelFileDescriptor.AutoCloseOutputStream(write).use { out -> decode(paced(out)) } }.onFailure { decodeError = it }
            }
            try {
                AudioSource.fromPfd(read, AudioSource.Mode.STREAMING).use { source ->
                    r.startRecognition(speechRecognizerRequest { audioSource = source; recognitionOptions { enableWordTiming = true } }).collect {
                        when (it) {
                            is SpeechRecognizerResponse.FinalTextResponse ->
                                heard(SpeechEngine.Heard(it.text, it.wordTimings.map { w -> SpeechEngine.Word(w.text, w.timestampMs) }))
                            is SpeechRecognizerResponse.ErrorResponse -> failure = it.e
                            else -> {}
                        }
                    }
                }
            } finally {
                runCatching { read.close() } // 讓還在寫的 feeder 停下來
                feeder.join()
            }
            // 沒有人說話也是用「錯誤」回報，沒有專用的錯誤碼
            failure?.let { if ("NO_SPEECH" !in it.message.orEmpty()) throw readable(it) }
            decodeError?.let { throw IllegalStateException("辨識中途停止：${it.message}", it) }
        }

        private fun paced(out: OutputStream): (ShortArray) -> Unit {
            val began = System.nanoTime()
            var samples = 0L
            return { pcm ->
                out.write(ByteBuffer.allocate(pcm.size * 2).order(ByteOrder.LITTLE_ENDIAN).apply { asShortBuffer().put(pcm) }.array())
                samples += pcm.size
                val ahead = samples * 1000 / AudioFormat.SAMPLE_RATE / SPEED - (System.nanoTime() - began) / 1_000_000
                if (ahead > 20) Thread.sleep(ahead)
            }
        }
    }

    companion object {
        private const val SPEED = 8
        /** ML Kit 只認這個寫法：給 zh-TW 會說不支援。 */
        private const val LANGUAGE = "cmn-Hant-TW"
        /** 寫進逐字稿的語言，跟 iOS 相同。 */
        const val LOCALE = "zh-TW"
        /** 不會開麥克風；ML Kit 讀錄音檔也要求這個權限（2026-12-14 模擬器實測）。 */
        const val PERMISSION = Manifest.permission.RECORD_AUDIO
        fun hasPermission(c: Context) = c.checkSelfPermission(PERMISSION) == PackageManager.PERMISSION_GRANTED
    }
}

/** Gemini Nano（系統的 AICore）。只有部分手機有。 */
class GeminiNano {
    fun state(): ModelState = runCatching { Generation.getClient().let { m -> try { runBlocking { modelState(m.checkStatus()) } } finally { m.close() } } }
        .getOrDefault(ModelState.UNSUPPORTED)

    fun <T> use(onDownload: (Float?) -> Unit, block: (LocalModel) -> T): T {
        val m = Generation.getClient()
        try {
            val status = runBlocking { m.checkStatus() }
            check(status != FeatureStatus.UNAVAILABLE) { "這支手機沒有 Gemini Nano" }
            if (status != FeatureStatus.AVAILABLE) runBlocking { download(m.download(), { m.checkStatus() }, onDownload) }
            return block(object : LocalModel {
                override val name = "gemini-nano"
                private val limit by lazy { runBlocking { retryWhenBusy { m.getTokenLimit() } } }
                override fun contextSize() = limit
                override fun countTokens(text: String) =
                    runBlocking { retryWhenBusy { m.countTokens(generateContentRequest(TextPart(text)) {}).totalTokens } }
                override fun generate(prompt: String, maxOutputTokens: Int) = runBlocking {
                    retryWhenBusy {
                        m.generateContent(generateContentRequest(TextPart(prompt)) { this.maxOutputTokens = maxOutputTokens; temperature = 0.2f })
                            .candidates.firstOrNull()?.text.orEmpty()
                    }
                }
            })
        } finally {
            m.close()
        }
    }
}
