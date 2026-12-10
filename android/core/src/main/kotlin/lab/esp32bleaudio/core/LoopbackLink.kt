// 記憶體內直連 VirtualDevice 的 DeviceLink。對應 Swift：LoopbackLink.swift。
package lab.esp32bleaudio.core

/**
 * 給 Android 模擬器（沒有藍牙）與單元測試用。模擬 GATT 行為：連線延遲、MTU 截斷、訂閱後才收得到 notify、
 * 裝置關機或超出範圍時斷線並自動重連。VirtualDevice 與 delegate 回呼共用 [scheduler] 的執行緒。
 */
class LoopbackLink(private val scheduler: Scheduler, private val config: Config = Config()) :
    DeviceLink, VirtualDeviceTransport {

    class Config {
        var mtu = 247
        /** 模擬掃描 + 連線 + 探索所需時間。 */
        var connectDelayMs = 300L
        /** 故障注入斷線後多久開始重連。 */
        var faultReconnectDelayMs = 500L
        var device = VirtualDevice.Config()
    }

    override val kind = LinkKind.VIRTUAL
    override var delegate: DeviceLinkDelegate? = null
    override var state: LinkState = LinkState.Idle; private set
    override val mtu: Int get() = if (state == LinkState.Ready || state == LinkState.Discovering) config.mtu else 0
    override val deviceName: String get() = config.device.name
    val device = VirtualDevice(config.device, scheduler).also { it.transport = this }
    /** 模擬走出藍牙範圍（裝置照常錄音，App 斷線）。 */
    var outOfRange = false; private set

    private var connectGeneration = 0
    private var wantConnected = false

    override fun connect() = scheduler.post {
        wantConnected = true
        attemptConnect()
    }

    override fun disconnect() = scheduler.post {
        wantConnected = false
        connectGeneration++
        drop("user", LinkState.Idle)
    }

    override fun sendControl(data: Bytes) = scheduler.post {
        if (state != LinkState.Ready) return@post
        delegate?.onEvent(this, "control_write", if (data.size > 0) "0x%02X".format(data[0]) else "")
        device.handleControl(data)
    }

    /** 模擬走出 / 回到藍牙範圍。任何執行緒都可以呼叫。 */
    fun setOutOfRange(out: Boolean) = scheduler.post {
        if (out == outOfRange) return@post
        outOfRange = out
        if (out) drop("out_of_range", if (wantConnected) LinkState.WaitingReconnect else LinkState.Idle)
        else attemptConnect()
    }

    // 連線模擬

    private fun attemptConnect() {
        if (!wantConnected || (state != LinkState.Idle && state != LinkState.WaitingReconnect)) return
        if (!device.poweredOn || outOfRange) {
            setState(LinkState.WaitingReconnect)
            return
        }
        val gen = ++connectGeneration
        setState(LinkState.Connecting)
        scheduler.postDelayed(config.connectDelayMs) {
            if (gen != connectGeneration || state != LinkState.Connecting) return@postDelayed
            delegate?.onEvent(this, "connected", "virtual")
            setState(LinkState.Discovering)
            delegate?.onEvent(this, "mtu", "${config.mtu}")
            setState(LinkState.Ready)
            delegate?.onEvent(this, "subscribed", "true")
            device.subscriberCountChanged(1)
        }
    }

    private fun drop(reason: String, next: LinkState) {
        connectGeneration++
        val wasConnected = state == LinkState.Ready || state == LinkState.Discovering
        if (device.subscriberCount > 0) device.subscriberCountChanged(0)
        setState(next)
        if (wasConnected) delegate?.onEvent(this, "disconnected", reason)
    }

    // VirtualDeviceTransport（在 scheduler 上被呼叫）

    override fun sendAudio(data: Bytes): Boolean {
        if (state != LinkState.Ready) return true // 沒人訂閱：等同送出即丟
        delegate?.onAudio(this, data.prefix(config.mtu - 3))
        return true
    }

    override fun sendStatus(data: Bytes) {
        if (state != LinkState.Ready) return
        delegate?.onStatus(this, data.prefix(config.mtu - 3))
    }

    override fun sendFile(data: Bytes): Boolean {
        if (state != LinkState.Ready) return true
        delegate?.onFile(this, data.prefix(config.mtu - 3))
        return true
    }

    override val maxNotifyLength: Int get() = config.mtu - 3

    override fun dropConnection(reason: String) {
        drop(reason, if (wantConnected) LinkState.WaitingReconnect else LinkState.Idle)
        scheduler.postDelayed(config.faultReconnectDelayMs) { attemptConnect() }
    }

    override fun devicePowerChanged(on: Boolean) {
        if (on) attemptConnect() else drop("device_off", if (wantConnected) LinkState.WaitingReconnect else LinkState.Idle)
    }

    private fun setState(s: LinkState) {
        if (s == state) return
        state = s
        delegate?.onStateChanged(this, s)
    }
}
