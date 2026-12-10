// 虛擬裝置的音訊來源與編碼介面（ADR 0005）。16 kHz 單聲道、20 ms（320 samples）一個 frame，與韌體相同。
// 真的 Opus 編解碼在 :app（Android MediaCodec），:core 只放介面與測試用的假編碼器。
package lab.esp32bleaudio.core

import kotlin.math.PI
import kotlin.math.sin

object AudioFormat {
    const val SAMPLE_RATE = 16000
    const val SAMPLES_PER_FRAME = 320
}

interface AudioSource {
    val name: String
    /** 下一個 20 ms 的 PCM（[AudioFormat.SAMPLES_PER_FRAME] 個 Float，−1…1）。 */
    fun nextFrame(): FloatArray
}

/**
 * 合成訊號：第 n 秒的頻率 = 400 + 20 × (n mod 40) Hz。
 * 解碼後量頻率就能推回是第幾秒，缺口、錯位、重複可以寫成斷言（ADR 0005）。
 */
class ToneSource : AudioSource {
    override val name = "合成訊號"
    private var sampleIndex = 0L
    private var phase = 0.0

    override fun nextFrame(): FloatArray = FloatArray(AudioFormat.SAMPLES_PER_FRAME) {
        val second = (sampleIndex / AudioFormat.SAMPLE_RATE).toInt()
        phase += 2 * PI * frequency(second) / AudioFormat.SAMPLE_RATE
        if (phase > 2 * PI) phase -= 2 * PI
        sampleIndex++
        (0.3 * sin(phase)).toFloat()
    }

    companion object {
        fun frequency(second: Int): Double = 400.0 + 20 * (second % 40)
    }
}

/** 一段固定的 PCM（16 kHz 單聲道）循環播放。App 從音檔解碼後傳進來。 */
class PcmLoopSource(override val name: String, private val samples: FloatArray) : AudioSource {
    private var index = 0

    init { require(samples.isNotEmpty()) { "音檔是空的" } }

    override fun nextFrame(): FloatArray = FloatArray(AudioFormat.SAMPLES_PER_FRAME) {
        samples[index].also { index = (index + 1) % samples.size }
    }
}

interface FrameEncoder {
    /** 編碼一個 20 ms frame。編碼器可能延遲輸出，所以回傳 0 個以上的封包。 */
    fun encode(pcm: FloatArray): List<Bytes>
    fun close() {}
}

/** 測試用：固定大小、內容由序號決定的假 frame（不是有效的 Opus）。 */
class FakeEncoder(private val size: Int = 60) : FrameEncoder {
    private var counter = 0L

    override fun encode(pcm: FloatArray): List<Bytes> = listOf(payload(counter++, size))

    companion object {
        fun payload(index: Long, size: Int): Bytes = Bytes(ByteArray(size) { (index + it).toByte() })
    }
}
