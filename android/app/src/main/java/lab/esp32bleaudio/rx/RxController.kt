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
import android.os.Build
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
import lab.esp32bleaudio.core.GattLink
import lab.esp32bleaudio.core.LinkKind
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
    val notes = NotesStore(app, files)
    private val speaker = VirtualSpeaker(app)
    private val virtualLink by lazy { makeVirtualLink() }
    private val bleLink = GattLink(scheduler)
    /** 首次設定 / 移除裝置（主執行緒）。 */
    val setup = DeviceSetup(app)
    val bluetooth = BluetoothMonitor(app, bleLink) { setup.target?.address }
    /** 解除配對後的提示。 */
    var setupNote by mutableStateOf<String?>(null); private set
    /** 連線、錄音、故障注入等操作直接呼叫這裡（任何執行緒都可以）。 */
    val engine = RxEngine(if (initialKind() == LinkKind.BLE) bleLink else virtualLink, scheduler, files, logs)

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
        engine.onSnapshot = { s -> main.post { snapshot = s; RxService.update(app, s) } }
        engine.onRecordingsChanged = { store.reload() }
        engine.onRecordingSaved = notes::autoTranscribe
        engine.onLogLine = ::addEvent
        observeSystem()
        setup.onChange = ::applyTarget
        applyTarget(setup.target)
        engine.connect()
    }

    private fun applyTarget(t: DeviceSetup.Target?) {
        bleLink.setTarget(t?.let { AndroidGatt(app, setup.device(it), it.name, bleLink, scheduler) })
        if (t != null) {
            setupNote = null
            engine.clearPairingErrors()
            if (snapshot.linkKind == LinkKind.BLE) engine.connect()
        }
    }

    /** 模擬器沒有真的藍牙裝置可以連，預設用虛擬裝置；手機預設 BLE。 */
    private fun initialKind(): LinkKind = prefs.getString(LINK_KEY, null)?.let { runCatching { LinkKind.valueOf(it) }.getOrNull() }
        ?: if (Build.HARDWARE == "ranchu" || Build.HARDWARE == "goldfish") LinkKind.VIRTUAL else LinkKind.BLE

    fun switchLink(kind: LinkKind) {
        prefs.edit().putString(LINK_KEY, kind.name).apply()
        engine.switchLink(if (kind == LinkKind.BLE) bleLink else virtualLink)
    }

    /** 解除配對：裝置刪掉這支手機 → 斷線 → 清手機這邊。 */
    fun unpair() = engine.unpair { main.post(::removeDevice) }

    /** 只清手機這邊（兩邊配對資料不一致時用）。 */
    fun resetSetup() {
        engine.disconnect()
        engine.clearPairingErrors()
        removeDevice()
    }

    private fun removeDevice() {
        setupNote = if (setup.remove()) null else "還要到手機「設定 > 已連線的裝置」忘記這台裝置，才能重新配對。"
    }

    fun shareSelfTest() = snapshot.selfTestReport?.let { app.shareFile(it, "text/markdown") }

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
            override fun onActivityResumed(a: Activity) {
                bluetooth.refresh() // 使用者可能剛在設定裡改了權限
                notes.onForeground()
                engine.updateContext("app_active") { it.copy(appState = "active") }
            }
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
        const val LINK_KEY = "linkKind"
        const val SOURCE_KEY = "virtualSource"
        const val KEEP_ON_KEY = "keepScreenOn"
        const val MAX_EVENTS = 200
    }
}
