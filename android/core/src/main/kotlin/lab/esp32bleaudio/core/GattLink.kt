// BLE 版 DeviceLink 的連線流程。平台的 GATT 動作藏在 GattClient 後面，順序、配對、重連都能用虛擬時間測（ADR 0021 A4）。
package lab.esp32bleaudio.core

import java.util.UUID

/**
 * 一台裝置的 GATT 動作。Android 實作包 `BluetoothGatt`；結果呼叫 [GattLink] 的 `onXxx`。
 * 回傳 false = 系統沒有收下這個請求（例如上一個還沒完成），GattLink 會稍後重試。
 * 所有方法都在 scheduler 執行緒上呼叫。
 */
interface GattClient {
    val name: String
    val bonded: Boolean
    /** [auto] = 不會逾時的背景連線（裝置回到範圍時系統自動連上）；false = 立刻連、約 30 秒逾時。 */
    fun connect(auto: Boolean): Boolean
    /** 斷線並釋放。之後不能再有這次連線的回呼。 */
    fun close()
    fun createBond(): Boolean
    fun requestMtu(mtu: Int): Boolean
    fun discoverServices(): Boolean
    fun read(characteristic: UUID): Boolean
    fun subscribe(characteristic: UUID): Boolean
    /** Write With Response。 */
    fun write(characteristic: UUID, data: Bytes): Boolean
}

/**
 * 連線 → 配對（第一次）→ MTU → 探索 → 讀 Status → 訂閱 Status / File / Audio → Ready；斷線自動重連。
 *
 * - Android 一次只能有一個 GATT 請求，第二個會被直接丟掉，所以全部排隊。
 * - 先讀 Status 再訂閱：Status 要求加密，已配對的手機會在這一步完成加密。裝置會踢掉 10 秒內沒加密的連線（ADR 0012）。
 */
class GattLink(private val scheduler: Scheduler) : DeviceLink {
    override val kind = LinkKind.BLE
    override var delegate: DeviceLinkDelegate? = null
    override var state: LinkState = LinkState.Idle; private set
    @Volatile override var mtu: Int = 0; private set
    override val deviceName: String get() = client?.name ?: ""

    private var client: GattClient? = null
    private var wantConnected = false
    private var unavailable: String? = null

    private var connected = false
    private var bonding = false
    private var opened = false
    private var lastAuto = false
    /** 連續幾次在就緒前就斷線。 */
    private var earlyDrops = 0
    /** 換連線時加一，舊的延遲工作就不再執行。 */
    private var generation = 0

    private sealed interface Op {
        data object Mtu : Op
        data object Discover : Op
        data class Read(val ch: UUID) : Op
        data class Subscribe(val ch: UUID) : Op
        data class Write(val ch: UUID, val data: Bytes) : Op
    }
    private val queue = ArrayDeque<Op>()
    private var current: Op? = null
    private var watchdog: Cancellable? = null

    // 使用者 / App

    /** 換成另一台裝置（null = 沒有設定裝置）。 */
    fun setTarget(c: GattClient?) = scheduler.post {
        drop()
        client = c
        earlyDrops = 0
        emit("target", c?.name ?: "none")
        if (c == null) setState(unavailable?.let { LinkState.Unavailable(it) } ?: LinkState.Idle)
        else if (wantConnected) open(auto = false)
        else setState(LinkState.Idle)
    }

    /** 藍牙關閉、沒有權限等：null = 可以用。 */
    fun setUnavailable(why: String?) = scheduler.post {
        if (why == unavailable) return@post
        unavailable = why
        emit("bt_state", why ?: "on")
        if (why != null) {
            lost("bluetooth")
            setState(LinkState.Unavailable(why))
        } else {
            setState(LinkState.Idle)
            if (wantConnected) open(auto = false)
        }
    }

    override fun connect() = scheduler.post {
        wantConnected = true
        earlyDrops = 0
        if (!opened) open(auto = false)
    }

    override fun disconnect() = scheduler.post {
        wantConnected = false
        lost("user")
        setState(unavailable?.let { LinkState.Unavailable(it) } ?: LinkState.Idle)
    }

    override fun sendControl(data: Bytes) = scheduler.post {
        if (state != LinkState.Ready) return@post
        emit("control_write", "0x%02X".format(if (data.size > 0) data[0] else 0))
        enqueue(Op.Write(ProtocolV2.CONTROL_UUID, data))
    }

    // 連線

    private fun open(auto: Boolean) {
        val c = client ?: return
        if (unavailable != null || opened) return
        opened = true
        lastAuto = auto
        setState(if (auto || state == LinkState.WaitingReconnect) LinkState.WaitingReconnect else LinkState.Connecting)
        if (!c.connect(auto)) {
            emit("connect_failed", "connectGatt")
            c.close()
            opened = false
            reopen(auto = auto, delayMs = 2000)
        }
    }

    private fun reopen(auto: Boolean, delayMs: Long) {
        if (!wantConnected || unavailable != null) return
        setState(LinkState.WaitingReconnect)
        val gen = generation
        scheduler.postDelayed(delayMs) { if (gen == generation && wantConnected) open(auto) }
    }

    /** 放掉目前的連線與所有排隊中的工作。 */
    private fun drop() {
        generation++
        watchdog?.cancel()
        queue.clear()
        current = null
        connected = false
        bonding = false
        mtu = 0
        if (opened) client?.close()
        opened = false
    }

    private fun lost(reason: String) {
        val was = connected
        drop()
        if (was) emit("disconnected", reason)
    }

    /** 重連也沒用的狀況（配對被拒、配對資料不一致）：停下來讓使用者處理。 */
    private fun giveUp(event: String, detail: String) {
        wantConnected = false
        lost(event)
        emit(event, detail)
        setState(LinkState.Idle)
    }

    fun onConnected() = scheduler.post {
        if (!opened || connected) return@post
        connected = true
        setState(LinkState.Discovering)
        emit("connected")
        val c = client ?: return@post
        if (c.bonded) setUp(first = true)
        else {
            bonding = true
            emit("pairing")
            val gen = generation
            // 使用者要在兩邊比對數字；SMP 本身 30 秒逾時，這裡只是最後防線
            scheduler.postDelayed(60_000) { if (gen == generation && bonding) giveUp("pairing_failed", "timeout") }
            if (!c.createBond()) giveUp("pairing_failed", "createBond")
        }
    }

    fun onDisconnected(status: Int) = scheduler.post {
        if (!opened) return@post
        if (bonding) return@post giveUp("pairing_failed", "disconnected status=$status")
        val was = connected
        val ready = state == LinkState.Ready
        drop()
        emit(if (was) "disconnected" else "connect_failed", "status=$status")
        if (was && !ready) {
            // 配對資料只剩手機這邊有時，裝置會一直把我們踢掉；有些手機不會明講
            if (++earlyDrops == 3) emit("pairing_suspect", "status=$status")
        }
        // 剛斷線：先直接連一次（快）；連不上就改用不會逾時的背景連線（省電）。
        if (was) reopen(auto = false, delayMs = minOf(500L shl minOf(earlyDrops, 5), 10_000L))
        else reopen(auto = true, delayMs = if (lastAuto) 2000 else 200)
    }

    /** 系統的配對狀態改變。 */
    fun onBond(bonded: Boolean) = scheduler.post {
        when {
            bonded && bonding -> {
                bonding = false
                emit("paired")
                setUp(first = true)
            }
            !bonded && bonding -> giveUp("pairing_failed", "rejected")
            !bonded && client != null && wantConnected && opened -> giveUp("pairing_lost", "bond removed")
        }
    }

    /** 裝置那邊沒有我們的配對資料（Android 16 的 ACTION_KEY_MISSING）。 */
    fun onKeyMissing() = scheduler.post { if (opened && !bonding) giveUp("pairing_lost", "key missing") }

    private fun setUp(first: Boolean) {
        queue.clear()
        current = null
        watchdog?.cancel()
        if (first) queue += Op.Mtu
        queue += Op.Discover
        next()
    }

    // GATT 請求佇列

    private fun enqueue(op: Op) {
        queue += op
        next()
    }

    private fun next() {
        if (current != null || !connected) return
        val op = queue.removeFirstOrNull() ?: return
        current = op
        start(op, triesLeft = 25)
    }

    private fun start(op: Op, triesLeft: Int) {
        val c = client ?: return
        val accepted = when (op) {
            Op.Mtu -> c.requestMtu(517)
            Op.Discover -> c.discoverServices()
            is Op.Read -> c.read(op.ch)
            is Op.Subscribe -> c.subscribe(op.ch)
            is Op.Write -> c.write(op.ch, op.data)
        }
        val gen = generation
        if (accepted) {
            // ATT 交易 30 秒逾時；超過還沒回覆代表這條連線壞了
            watchdog = scheduler.postDelayed(35_000) { if (gen == generation && current === op) restart("op_timeout", "$op") }
        } else if (triesLeft > 0) {
            scheduler.postDelayed(200) { if (gen == generation && current === op) start(op, triesLeft - 1) }
        } else restart("op_rejected", "$op")
    }

    private fun restart(event: String, detail: String) {
        emit(event, detail)
        lost(event)
        reopen(auto = false, delayMs = 500)
    }

    /** 目前的請求完成；不是在等的那個（例如重新探索前送出的）就忽略。 */
    private inline fun finish(match: (Op) -> Boolean, then: () -> Unit) {
        val op = current ?: return
        if (!match(op)) return
        watchdog?.cancel()
        current = null
        then()
        next()
    }

    fun onMtu(value: Int, ok: Boolean) = scheduler.post {
        if (!connected) return@post
        if (ok) { mtu = value; emit("mtu", "$value") }
        finish({ it == Op.Mtu }) {}
    }

    /** [found]：我們的 service 與四個 characteristic 都在。 */
    fun onServices(found: Boolean) = scheduler.post {
        finish({ it == Op.Discover }) {
            if (found) {
                queue += Op.Read(ProtocolV2.STATUS_UUID)
                queue += Op.Subscribe(ProtocolV2.STATUS_UUID)
                queue += Op.Subscribe(ProtocolV2.FILE_UUID)
                queue += Op.Subscribe(ProtocolV2.AUDIO_UUID)
            } else {
                // mac-sim 關機時會移除 service；等 Service Changed，或每 3 秒再找一次
                emit("service_missing")
                val gen = generation
                scheduler.postDelayed(3000) { if (gen == generation && connected && current == null && queue.isEmpty() && state != LinkState.Ready) setUp(first = false) }
            }
        }
    }

    /** 裝置改了 GATT service（mac-sim 關機 / 故障斷線）：舊的 characteristic 失效，重新探索。 */
    fun onServiceChanged() = scheduler.post {
        if (!connected || bonding) return@post
        emit("service_invalidated")
        setState(LinkState.Discovering)
        setUp(first = false)
    }

    fun onRead(ch: UUID, data: Bytes, ok: Boolean, authError: Boolean) = scheduler.post {
        finish({ it is Op.Read && it.ch == ch }) {
            if (ok) delegate?.onStatus(this, data)
            else if (authError) return@post giveUp("pairing_lost", "read: insufficient authentication")
            else return@post restart("read_failed", "$ch")
        }
    }

    fun onSubscribed(ch: UUID, ok: Boolean, authError: Boolean) = scheduler.post {
        finish({ it is Op.Subscribe && it.ch == ch }) {
            if (!ok) {
                return@post if (authError) giveUp("pairing_lost", "subscribe: insufficient authentication")
                else restart("subscribe_failed", "$ch")
            }
            if (ch == ProtocolV2.AUDIO_UUID) {
                earlyDrops = 0
                emit("subscribed", "true")
                setState(LinkState.Ready)
            }
        }
    }

    fun onWritten(ch: UUID, status: Int) = scheduler.post {
        finish({ it is Op.Write && it.ch == ch }) { if (status != 0) emit("control_write_failed", "status=$status") }
    }

    fun onNotify(ch: UUID, data: Bytes) = scheduler.post {
        if (!connected) return@post
        when (ch) {
            ProtocolV2.AUDIO_UUID -> delegate?.onAudio(this, data)
            ProtocolV2.STATUS_UUID -> delegate?.onStatus(this, data)
            ProtocolV2.FILE_UUID -> delegate?.onFile(this, data)
        }
    }

    private fun setState(s: LinkState) {
        if (s == state) return
        state = s
        delegate?.onStateChanged(this, s)
    }

    private fun emit(event: String, detail: String = "") { delegate?.onEvent(this, event, detail) }
}
