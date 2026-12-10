// 虛擬裝置的音訊周邊：語音範例（WAV）與虛擬喇叭（ADR 0010 本機試聽）。對應 iOS VirtualDevicePanel.swift 的 VirtualSpeaker。
package lab.esp32bleaudio.rx

import android.media.AudioAttributes
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import lab.esp32bleaudio.core.AudioFormat
import lab.esp32bleaudio.core.VirtualDevice

object Wav {
    /** 讀 16 kHz 單聲道 16-bit PCM WAV（會跳過 LIST、FLLR 等其他 chunk）。 */
    fun readPcm16(input: InputStream): FloatArray {
        val b = ByteBuffer.wrap(input.readBytes()).order(ByteOrder.LITTLE_ENDIAN)
        require(b.remaining() >= 12 && b.getInt(0) == 0x46464952 && b.getInt(8) == 0x45564157) { "不是 WAV" }
        var pos = 12
        var format: Triple<Int, Int, Int>? = null // channels, rate, bits
        while (pos + 8 <= b.limit()) {
            val id = b.getInt(pos)
            val size = b.getInt(pos + 4)
            val body = pos + 8
            when (id) {
                0x20746D66 -> format = Triple(b.getShort(body + 2).toInt(), b.getInt(body + 4), b.getShort(body + 14).toInt()) // "fmt "
                0x61746164 -> { // "data"
                    val (ch, rate, bits) = requireNotNull(format) { "WAV 缺 fmt" }
                    require(ch == 1 && rate == AudioFormat.SAMPLE_RATE && bits == 16) { "需要 16 kHz 單聲道 16-bit，實際 $ch ch $rate Hz $bits bit" }
                    val n = minOf(size, b.limit() - body) / 2
                    return FloatArray(n) { b.getShort(body + it * 2) / 32768f }
                }
            }
            pos = body + size + (size and 1)
        }
        error("WAV 缺 data")
    }
}

/**
 * 虛擬裝置的喇叭：收到 Start 就把 Opus frame 解碼成 PCM 播出（韌體是 audio task 解碼後寫到 ES8311）。
 * 只有「自己播完」才回報 [onFinished]；被 stop / 換段停掉的不回報。所有方法在主執行緒呼叫。
 */
class VirtualSpeaker {
    var onFinished: ((Int) -> Unit)? = null
    private val main = Handler(Looper.getMainLooper())
    private val decoder = Executors.newSingleThreadExecutor { Thread(it, "speaker-decode").apply { isDaemon = true } }
    private var track: AudioTrack? = null
    private var token = 0

    fun handle(cmd: VirtualDevice.Playback) {
        when (cmd) {
            is VirtualDevice.Playback.Start -> {
                stop()
                token = cmd.token
                val t = cmd.token
                decoder.execute {
                    val pcm = runCatching { OpusDecoder().use { it.decodeAll(cmd.frames) } }.getOrDefault(FloatArray(0))
                    main.post { if (token == t && pcm.isNotEmpty()) play(pcm, t) }
                }
            }
            is VirtualDevice.Playback.Pause -> if (cmd.paused) track?.pause() else track?.play()
            VirtualDevice.Playback.Stop -> stop()
        }
    }

    private fun play(pcm: FloatArray, t: Int) {
        val tr = AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            .setAudioFormat(android.media.AudioFormat.Builder()
                .setEncoding(android.media.AudioFormat.ENCODING_PCM_FLOAT)
                .setSampleRate(AudioFormat.SAMPLE_RATE)
                .setChannelMask(android.media.AudioFormat.CHANNEL_OUT_MONO).build())
            .setTransferMode(AudioTrack.MODE_STATIC)
            .setBufferSizeInBytes(pcm.size * 4)
            .build()
        tr.write(pcm, 0, pcm.size, AudioTrack.WRITE_BLOCKING)
        tr.notificationMarkerPosition = pcm.size
        tr.setPlaybackPositionUpdateListener(object : AudioTrack.OnPlaybackPositionUpdateListener {
            override fun onMarkerReached(track: AudioTrack) {
                if (this@VirtualSpeaker.track !== track) return
                stop(advanceToken = false)
                onFinished?.invoke(t)
            }
            override fun onPeriodicNotification(track: AudioTrack) {}
        }, main)
        tr.play()
        track = tr
    }

    private fun stop(advanceToken: Boolean = true) {
        if (advanceToken) token++ // 還在解碼的那段作廢
        track?.run { runCatching { stop() }; release() }
        track = null
    }
}
