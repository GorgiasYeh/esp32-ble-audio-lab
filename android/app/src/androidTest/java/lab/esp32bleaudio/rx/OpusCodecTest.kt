package lab.esp32bleaudio.rx

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.nio.ByteOrder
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

    /** 解碼整段接成一個陣列（測試用，錄音都很短）。 */
    private fun decodeAll(frames: List<Bytes>, from: Int = 0): ShortArray {
        val out = ArrayList<ShortArray>()
        OpusDecoder.decode(frames, from) { out += it; true }
        return out.fold(ShortArray(0)) { a, b -> a + b }
    }

    /** 過零次數估頻率。 */
    private fun frequency(pcm: ShortArray, from: Int, n: Int): Double {
        var crossings = 0
        for (i in from + 1 until from + n) if ((pcm[i - 1] < 0) != (pcm[i] < 0)) crossings++
        return crossings / 2.0 / (n.toDouble() / AudioFormat.SAMPLE_RATE)
    }

    private fun assertTone(second: Int, pcm: ShortArray, from: Int) =
        assertEquals(ToneSource.frequency(second), frequency(pcm, from, 8000), 5.0, "第 $second 秒")

    @Test fun roundTripKeepsTonePerSecond() {
        val frames = encodeSeconds(3)
        assertTrue(frames.size >= 145, "大約每個 frame 一個封包：${frames.size}")
        val sizes = frames.map { it.size }
        assertTrue(sizes.average() in 30.0..90.0, "24 kbps ≈ 60 bytes/frame：平均 ${sizes.average()}")
        assertTrue(sizes.max() <= 255, ".baf 每 frame 最多 255 bytes")
        val pcm = decodeAll(Baf.decode(Baf.encode(RecordingFileHeader(1, 0), frames))!!.frames)
        assertEquals(frames.size * AudioFormat.SAMPLES_PER_FRAME, pcm.size)
        // 每秒中段量 0.5 秒（避開換頻與編碼器延遲）
        for (s in 0 until 2) assertTone(s, pcm, s * 16000 + 4000)
    }

    /** 遺失的 frame 補靜音，後面的聲音不能往前移。 */
    @Test fun missingFramesKeepTimeAlignment() {
        val frames = encodeSeconds(4).take(190).toMutableList()
        for (i in 50 until 100) frames[i] = Bytes.EMPTY // 第 1 秒整段遺失
        for (i in 180 until 190) frames[i] = Bytes.EMPTY // 結尾也缺
        val pcm = decodeAll(frames)
        assertEquals(190 * AudioFormat.SAMPLES_PER_FRAME, pcm.size)
        assertTone(0, pcm, 4000)
        assertTrue((20_000 until 30_000).all { pcm[it] == 0.toShort() }, "缺的那秒是靜音")
        assertTone(2, pcm, 2 * 16000 + 4000)
    }

    @Test fun startsFromMiddle() {
        val frames = encodeSeconds(3)
        val pcm = decodeAll(frames, from = 50)
        assertEquals((frames.size - 50) * AudioFormat.SAMPLES_PER_FRAME, pcm.size)
        assertTone(1, pcm, 4000)
    }

    @Test fun sinkCanStopEarlyAndAllMissingIsSilence() {
        var calls = 0
        OpusDecoder.decode(encodeSeconds(1)) { calls++; false }
        assertEquals(1, calls)
        val pcm = decodeAll(List(60) { Bytes.EMPTY })
        assertEquals(60 * AudioFormat.SAMPLES_PER_FRAME, pcm.size)
        assertTrue(pcm.all { it == 0.toShort() })
    }

    /** m4a 用系統的 MediaExtractor + AAC 解碼器讀回來，長度與頻率要對。 */
    @Test fun exportsPlayableM4a() {
        val dir = InstrumentationRegistry.getInstrumentation().targetContext.cacheDir
        val file = File(dir, "test.m4a")
        M4aExport.write(encodeSeconds(3), file)
        val ex = MediaExtractor().apply { setDataSource(file.path); selectTrack(0) }
        val format = ex.getTrackFormat(0)
        assertEquals("audio/mp4a-latm", format.getString(MediaFormat.KEY_MIME))
        assertEquals(16000, format.getInteger(MediaFormat.KEY_SAMPLE_RATE))
        assertEquals(3.0, format.getLong(MediaFormat.KEY_DURATION) / 1e6, 0.2)
        val codec = MediaCodec.createDecoderByType("audio/mp4a-latm").apply { configure(format, null, null, 0); start() }
        val info = MediaCodec.BufferInfo()
        val pcm = ArrayList<Short>()
        var eos = false
        while (!eos) {
            val i = codec.dequeueInputBuffer(10_000)
            if (i >= 0) {
                val n = ex.readSampleData(codec.getInputBuffer(i)!!, 0)
                codec.queueInputBuffer(i, 0, maxOf(n, 0), maxOf(ex.sampleTime, 0), if (n < 0) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0)
                ex.advance()
            }
            val o = codec.dequeueOutputBuffer(info, 10_000)
            if (o < 0) continue
            val b = codec.getOutputBuffer(o)!!.order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
            while (b.hasRemaining()) pcm += b.get()
            codec.releaseOutputBuffer(o, false)
            eos = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
        }
        codec.release(); ex.release(); file.delete()
        for (s in 0 until 2) assertTone(s, pcm.toShortArray(), s * 16000 + 5000)
    }
}
