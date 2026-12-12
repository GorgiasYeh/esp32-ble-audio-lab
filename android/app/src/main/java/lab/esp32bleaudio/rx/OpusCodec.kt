// Android 的 Opus 編解碼：MediaCodec audio/opus（ADR 0021）。對應 Swift Audio.swift 的 OpusEncoder / OpusDecoder。
// 送出的是原始 Opus 封包（不含 Ogg / OpusHead），與韌體 libopus、iOS AVAudioConverter 相同。
package lab.esp32bleaudio.rx

import android.media.MediaCodec
import android.media.MediaFormat
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.ShortBuffer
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
 * 把原始 Opus 封包依序解碼成 16 kHz 16-bit PCM，邊解邊交出去（一小時的錄音整段放記憶體會超過 heap 上限）。
 * 位置以 frame 編號（輸出的時間戳）對齊：空的 frame（`.baf` 裡 len = 0，代表遺失）補 20 ms 靜音。
 * Android 的軟體解碼器輸出 48 kHz，這裡每 3 個樣本取平均降回 16 kHz（平均也順便當低通）。
 */
object OpusDecoder {
    private const val FRAME_US = 20_000L
    private const val N = AudioFormat.SAMPLES_PER_FRAME
    /** 從中間開始時先多解這幾個 frame 讓解碼器進入狀況，不輸出。 */
    private const val WARM_UP = 4

    /** 從第 [from] 個 frame 解到最後。[sink] 回傳 false 就中止。會擋住呼叫的執行緒。 */
    fun decode(frames: List<Bytes>, from: Int = 0, sink: (ShortArray) -> Boolean) {
        val codec = MediaCodec.createDecoderByType(MIME)
        try {
            codec.configure(
                MediaFormat.createAudioFormat(MIME, AudioFormat.SAMPLE_RATE, 1).apply {
                    setByteBuffer("csd-0", opusHead())
                    setByteBuffer("csd-1", longLE(0)) // codec delay（ns）：不跳過開頭，frame 對齊 seq
                    setByteBuffer("csd-2", longLE(0)) // seek pre-roll（ns）
                },
                null, null, 0,
            )
            codec.start()
            run(codec, frames, from.coerceIn(0, frames.size), sink)
        } finally {
            runCatching { codec.stop() }
            codec.release()
        }
    }

    private fun run(codec: MediaCodec, frames: List<Bytes>, from: Int, sink: (ShortArray) -> Boolean) {
        val info = MediaCodec.BufferInfo()
        var next = maxOf(0, from - WARM_UP)
        var position = from.toLong() * N // 已交出的樣本位置
        var rate = 48_000
        var inputDone = false
        var idle = 0

        /** 把 [start, start + pcm.size) 交出去：前面有洞補靜音，已交過的部分略過。 */
        fun emit(start: Long, pcm: ShortArray): Boolean {
            while (position < start) {
                val gap = ShortArray(minOf(start - position, 16_000L).toInt())
                position += gap.size
                if (!sink(gap)) return false
            }
            val skip = (position - start).toInt()
            if (skip >= pcm.size) return true
            position = start + pcm.size
            return sink(if (skip == 0) pcm else pcm.copyOfRange(skip, pcm.size))
        }

        while (true) {
            if (!inputDone) {
                while (next < frames.size && frames[next].size == 0) next++
                val i = codec.dequeueInputBuffer(0)
                if (i >= 0) {
                    if (next < frames.size) {
                        val f = frames[next]
                        codec.getInputBuffer(i)!!.apply { clear(); put(f.toByteArray()) }
                        codec.queueInputBuffer(i, 0, f.size, next * FRAME_US, 0)
                        next++
                    } else {
                        codec.queueInputBuffer(i, 0, 0, next * FRAME_US, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        inputDone = true
                    }
                }
            }
            val o = codec.dequeueOutputBuffer(info, TIMEOUT_US)
            if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                rate = codec.outputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                continue
            }
            if (o < 0) {
                check(++idle < 500) { "Opus 解碼器沒有回應" } // 約 5 秒
                continue
            }
            idle = 0
            val b = codec.getOutputBuffer(o)!!.order(ByteOrder.LITTLE_ENDIAN)
            b.position(info.offset); b.limit(info.offset + info.size)
            val pcm = downsample(b.asShortBuffer(), rate / AudioFormat.SAMPLE_RATE)
            codec.releaseOutputBuffer(o, false)
            val frame = (info.presentationTimeUs + FRAME_US / 2) / FRAME_US
            if (pcm.isNotEmpty() && !emit(frame * N, pcm)) return
            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
        }
        emit(frames.size.toLong() * N, ShortArray(0)) // 結尾缺的 frame
    }

    private fun downsample(s: ShortBuffer, factor: Int): ShortArray = ShortArray(s.remaining() / factor) { j ->
        var sum = 0
        for (k in 0 until factor) sum += s.get(s.position() + j * factor + k)
        (sum / factor).toShort()
    }

    /** RFC 7845 OpusHead：單聲道、pre-skip 0、原始取樣率 16 kHz。 */
    private fun opusHead(): ByteBuffer = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN).apply {
        put("OpusHead".toByteArray()); put(1); put(1)
        putShort(0); putInt(AudioFormat.SAMPLE_RATE); putShort(0); put(0)
        flip()
    }

    private fun longLE(v: Long): ByteBuffer = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).apply { putLong(v); flip() }
}
