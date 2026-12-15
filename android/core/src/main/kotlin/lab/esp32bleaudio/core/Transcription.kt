// 錄音 → 逐字稿（ADR 0021 A5）。辨識引擎藏在 [SpeechEngine] 後面；把字組成句子的部分可以在 Mac 上測。
package lab.esp32bleaudio.core

import java.time.Instant

interface SpeechEngine {
    /** 寫進逐字稿的引擎名稱。 */
    val name: String
    /**
     * 辨識整段錄音。[decode] 會把 16 kHz 單聲道 PCM 依序交給 sink。會擋住呼叫的執行緒，沒有辨識完整段就要丟錯誤。
     * [heard] 每有一批確定的結果就呼叫一次。
     */
    fun recognize(decode: (sink: (ShortArray) -> Unit) -> Unit, heard: (Heard) -> Unit)

    data class Word(val text: String, val startMs: Long)
    /** [words] 可能是空的（引擎沒有給時間）。 */
    data class Heard(val text: String, val words: List<Word>)
}

/** 系統不准在背景使用模型：等 App 回到前景再做（[JobQueue] 會處理）。 */
class NeedsForeground(message: String = "要把 App 留在畫面上才能繼續") : Exception(message)

object Transcription {
    /** [totalSamples] 是錄音長度，也用來算進度（0–1）。 */
    fun run(engine: SpeechEngine, locale: String, totalSamples: Long, progress: (Float) -> Unit = {}, decode: (sink: (ShortArray) -> Unit) -> Unit): Transcript {
        val began = System.nanoTime()
        val createdAt: Instant = nowSeconds()
        val words = ArrayList<SpeechEngine.Word>()
        var fed = 0L
        engine.recognize({ sink ->
            decode { pcm ->
                sink(pcm)
                val before = fed * 100 / maxOf(totalSamples, 1)
                fed += pcm.size
                if (fed * 100 / maxOf(totalSamples, 1) != before) progress((fed.toFloat() / totalSamples).coerceAtMost(1f))
            }
        }) { h ->
            // 沒有時間就整批當一句，接在前一句後面
            if (h.words.isNotEmpty()) words += h.words
            else if (h.text.isNotBlank()) words += SpeechEngine.Word(h.text, words.lastOrNull()?.let { it.startMs + 1 } ?: 0)
        }
        return Transcript(
            locale = locale, engine = engine.name, createdAt = createdAt, audioDuration = totalSamples.toDouble() / AudioFormat.SAMPLE_RATE,
            elapsed = (System.nanoTime() - began) / 1e9, segments = sentences(words, totalSamples * 1000 / AudioFormat.SAMPLE_RATE),
        )
    }

    /**
     * 把一個個字組成句子：句末標點、停頓一秒以上就換句。引擎不一定給標點，所以句子變長後，短一點的停頓或逗號也換句。
     * 只有每個字的開始時間，停頓用「下一個字的開始」估計。
     */
    internal fun sentences(heard: List<SpeechEngine.Word>, durationMs: Long): List<Transcript.Segment> {
        val words = splitPhrases(heard)
        val out = ArrayList<Transcript.Segment>()
        var text = ""
        var start = 0L
        words.forEachIndexed { i, w ->
            if (w.text.isBlank()) return@forEachIndexed
            if (text.isEmpty()) start = w.startMs
            text = join(text, w.text.trim())
            val following = words.getOrNull(i + 1)
            val next = following?.startMs ?: Long.MAX_VALUE
            // 一個字大約說多久：中文一個字 0.25 秒，英文一個字母 0.08 秒
            val spoken = w.startMs + w.text.trim().sumOf { if (it.code < 128) 80L else 250L }
            val pause = next - spoken
            val last = text.last()
            val width = text.sumOf { if (it.code < 128) 1L else 2L } // 中文字算兩格寬
            val end = last in "。！？!?" || (last == '.' && following?.text?.trim()?.firstOrNull()?.isDigit() != true) || pause > 1000 ||
                (width > 80 && (pause > 400 || last in "，、；,;")) || width > 200
            if (end) {
                out += Transcript.Segment(start / 1000.0, minOf(next, spoken, maxOf(durationMs, start)) / 1000.0, text)
                text = ""
            }
        }
        return out
    }

    /**
     * 中文沒有空白，引擎給的「字」其實是兩個停頓之間的一整串（2026-12-15 實測常常 100–500 字）。
     * 在中文標點後面切開，時間按字數分到這串的時間裡（估計值，講話速度大致平均）。
     */
    internal fun splitPhrases(words: List<SpeechEngine.Word>): List<SpeechEngine.Word> = words.flatMapIndexed { i, w ->
        val text = w.text.trim()
        if (text.length <= 20) return@flatMapIndexed listOf(w)
        val pieces = Regex("[^，。？！、；：]+[，。？！、；：]*").findAll(text).flatMap { it.value.chunked(50) }.toList() // 沒有標點的長串也切，句子才不會太長
        if (pieces.size < 2) return@flatMapIndexed listOf(w)
        val next = words.getOrNull(i + 1)?.startMs
        val span = minOf(next?.let { it - w.startMs } ?: Long.MAX_VALUE, text.length * 250L).coerceAtLeast(0)
        var offset = 0
        pieces.map { p -> SpeechEngine.Word(p, w.startMs + span * offset / text.length).also { offset += p.length } }
    }

    /** 中文直接接，英文字之間補空白。 */
    private fun join(a: String, b: String) = if (a.isNotEmpty() && a.last().code < 128 && b.first().code < 128) "$a $b" else a + b
}
