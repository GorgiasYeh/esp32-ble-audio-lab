// 錄音清單、播放、匯出。對應 iOS RecordingStore.swift。檔案讀寫在 :core 的 RecordingFiles。
package lab.esp32bleaudio.rx

import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.FileProvider
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors
import lab.esp32bleaudio.core.Baf
import lab.esp32bleaudio.core.Bytes
import lab.esp32bleaudio.core.RecordingFiles
import lab.esp32bleaudio.core.RecordingMeta

/** Compose 狀態只在主執行緒寫；讀檔、解碼、匯出在背景執行緒。 */
class RecordingStore(private val context: Context, private val files: RecordingFiles) {
    var items by mutableStateOf<List<RecordingMeta>>(emptyList()); private set
    /** 播放中（含暫停）的錄音。 */
    var playingId by mutableStateOf<String?>(null); private set
    var paused by mutableStateOf(false); private set
    /** 匯出中的錄音。 */
    var exportingId by mutableStateOf<String?>(null); private set
    var error by mutableStateOf<String?>(null)

    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor { Thread(it, "recordings-io") }
    private val player = OpusPlayer(context).also { it.onPausedBySystem = { paused = true } }
    private var loadGeneration = 0

    init { reload() }

    /** 任何執行緒都可以呼叫。 */
    fun reload() = io.execute {
        val list = files.list()
        main.post { items = list }
    }

    fun delete(m: RecordingMeta) {
        if (playingId == m.id) stop()
        io.execute {
            files.delete(m)
            val list = files.list()
            main.post { items = list }
        }
    }

    // 播放

    val positionMs: Long get() = player.positionMs ?: 0

    fun togglePlay(m: RecordingMeta) {
        when {
            playingId != m.id -> play(m, 0)
            paused -> { paused = false; player.resume() }
            else -> { paused = true; player.pause() }
        }
    }

    /** 從第 [fromMs] 毫秒開始播（拖進度條、之後的逐字稿點一句）。 */
    fun play(m: RecordingMeta, fromMs: Long) {
        stop()
        playingId = m.id
        val gen = loadGeneration
        io.execute {
            val r = runCatching { load(m) }
            main.post {
                if (gen != loadGeneration) return@post // 讀檔期間按了停止或換一段
                r.onSuccess { frames ->
                    player.play(frames, fromMs) { e ->
                        stop()
                        e?.let { error = "播放失敗：${it.message}" }
                    }
                }.onFailure { stop(); error = "播放失敗：${it.message}" }
            }
        }
    }

    fun stop() {
        loadGeneration++
        player.stop()
        playingId = null
        paused = false
    }

    private fun load(m: RecordingMeta): List<Bytes> =
        requireNotNull(Baf.decode(Bytes(files.baf(m).readBytes()))) { "錄音檔損壞" }.frames

    // 匯出

    /** 轉成 m4a 放在快取資料夾，再打開系統分享面板。 */
    fun shareM4a(m: RecordingMeta) {
        if (exportingId != null) return
        exportingId = m.id
        io.execute {
            val r = runCatching {
                val dir = File(context.cacheDir, "share").apply { mkdirs() }
                dir.listFiles().orEmpty().filter { it.lastModified() < System.currentTimeMillis() - 3_600_000 }.forEach { it.delete() }
                val name = SimpleDateFormat("yyyyMMdd-HHmm", Locale.ROOT).format(Date(m.startMs))
                File(dir, "錄音-$name-S${m.session}.m4a").also { M4aExport.write(load(m), it) }
            }
            main.post {
                exportingId = null
                r.onSuccess { context.shareFile(it, "audio/mp4") }.onFailure { error = "匯出失敗：${it.message}" }
            }
        }
    }
}

/** 用 FileProvider 把 App 私有資料夾裡的檔案交給系統分享面板（只授權這一個檔、唯讀）。 */
fun Context.shareFile(file: File, mime: String) {
    val uri = FileProvider.getUriForFile(this, "$packageName.files", file)
    val send = Intent(Intent.ACTION_SEND).setType(mime).putExtra(Intent.EXTRA_STREAM, uri)
        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    send.clipData = android.content.ClipData.newRawUri(file.name, uri) // 分享面板的預覽也要讀得到
    startActivity(Intent.createChooser(send, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
}
