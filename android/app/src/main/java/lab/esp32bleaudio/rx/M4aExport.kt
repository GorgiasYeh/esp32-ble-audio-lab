// `.baf` → AAC `.m4a`（分享用，ADR 0005）。對應 iOS 的 AudioExport.writeM4A：16 kHz 單聲道、48 kbps。
package lab.esp32bleaudio.rx

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.File
import java.nio.ByteOrder
import lab.esp32bleaudio.core.AudioFormat
import lab.esp32bleaudio.core.Bytes

object M4aExport {
    /** 邊解碼 Opus 邊編 AAC，不把整段 PCM 放進記憶體。會擋住呼叫的執行緒；失敗時刪掉寫到一半的檔。 */
    fun write(frames: List<Bytes>, file: File) {
        require(frames.isNotEmpty()) { "這段錄音沒有內容" }
        try {
            AacWriter(file).use { w ->
                OpusDecoder.decode(frames) { w.write(it); true }
                w.finish()
            }
        } catch (e: Throwable) {
            file.delete()
            throw e
        }
    }

    private class AacWriter(file: File) : AutoCloseable {
        private val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
        private val muxer = MediaMuxer(file.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        private val info = MediaCodec.BufferInfo()
        private var track = -1
        private var samples = 0L

        init {
            codec.configure(
                MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, AudioFormat.SAMPLE_RATE, 1).apply {
                    setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                    setInteger(MediaFormat.KEY_BIT_RATE, 48_000)
                },
                null, null, MediaCodec.CONFIGURE_FLAG_ENCODE,
            )
            codec.start()
        }

        fun write(pcm: ShortArray) {
            var i = 0
            while (i < pcm.size) i += queue(pcm, i, 0)
        }

        fun finish() {
            queue(ShortArray(0), 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
            var idle = 0
            while (!drain(10_000)) check(++idle < 500) { "AAC 編碼器沒有回應" }
            muxer.stop()
        }

        private fun queue(pcm: ShortArray, from: Int, flags: Int): Int {
            var tries = 0
            while (true) {
                val i = codec.dequeueInputBuffer(10_000)
                if (i < 0) {
                    drain(0)
                    check(++tries < 500) { "AAC 編碼器沒有回應" }
                    continue
                }
                val b = codec.getInputBuffer(i)!!.order(ByteOrder.LITTLE_ENDIAN)
                b.clear()
                val n = minOf(pcm.size - from, b.remaining() / 2)
                b.asShortBuffer().put(pcm, from, n)
                codec.queueInputBuffer(i, 0, n * 2, samples * 1_000_000 / AudioFormat.SAMPLE_RATE, flags)
                samples += n
                if (flags == 0) drain(0)
                return n
            }
        }

        /** 把編好的封包寫進檔案。回傳是否已到結尾。 */
        private fun drain(timeoutUs: Long): Boolean {
            while (true) {
                val o = codec.dequeueOutputBuffer(info, timeoutUs)
                if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    track = muxer.addTrack(codec.outputFormat)
                    muxer.start()
                    continue
                }
                if (o < 0) return false
                // codec config 已經在 outputFormat 裡，不寫成音訊
                if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0 && info.size > 0) {
                    muxer.writeSampleData(track, codec.getOutputBuffer(o)!!, info)
                }
                codec.releaseOutputBuffer(o, false)
                if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return true
            }
        }

        override fun close() {
            runCatching { codec.stop() }
            codec.release()
            runCatching { muxer.release() }
        }
    }
}
