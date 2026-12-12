// 把 :core 的 RxEngine 接到 Android：執行緒切換、虛擬裝置、系統狀態。接收邏輯都在 RxEngine（有測試）。
package lab.esp32bleaudio.rx

import android.app.Activity
import android.app.Application
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import lab.esp32bleaudio.core.AudioSource
import lab.esp32bleaudio.core.EPaperRefresh
import lab.esp32bleaudio.core.ExecutorScheduler
import lab.esp32bleaudio.core.FakeEncoder
import lab.esp32bleaudio.core.LoopbackLink
import lab.esp32bleaudio.core.PcmLoopSource
import lab.esp32bleaudio.core.RecordingFiles
import lab.esp32bleaudio.core.RxEngine
import lab.esp32bleaudio.core.RxSnapshot
import lab.esp32bleaudio.core.ToneSource

enum class VirtualSourceKind(val label: String) { SPEECH("語音範例"), TONE("合成訊號") }

class RxController(private val app: Application) {
    private val scheduler = ExecutorScheduler("device")
    private val main = Handler(Looper.getMainLooper())
    private val prefs = app.getSharedPreferences("erh-yu", Context.MODE_PRIVATE)
    private val logs = File(app.filesDir, "logs")
    private val files = RecordingFiles(File(app.filesDir, "recordings"))

    val panel = VirtualPanelModel()
    val store = RecordingStore(app, files)
    private val speaker = VirtualSpeaker(app)
    private val link = makeVirtualLink()
    /** 連線、錄音、故障注入等操作直接呼叫這裡（任何執行緒都可以）。 */
    val engine = RxEngine(link, scheduler, files, logs)

    // Compose 狀態（只在主執行緒寫）
    var snapshot by mutableStateOf(RxSnapshot()); private set
    /** 最近的事件，新的在前。完整的在 log 檔。 */
    val events = mutableStateListOf<String>()
    private var keepOn by mutableStateOf(prefs.getBoolean(KEEP_ON_KEY, true))
    /** App 在前景時螢幕不自動關閉（前景長時間測試用，跟 iOS 相同）。 */
    var keepScreenOn: Boolean
        get() = keepOn
        set(v) { keepOn = v; prefs.edit().putBoolean(KEEP_ON_KEY, v).apply() }

    init {
        engine.onSnapshot = { s -> main.post { snapshot = s } }
        engine.onRecordingsChanged = { store.reload() }
        engine.onLogLine = ::addEvent
        observeSystem()
    }

    fun shareLog() {
        val f = File(logs, snapshot.logFile)
        if (f.isFile) app.shareFile(f, "text/csv")
    }

    private fun addEvent(line: String) {
        Log.i(TAG, line)
        val time = SimpleDateFormat("HH:mm:ss", Locale.ROOT).format(Date())
        main.post {
            events.add(0, "$time $line")
            if (events.size > MAX_EVENTS) events.removeRange(MAX_EVENTS, events.size)
        }
    }

    // 虛擬裝置

    private fun makeVirtualLink(): LoopbackLink {
        val cfg = LoopbackLink.Config().apply {
            device.makeEncoder = {
                // 模擬器與手機都有 c2.android.opus.encoder；萬一沒有就退回假編碼器（還是能測協定）。
                runCatching { OpusEncoder() }.getOrElse { e ->
                    Log.w(TAG, "Opus 編碼器無法使用，改用假編碼器", e)
                    FakeEncoder()
                }
            }
        }
        val l = LoopbackLink(scheduler, cfg)
        val d = l.device
        val kind = runCatching { VirtualSourceKind.valueOf(prefs.getString(SOURCE_KEY, "")!!) }.getOrDefault(VirtualSourceKind.SPEECH)
        panel.sourceKind = kind
        d.onUIChange = { ui, refresh -> main.post { panel.receive(ui, refresh) } }
        d.onFlash = { f -> main.post { panel.flash(f) } }
        d.onLog = { msg -> addEvent("device $msg") }
        d.onPlayback = { cmd -> main.post { speaker.handle(cmd) } }
        panel.receive(d.ui, EPaperRefresh.FULL)
        panel.onPower = { pressed -> scheduler.post { d.setPowerButton(pressed) } }
        panel.onTouch = { zone -> scheduler.post { d.touch(zone) } }
        panel.onOutOfRange = { out -> l.setOutOfRange(out) }
        panel.onSource = { k ->
            prefs.edit().putString(SOURCE_KEY, k.name).apply()
            scheduler.post { d.setSource(makeSource(k)) }
        }
        speaker.onFinished = { token -> scheduler.post { d.playFinished(token) } }
        scheduler.post { d.setSource(makeSource(kind)) }
        return l
    }

    private fun makeSource(kind: VirtualSourceKind): AudioSource =
        if (kind == VirtualSourceKind.SPEECH) {
            runCatching { app.assets.open("demo-zh.wav").use { PcmLoopSource("語音範例", Wav.readPcm16(it)) } }
                .getOrElse { e -> addEvent("語音範例讀取失敗：${e.message}"); ToneSource() }
        } else ToneSource()

    // 系統狀態（寫進 log，對照收包中斷的原因）

    private fun observeSystem() {
        app.registerActivityLifecycleCallbacks(object : Application.ActivityLifecycleCallbacks {
            override fun onActivityResumed(a: Activity) = engine.updateContext("app_active") { it.copy(appState = "active") }
            override fun onActivityPaused(a: Activity) = engine.updateContext("app_inactive") { it.copy(appState = "inactive") }
            override fun onActivityStopped(a: Activity) = engine.updateContext("app_background") { it.copy(appState = "background") }
            override fun onActivityCreated(a: Activity, b: Bundle?) {}
            override fun onActivityStarted(a: Activity) {}
            override fun onActivitySaveInstanceState(a: Activity, b: Bundle) {}
            override fun onActivityDestroyed(a: Activity) {}
        })
        val keyguard = app.getSystemService(KeyguardManager::class.java)
        app.registerReceiver(object : BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) {
                val locked = keyguard.isDeviceLocked
                engine.updateContext(if (locked) "screen_locked" else "screen_unlocked") { it.copy(protectedDataAvailable = !locked) }
            }
        }, IntentFilter().apply { addAction(Intent.ACTION_SCREEN_OFF); addAction(Intent.ACTION_USER_PRESENT) })
        // 用音訊模式判斷通話，不需要 READ_PHONE_STATE 權限
        app.getSystemService(AudioManager::class.java).addOnModeChangedListener(app.mainExecutor) { mode ->
            val call = when (mode) {
                AudioManager.MODE_RINGTONE -> "incoming"
                AudioManager.MODE_IN_CALL, AudioManager.MODE_IN_COMMUNICATION -> "connected"
                else -> "none"
            }
            engine.updateContext("call_$call") { it.copy(callState = call) }
        }
    }

    private companion object {
        const val TAG = "ErhYu"
        const val SOURCE_KEY = "virtualSource"
        const val KEEP_ON_KEY = "keepScreenOn"
        const val MAX_EVENTS = 200
    }
}
