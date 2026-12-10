// App 端的狀態與連線。A2：只有虛擬裝置（LoopbackLink），收包統計，從 App 下指令。對應 iOS RxController.swift 的一部分。
package lab.esp32bleaudio.rx

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.util.TimeZone
import lab.esp32bleaudio.core.AudioSource
import lab.esp32bleaudio.core.Bytes
import lab.esp32bleaudio.core.Command
import lab.esp32bleaudio.core.DeviceLink
import lab.esp32bleaudio.core.DeviceLinkDelegate
import lab.esp32bleaudio.core.DeviceMessage
import lab.esp32bleaudio.core.ExecutorScheduler
import lab.esp32bleaudio.core.FakeEncoder
import lab.esp32bleaudio.core.LinkState
import lab.esp32bleaudio.core.LoopbackLink
import lab.esp32bleaudio.core.PcmLoopSource
import lab.esp32bleaudio.core.StatsTracker
import lab.esp32bleaudio.core.StatusSnapshot
import lab.esp32bleaudio.core.StreamPacket
import lab.esp32bleaudio.core.ToneSource
import lab.esp32bleaudio.core.VirtualDevice

enum class VirtualSourceKind(val label: String) { SPEECH("語音範例"), TONE("合成訊號") }

/** 收包統計的快照（給 Compose 顯示；StatsTracker 本身只在 scheduler 執行緒上動）。 */
data class StatsView(val session: Long?, val packets: Long, val frames: Long, val lost: Long, val kbytes: Long)

class RxController(private val context: Context) : DeviceLinkDelegate {
    private val scheduler = ExecutorScheduler("device")
    private val main = Handler(Looper.getMainLooper())
    private val prefs = context.getSharedPreferences("erh-yu", Context.MODE_PRIVATE)
    val panel = VirtualPanelModel()
    private val speaker = VirtualSpeaker()

    // Compose 狀態（只在主執行緒寫）
    var linkState by mutableStateOf<LinkState>(LinkState.Idle); private set
    var mtu by mutableStateOf(0); private set
    var deviceStatus by mutableStateOf<StatusSnapshot?>(null); private set
    var stats by mutableStateOf(StatsView(null, 0, 0, 0, 0)); private set
    val log = mutableStateListOf<String>()

    private val link: LoopbackLink
    private val device: VirtualDevice
    private var tracker = StatsTracker()
    private var reqId = 0

    init {
        val cfg = LoopbackLink.Config().apply {
            device.makeEncoder = {
                // 模擬器與手機都有 c2.android.opus.encoder；萬一沒有就退回假編碼器（還是能測協定）。
                runCatching { OpusEncoder() }.getOrElse { e ->
                    Log.w(TAG, "Opus 編碼器無法使用，改用假編碼器", e)
                    FakeEncoder()
                }
            }
        }
        link = LoopbackLink(scheduler, cfg)
        device = link.device
        link.delegate = this
        val kind = runCatching { VirtualSourceKind.valueOf(prefs.getString(SOURCE_KEY, "")!!) }.getOrDefault(VirtualSourceKind.SPEECH)
        panel.sourceKind = kind
        scheduler.post { device.setSource(makeSource(kind)) }

        device.onUIChange = { ui, refresh -> main.post { panel.receive(ui, refresh) } }
        device.onFlash = { f -> main.post { panel.flash(f) } }
        device.onLog = { msg -> addLog("裝置：$msg") }
        device.onPlayback = { cmd -> main.post { speaker.handle(cmd) } }
        val ui = scheduler.sync { device.ui }
        panel.receive(ui, lab.esp32bleaudio.core.EPaperRefresh.FULL)
        panel.onPower = { pressed -> scheduler.post { device.setPowerButton(pressed) } }
        panel.onTouch = { zone -> scheduler.post { device.touch(zone) } }
        panel.onOutOfRange = { out -> link.setOutOfRange(out) }
        panel.onSource = { k ->
            prefs.edit().putString(SOURCE_KEY, k.name).apply()
            scheduler.post { device.setSource(makeSource(k)) }
        }
        speaker.onFinished = { token -> scheduler.post { device.playFinished(token) } }
    }

    private fun makeSource(kind: VirtualSourceKind): AudioSource =
        if (kind == VirtualSourceKind.SPEECH) {
            runCatching { context.assets.open("demo-zh.wav").use { PcmLoopSource("語音範例", Wav.readPcm16(it)) } }
                .getOrElse { e -> addLog("語音範例讀取失敗：${e.message}"); ToneSource() }
        } else ToneSource()

    // 使用者操作

    fun connect() = link.connect()
    fun disconnect() = link.disconnect()
    fun startRecording() = send(Command.StartRecording)
    fun stopRecording() = send(Command.StopRecording)
    fun addMarker() = send(Command.AddMarker)

    private fun send(c: Command) = scheduler.post {
        reqId = (reqId + 1) and 0xFF
        link.sendControl(c.encode(reqId))
    }

    // DeviceLinkDelegate（scheduler 執行緒）

    override fun onStateChanged(link: DeviceLink, state: LinkState) {
        val m = link.mtu
        main.post { linkState = state; mtu = m }
        if (state == LinkState.Ready) {
            send(Command.GetInfo)
            val now = System.currentTimeMillis()
            send(Command.SetTime(now / 1000, TimeZone.getDefault().getOffset(now) / 60_000))
        }
    }

    override fun onAudio(link: DeviceLink, data: Bytes) {
        val p = StreamPacket.decode(data) ?: return addLog("Audio 解不開（${data.size} bytes）")
        if (p.session != tracker.session && tracker.session != null && p.flags and lab.esp32bleaudio.core.ProtocolV2.StreamFlags.SESSION_START != 0) {
            tracker = StatsTracker()
        }
        tracker.record(p, data.size)
        val s = StatsView(tracker.session, tracker.received, tracker.receivedFrames, tracker.lost, tracker.bytes / 1024)
        main.post { stats = s }
    }

    override fun onStatus(link: DeviceLink, data: Bytes) {
        when (val m = DeviceMessage.decode(data)) {
            is DeviceMessage.Status -> main.post { deviceStatus = m.status }
            is DeviceMessage.Response -> addLog("回應 req=${m.reqId} ${m.result}")
            null -> addLog("Status 解不開")
            else -> addLog(m.toString())
        }
    }

    override fun onEvent(link: DeviceLink, event: String, detail: String) = addLog("$event $detail")

    private fun addLog(s: String) {
        Log.i(TAG, s)
        main.post {
            log.add(0, s)
            if (log.size > 200) log.removeRange(200, log.size)
        }
    }

    companion object {
        private const val TAG = "ErhYu"
        private const val SOURCE_KEY = "virtualSource"
    }
}
