package lab.esp32bleaudio.rx

import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import lab.esp32bleaudio.core.AudioFormat
import lab.esp32bleaudio.core.Baf
import lab.esp32bleaudio.core.Bytes
import lab.esp32bleaudio.core.RecordingFileHeader
import lab.esp32bleaudio.core.ToneSource
import org.junit.Test
import org.junit.runner.RunWith

/** 在模擬器 / 手機上跑：MediaCodec Opus 來回編解碼後，合成訊號的頻率要推得回是第幾秒（ADR 0005）。 */
@RunWith(AndroidJUnit4::class)
class OpusCodecTest {
    private fun encodeSeconds(seconds: Int): List<Bytes> {
        val src = ToneSource()
        val enc = OpusEncoder()
        val frames = ArrayList<Bytes>()
        repeat(seconds * 50) { frames += enc.encode(src.nextFrame()) }
        enc.close()
        return frames
    }

    /** 過零次數估頻率。 */
    private fun frequency(pcm: FloatArray, from: Int, n: Int): Double {
        var crossings = 0
        for (i in from + 1 until from + n) if ((pcm[i - 1] < 0) != (pcm[i] < 0)) crossings++
        return crossings / 2.0 / (n.toDouble() / AudioFormat.SAMPLE_RATE)
    }

    @Test fun roundTripKeepsTonePerSecond() {
        val frames = encodeSeconds(3)
        assertTrue(frames.size >= 145, "大約每個 frame 一個封包：${frames.size}")
        val sizes = frames.map { it.size }
        assertTrue(sizes.average() in 30.0..90.0, "24 kbps ≈ 60 bytes/frame：平均 ${sizes.average()}")
        assertTrue(sizes.max() <= 255, ".baf 每 frame 最多 255 bytes")

        val pcm = OpusDecoder().use { it.decodeAll(frames) }
        assertEquals(frames.size * AudioFormat.SAMPLES_PER_FRAME, pcm.size)
        // 每秒中段量 0.5 秒（避開換頻與編碼器延遲）
        for (s in 0 until 2) {
            val f = frequency(pcm, s * 16000 + 4000, 8000)
            assertEquals(ToneSource.frequency(s), f, 5.0, "第 $s 秒")
        }
    }

    @Test fun emptyFrameIsSilence() {
        val pcm = OpusDecoder().use { it.decode(Bytes.EMPTY) }
        assertEquals(AudioFormat.SAMPLES_PER_FRAME, pcm.size)
        assertTrue(pcm.all { it == 0f })
    }

    @Test fun bafFramesDecode() {
        val frames = encodeSeconds(1)
        val baf = Baf.encode(RecordingFileHeader(1, 0), frames)
        val back = Baf.decode(baf)!!.frames
        val pcm = OpusDecoder().use { it.decodeAll(back) }
        assertEquals(ToneSource.frequency(0), frequency(pcm, 4000, 8000), 5.0)
    }
}
