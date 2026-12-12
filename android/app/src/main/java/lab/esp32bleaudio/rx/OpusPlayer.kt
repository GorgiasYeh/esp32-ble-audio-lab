// 邊解碼邊播放 Opus frame。錄音清單與虛擬喇叭共用。
package lab.esp32bleaudio.rx

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import android.util.Log
import kotlin.concurrent.thread
import lab.esp32bleaudio.core.AudioFormat
import lab.esp32bleaudio.core.Bytes

/**
 * 一個 frame = 20 ms，所以跳到某個時間只要從那個 frame 開始解碼。所有方法在主執行緒呼叫。
 * 其他 App 搶走音訊焦點、或拔掉耳機時暫停（不會突然從喇叭播出來）。
 */
class OpusPlayer(private val context: Context) {
    private val main = Handler(Looper.getMainLooper())
    private val audio = context.getSystemService(AudioManager::class.java)
    private val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
    private var run: Run? = null
    /** 系統要求暫停時呼叫（畫面要跟著更新）。 */
    var onPausedBySystem: (() -> Unit)? = null

    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT).setAudioAttributes(attributes)
        .setOnAudioFocusChangeListener({ if (it < 0) pauseBySystem() }, main).build()
    private val noisy = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) = pauseBySystem()
    }

    /** 目前播到第幾毫秒；沒在播時為 null。 */
    val positionMs: Long? get() = run?.positionMs

    /** [onEnd]：自己播完（null）或出錯時在主執行緒呼叫；被 [stop] 或換段停掉的不會呼叫。 */
    fun play(frames: List<Bytes>, fromMs: Long = 0, onEnd: (Throwable?) -> Unit) {
        stop()
        if (audio.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
            main.post { onEnd(IllegalStateException("其他 App 正在使用音訊（例如通話中）")) }
            return
        }
        context.registerReceiver(noisy, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY))
        val r = Run(frames, (fromMs / 20).toInt().coerceIn(0, frames.size))
        run = r
        thread(name = "opus-player") {
            val error = runCatching { r.loop() }.exceptionOrNull()
            error?.let { Log.w("ErhYu", "播放失敗", it) }
            main.post { if (run === r) { stop(); onEnd(error) } }
        }
    }

    fun pause() { run?.paused = true }

    fun resume() {
        val r = run ?: return
        if (audio.requestAudioFocus(focus) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) r.paused = false
        else onPausedBySystem?.invoke()
    }

    fun stop() {
        val r = run ?: return
        run = null
        r.cancelled = true
        context.unregisterReceiver(noisy)
        audio.abandonAudioFocusRequest(focus)
    }

    private fun pauseBySystem() {
        if (run?.paused != false) return
        pause()
        onPausedBySystem?.invoke()
    }

    private inner class Run(val frames: List<Bytes>, val from: Int) {
        @Volatile var paused = false
        @Volatile var cancelled = false
        @Volatile var positionMs = from * 20L

        fun loop() {
            val track = AudioTrack.Builder()
                .setAudioAttributes(attributes)
                .setAudioFormat(android.media.AudioFormat.Builder().setEncoding(android.media.AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(AudioFormat.SAMPLE_RATE).setChannelMask(android.media.AudioFormat.CHANNEL_OUT_MONO).build())
                .setTransferMode(AudioTrack.MODE_STREAM)
                .setBufferSizeInBytes(AudioFormat.SAMPLE_RATE) // 0.5 秒
                .build()
            try {
                // 預設要等緩衝區滿才出聲，比 0.5 秒短的錄音會永遠不開始
                track.startThresholdInFrames = AudioFormat.SAMPLES_PER_FRAME
                track.play()
                var written = 0
                OpusDecoder.decode(frames, from) { pcm ->
                    var i = 0
                    while (i < pcm.size && !cancelled) {
                        val n = if (syncPause(track)) 0 else track.write(pcm, i, pcm.size - i, AudioTrack.WRITE_NON_BLOCKING)
                        check(n >= 0) { "AudioTrack 錯誤 $n" }
                        i += n
                        if (n == 0) Thread.sleep(10)
                    }
                    written += i
                    !cancelled
                }
                // 等緩衝區播完；1 秒沒有前進就當作結束
                var last = -1
                var stalledMs = 0
                while (!cancelled && track.playbackHeadPosition < written && stalledMs < 1000) {
                    if (syncPause(track)) stalledMs = 0
                    else if (track.playbackHeadPosition == last) stalledMs += 20
                    else { last = track.playbackHeadPosition; stalledMs = 0 }
                    Thread.sleep(20)
                }
            } finally {
                track.release()
            }
        }

        /** 讓 AudioTrack 跟上暫停狀態，並更新播放位置。回傳是否暫停中。 */
        private fun syncPause(track: AudioTrack): Boolean {
            positionMs = from * 20L + track.playbackHeadPosition * 1000L / AudioFormat.SAMPLE_RATE
            val playing = track.playState == AudioTrack.PLAYSTATE_PLAYING
            if (paused && playing) track.pause() else if (!paused && !playing) track.play()
            return paused
        }
    }
}
