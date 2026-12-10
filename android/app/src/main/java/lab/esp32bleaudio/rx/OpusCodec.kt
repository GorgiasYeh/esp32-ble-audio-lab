// Android 的 Opus 編解碼：MediaCodec audio/opus（ADR 0021）。對應 Swift Audio.swift 的 OpusEncoder / OpusDecoder。
// 送出的是原始 Opus 封包（不含 Ogg / OpusHead），與韌體 libopus、iOS AVAudioConverter 相同。
package lab.esp32bleaudio.rx

import android.media.MediaCodec
import android.media.MediaFormat
import java.nio.ByteBuffer
import java.nio.ByteOrder
import lab.esp32bleaudio.core.AudioFormat
import lab.esp32bleaudio.core.Bytes
import lab.esp32bleaudio.core.FrameEncoder

private const val MIME = MediaFormat.MIMETYPE_AUDIO_OPUS
private const val TIMEOUT_US = 10_000L

/** 16 kHz 單聲道、24 kbps（與 iOS 和韌體相同）。每次 encode 一個 20 ms frame。 */
class OpusEncoder(bitrate: Int = 24_000) : FrameEncoder {
    private val codec = MediaCodec.createEncoderByType(MIME).apply {
        configure(
            MediaFormat.createAudioFormat(MIME, AudioFormat.SAMPLE_RATE, 1).apply {
                setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
            },
            null, null, MediaCodec.CONFIGURE_FLAG_ENCODE,
        )
        start()
    }
    private val info = MediaCodec.BufferInfo()
    private var ptsUs = 0L

    override fun encode(pcm: FloatArray): List<Bytes> {
        val i = codec.dequeueInputBuffer(TIMEOUT_US)
        if (i >= 0) {
            val buf = codec.getInputBuffer(i)!!.order(ByteOrder.LITTLE_ENDIAN)
            buf.clear()
            for (s in pcm) buf.putShort((s.coerceIn(-1f, 1f) * 32767).toInt().toShort())
            codec.queueInputBuffer(i, 0, pcm.size * 2, ptsUs, 0)
            ptsUs += 1_000_000L * pcm.size / AudioFormat.SAMPLE_RATE
        }
        // 第一次要等編碼器暖機；之後每送一個 frame 通常馬上出一個封包。
        return drain(if (ptsUs <= 20_000) TIMEOUT_US else 2_000)
    }

    private fun drain(firstTimeoutUs: Long): List<Bytes> {
        val out = ArrayList<Bytes>(1)
        var timeout = firstTimeoutUs
        while (true) {
            val o = codec.dequeueOutputBuffer(info, timeout)
            if (o < 0) break // TRY_AGAIN / FORMAT_CHANGED：這次沒有封包
            timeout = 0
            val isConfig = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0
            if (!isConfig && info.size > 0) {
                val b = codec.getOutputBuffer(o)!!
                val bytes = ByteArray(info.size)
                b.position(info.offset); b.get(bytes)
                out += Bytes(bytes)
            }
            codec.releaseOutputBuffer(o, false)
        }
        return out
    }

    override fun close() {
        runCatching { codec.stop() }
        codec.release()
    }
}

/**
 * 解碼原始 Opus 封包成 16 kHz Float PCM。空的 frame（`.baf` 裡 len = 0，代表遺失）回傳 20 ms 靜音。
 * Android 的軟體解碼器輸出 48 kHz，這裡每 3 個樣本取平均降回 16 kHz（平均也順便當低通）。
 */
class OpusDecoder : AutoCloseable {
    private val codec = MediaCodec.createDecoderByType(MIME).apply {
        configure(
            MediaFormat.createAudioFormat(MIME, AudioFormat.SAMPLE_RATE, 1).apply {
                setByteBuffer("csd-0", opusHead())
                setByteBuffer("csd-1", longLE(0)) // codec delay（ns）：不跳過開頭，frame 對齊 seq
                setByteBuffer("csd-2", longLE(0)) // seek pre-roll（ns）
            },
            null, null, 0,
        )
        start()
    }
    private val info = MediaCodec.BufferInfo()
    private var outRate = AudioFormat.SAMPLE_RATE
    private var ptsUs = 0L

    fun decode(frame: Bytes): FloatArray {
        if (frame.size == 0) return FloatArray(AudioFormat.SAMPLES_PER_FRAME)
        val i = codec.dequeueInputBuffer(TIMEOUT_US)
        if (i < 0) return FloatArray(AudioFormat.SAMPLES_PER_FRAME)
        codec.getInputBuffer(i)!!.apply { clear(); put(frame.toByteArray()) }
        codec.queueInputBuffer(i, 0, frame.size, ptsUs, 0)
        ptsUs += 20_000
        val pcm = ArrayList<Short>(AudioFormat.SAMPLES_PER_FRAME * 3)
        var timeout = TIMEOUT_US
        while (true) {
            val o = codec.dequeueOutputBuffer(info, timeout)
            if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                outRate = codec.outputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                continue
            }
            if (o < 0) break
            timeout = 0
            val b = codec.getOutputBuffer(o)!!.order(ByteOrder.LITTLE_ENDIAN)
            b.position(info.offset); b.limit(info.offset + info.size)
            val s = b.asShortBuffer()
            while (s.hasRemaining()) pcm += s.get()
            codec.releaseOutputBuffer(o, false)
        }
        return resample(pcm)
    }

    /** 解碼整段（`.baf` 的 frames）。 */
    fun decodeAll(frames: List<Bytes>): FloatArray {
        val out = FloatArray(frames.size * AudioFormat.SAMPLES_PER_FRAME)
        var n = 0
        for (f in frames) {
            val pcm = decode(f)
            val k = minOf(pcm.size, out.size - n)
            pcm.copyInto(out, n, 0, k)
            n += k
        }
        return if (n == out.size) out else out.copyOf(n)
    }

    private fun resample(pcm: List<Short>): FloatArray {
        val factor = maxOf(1, outRate / AudioFormat.SAMPLE_RATE)
        return FloatArray(pcm.size / factor) { j ->
            var sum = 0
            for (k in 0 until factor) sum += pcm[j * factor + k]
            sum / factor / 32768f
        }
    }

    override fun close() {
        runCatching { codec.stop() }
        codec.release()
    }

    private companion object {
        /** RFC 7845 OpusHead：單聲道、pre-skip 0、原始取樣率 16 kHz。 */
        fun opusHead(): ByteBuffer = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN).apply {
            put("OpusHead".toByteArray()); put(1); put(1)
            putShort(0); putInt(AudioFormat.SAMPLE_RATE); putShort(0); put(0)
            flip()
        }

        fun longLE(v: Long): ByteBuffer = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).apply { putLong(v); flip() }
    }
}
