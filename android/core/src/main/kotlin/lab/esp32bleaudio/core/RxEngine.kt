// App 端邏輯（協定 v0.2）。對應 iOS RxController.swift 裡跟畫面無關的部分；放在 :core 才能用虛擬時間做端到端測試。
package lab.esp32bleaudio.core

import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import kotlin.concurrent.thread

/** 畫面顯示用的快照（不可變，可以直接丟到主執行緒）。 */
data class RxSnapshot(
    val linkKind: LinkKind = LinkKind.VIRTUAL,
    val link: LinkState = LinkState.Idle,
    val deviceName: String = "",
    val mtu: Int = 0,
    val disconnects: Int = 0,
    // 裝置（以裝置為準，ADR 0003）
    val device: StatusSnapshot? = null,
    val deviceInfo: DeviceInfo? = null,
    val lastError: String? = null,
    val lastWarning: String? = null,
    /** 裝置那邊沒有這支手機的配對資料了（裝置被重置）：要移除後重新設定。 */
    val pairingLost: Boolean = false,
    /** 配對被拒絕、取消或逾時。 */
    val pairingFailed: Boolean = false,
    val unpairing: Boolean = false,
    // 協定自我測試
    val selfTestRunning: Boolean = false,
    val selfTestSummary: String? = null,
    val selfTestChecks: List<ProtocolSelfTest.Check> = emptyList(),
    /** 報告檔（Markdown），可以分享。 */
    val selfTestReport: File? = null,
    /** 本次接收（即時串流存檔中）。 */
    val liveFile: RecordingMeta? = null,
    // 檔案同步
    val sync: FileSyncClient.Progress = FileSyncClient.Progress(FileSyncClient.Phase.Idle, 0, 0),
    val syncCompleted: Int = 0,
    val syncResumed: Int = 0,
    val syncRereads: Int = 0,
    val syncCrcFailures: Int = 0,
    val syncLast: String? = null,
    // 補傳
    val resendRequests: Int = 0,
    val resendInFlight: LongRange? = null,
    val fault: VirtualDevice.Fault = VirtualDevice.Fault(),
    // 統計
    val received: Long = 0,
    val receivedFrames: Long = 0,
    val lost: Long = 0,
    val duplicates: Long = 0,
    val outOfOrder: Long = 0,
    val recovered: Long = 0,
    val maxGap: Long = 0,
    val segments: Long = 0,
    val lastSeq: Long? = null,
    val kBps1s: Double = 0.0,
    val kBpsAvg: Double = 0.0,
    val context: LogContext = LogContext(),
    val logFile: String = "",
) {
    val ready: Boolean get() = link == LinkState.Ready
    val recording: Boolean get() = device?.state == StatusSnapshot.State.RECORDING
    val faultSupported: Boolean get() = (deviceInfo?.capabilities ?: 0) and ProtocolV2.Capabilities.FAULT_INJECTION != 0
}

/**
 * 透過 [DeviceLink] 送指令、收狀態與事件、把即時串流存成 `.baf`、補傳缺口、同步裝置上的檔案、統計並寫 log。
 * 不知道底下是哪種傳輸。狀態只在 [scheduler] 的執行緒上讀寫；公開方法任何執行緒都可以呼叫。
 */
class RxEngine(
    initialLink: DeviceLink,
    private val scheduler: Scheduler,
    private val files: RecordingFiles,
    private val logDirectory: File,
) : DeviceLinkDelegate {
    /** 在 scheduler 執行緒上呼叫。 */
    var onSnapshot: ((RxSnapshot) -> Unit)? = null
    /** 錄音清單有變（即時那段結束、或同步完一段）。 */
    var onRecordingsChanged: (() -> Unit)? = null
    /** 一段錄音存好了（即時那段結束、或同步回完整檔）：可以轉文字。 */
    var onRecordingSaved: ((RecordingMeta) -> Unit)? = null
    /** 給畫面與 logcat 的一行事件。 */
    var onLogLine: ((String) -> Unit)? = null

    var snapshot = RxSnapshot(); private set

    private var link: DeviceLink = initialLink

    private val recorder = LiveRecorder(files, scheduler)
    /** 收到一半的檔案放在 incoming/，可續傳。 */
    private val sync = FileSyncClient(File(files.directory, "incoming"), scheduler::nowMs)
    private val resend = ResendClient(scheduler::nowMs)
    private var stats = StatsTracker()
    private var logger = StatsLogger(logDirectory, scheduler)
    private var context = LogContext()

    private var device: StatusSnapshot? = null
    private var deviceInfo: DeviceInfo? = null
    private var lastError: String? = null
    private var lastWarning: String? = null
    private var syncProgress = FileSyncClient.Progress(FileSyncClient.Phase.Idle, 0, 0)
    private var syncLast: String? = null
    private var fault = VirtualDevice.Fault()
    private var disconnects = 0
    private var lastAutoSyncMs: Long? = null

    private var pairingLost = false
    private var pairingFailed = false
    private var unpairDone: ((String) -> Unit)? = null

    private var selfTest: ProtocolSelfTest? = null
    private var selfTestChecks: List<ProtocolSelfTest.Check> = emptyList()
    private var selfTestSummary: String? = null
    private var selfTestReport: File? = null

    private var nextReqId = 1
    private class Pending(val op: Opcode, val sentMs: Long)
    private val pending = HashMap<Int, Pending>()

    private var windowBytes = 0L
    private var windowStartMs = scheduler.nowMs()
    private var statsStartMs = scheduler.nowMs()
    private var kBps1s = 0.0

    init {
        recorder.deviceName = { link.deviceName }
        recorder.onFinish = { onRecordingsChanged?.invoke(); if (it.frames > 0) onRecordingSaved?.invoke(it) }
        recorder.onError = { lastError = "存檔失敗：${it.message}"; logEvent("save_failed", "$it") }
        resend.send = ::send
        resend.onLog = { logEvent("resend", it) }
        sync.send = ::send
        sync.onLog = { syncLast = it; logEvent("sync", it) }
        sync.onProgress = { p ->
            // 讀檔時每個分塊都會回報；只在百分比或階段改變時更新畫面。
            val changed = key(p) != key(syncProgress)
            syncProgress = p
            if (changed) publish()
        }
        sync.onPulled = { pulled ->
            runCatching { files.merge(pulled, link.deviceName, scheduler.wallMs()) }
                .onSuccess {
                    logEvent("sync_saved", "${it.fileName} frames=${it.frames} markers=${it.markers.size} crc=%08X".format(it.crc32))
                    onRecordingsChanged?.invoke()
                    onRecordingSaved?.invoke(it)
                }
                .onFailure { logEvent("sync_save_failed", "$it") }
                .isSuccess
        }
        link.delegate = this
        scheduler.repeat(1000) { tick() }
        scheduler.post { logEvent("app_start", "link=${link.kind}"); publish() }
    }

    // 使用者操作

    fun connect() = scheduler.post { pairingFailed = false; publish(); link.connect() }
    fun disconnect() = scheduler.post { link.disconnect() }

    /** 換裝置來源（虛擬裝置 ↔ BLE）並連線。 */
    fun switchLink(new: DeviceLink) = scheduler.post {
        if (new === link) return@post
        val old = link
        old.disconnect() // delegate 先留著：斷線事件要收尾（存檔、停同步）
        scheduler.post {
            old.delegate = null
            link = new
            new.delegate = this
            device = null
            deviceInfo = null
            lastError = null
            lastWarning = null
            pairingLost = false
            pairingFailed = false
            logEvent("link_switch", "${new.kind}")
            publish()
            new.connect()
        }
    }

    /**
     * 解除配對（ADR 0012）：請裝置刪掉這支手機的綁定，斷線後呼叫 [done]（在 scheduler 執行緒上）讓 App 清手機這邊。
     * 裝置沒連上也照樣完成；裝置那邊之後用「重置」清。
     */
    fun unpair(done: () -> Unit) = scheduler.post {
        if (unpairDone != null) return@post
        unpairDone = { reason ->
            unpairDone = null // 回應與逾時都會走到這裡：只做一次
            logEvent("unpair_done", reason)
            link.disconnect()
            device = null
            deviceInfo = null
            publish()
            done()
        }
        if (link.state != LinkState.Ready) return@post unpairDone!!("offline")
        send(Command.Unpair)
        publish()
        // 裝置刪綁定後會斷線，回應可能來不及送到
        val mine = unpairDone
        scheduler.postDelayed(2000) { if (unpairDone === mine) mine?.invoke("timeout") }
    }

    /** 重新設定前清掉配對錯誤提示。 */
    fun clearPairingErrors() = scheduler.post { pairingLost = false; pairingFailed = false; publish() }

    /** 協定自我測試：裝置要在待機、沒有在同步。會錄約 3 秒的測試段，驗完只刪除那一段。 */
    fun runSelfTest() = scheduler.post {
        if (selfTest != null) return@post
        val blocked = when {
            link.state != LinkState.Ready -> "未連線"
            device?.state == StatusSnapshot.State.RECORDING -> "裝置錄音中，請先停止"
            sync.phase != FileSyncClient.Phase.Idle -> "正在同步，等同步完成再測"
            else -> null
        }
        if (blocked != null) {
            selfTestSummary = "無法開始：$blocked"
            return@post publish()
        }
        val l = link
        val t = ProtocolSelfTest(send = l::sendControl, mtu = { l.mtu })
        t.deviceName = l.deviceName
        t.onCheck = { c ->
            scheduler.post {
                selfTestChecks += c
                logEvent("selftest", "${c.id} ${c.outcome} ${c.title}：${c.detail}")
                publish()
            }
        }
        selfTest = t
        selfTestChecks = emptyList()
        selfTestSummary = null
        selfTestReport = null
        resend.linkDown()
        logEvent("selftest_start", "link=${l.kind}")
        publish()
        thread(name = "selftest") {
            val r = runCatching { t.run() }
            scheduler.post { finishSelfTest(r) }
        }
    }

    private fun finishSelfTest(result: kotlin.Result<ProtocolSelfTest.Report>) {
        selfTest = null
        result.onFailure { selfTestSummary = "測試中斷：$it" }.onSuccess { r ->
            selfTestSummary = if (r.allPassed) "全數通過（${r.passed} 項）" else "通過 ${r.passed}、失敗 ${r.failed}、略過 ${r.skipped}"
            runCatching {
                val name = SimpleDateFormat("yyyyMMdd-HHmmss", Locale.ROOT).format(Date(r.startedAtMs))
                val dir = File(logDirectory, "selftest").apply { mkdirs() }
                selfTestReport = File(dir, "selftest-$name.md").apply { writeText(r.markdown) }
            }.onFailure { logEvent("selftest_save_failed", "$it") }
        }
        logEvent("selftest_done", selfTestSummary ?: "")
        // 測試期間沒處理的狀態：重新讀一次，讓畫面與自動同步回到正軌
        if (link.state == LinkState.Ready) send(Command.GetStatus)
        publish()
    }

    fun startRecording() = send(Command.StartRecording)
    fun stopRecording() = send(Command.StopRecording)
    fun addMarker() = send(Command.AddMarker)
    fun syncNow() = scheduler.post { startSync("manual") }

    /** 故障注入（只有虛擬裝置支援）。裝置記住設定；重連後仍有效。 */
    fun setFault(f: VirtualDevice.Fault) {
        scheduler.post { fault = f; publish() }
        send(Command.SetFault(f.dropPermille, f.disconnectAfterMs, f.throttlePercent))
    }

    fun resetStats() = scheduler.post {
        stats = StatsTracker()
        statsStartMs = scheduler.nowMs()
        windowBytes = 0
        disconnects = 0
        logEvent("reset_stats")
        publish()
    }

    fun newLogFile() = scheduler.post {
        logger.close()
        logger = StatsLogger(logDirectory, scheduler)
        logEvent("new_log", "link=${link.kind}")
        publish()
    }

    /** 系統狀態改變（前景 / 背景、鎖定、通話）：寫一筆 log。 */
    fun updateContext(event: String, edit: (LogContext) -> LogContext) = scheduler.post {
        val new = edit(context)
        if (new != context) {
            context = new
            logEvent(event)
            publish()
        }
    }

    // Control

    private fun send(c: Command) = scheduler.post {
        if (link.state != LinkState.Ready) {
            lastError = "未連線，無法送出指令"
            return@post publish()
        }
        val req = nextReqId
        nextReqId = (nextReqId + 1) and 0xFF
        pending[req] = Pending(c.opcode, scheduler.nowMs())
        lastError = null
        logEvent("cmd", "$c req=$req")
        link.sendControl(c.encode(req))
    }

    /** 連上後：確認協定版本 → 對時 → 讀狀態（ble-gatt.md「App 連線後」）。 */
    private fun handshake() {
        pending.clear()
        send(Command.GetInfo)
        val now = scheduler.wallMs()
        send(Command.SetTime(now / 1000, TimeZone.getDefault().getOffset(now) / 60_000))
        send(Command.GetStatus)
    }

    private fun handleMessage(m: DeviceMessage) {
        when (m) {
            is DeviceMessage.Status -> applyStatus(m.status)
            is DeviceMessage.Response -> handleResponse(m)
            is DeviceMessage.SessionStarted -> {
                logEvent("session_started", "session=${m.session} source=${m.source}")
                recorder.sessionStarted(m.session, m.startUnix)
            }
            is DeviceMessage.SessionStopped -> {
                logEvent("session_stopped", "session=${m.session} frames=${m.frames} reason=${m.reason} source=${m.source}")
                recorder.sessionStopped(m.session, m.frames)
                startSync("session_stopped")
            }
            is DeviceMessage.Marker -> {
                logEvent("marker", "session=${m.session} frame=${m.frame} #${m.index} source=${m.source}")
                recorder.marker(m.session, m.frame)
            }
            is DeviceMessage.WarningMessage -> {
                lastWarning = m.warning.label
                logEvent("warning", "${m.warning}")
            }
        }
        publish()
    }

    private fun handleResponse(r: DeviceMessage.Response) {
        pending.remove(r.reqId)
        val op = r.opcode
        logEvent("response", "${op ?: "0x%02X".format(r.rawOpcode)} req=${r.reqId} result=${r.result}")
        when (op) {
            // 錯誤由同步 / 補傳流程自己處理（重試、略過），不顯示成指令失敗
            Opcode.LIST_FILES, Opcode.READ_FILE, Opcode.DELETE_FILE, Opcode.GET_MARKERS -> return sync.handleResponse(r)
            Opcode.RESEND -> return resend.handleResponse(r)
            else -> {}
        }
        if (op == Opcode.UNPAIR && r.result == Result.OK) unpairDone?.invoke("ok")
        if (r.result != Result.OK) lastError = "${op?.label ?: "未知指令"}失敗：${r.result.label}"
        when (val b = r.body) {
            is DeviceMessage.Body.Info -> {
                deviceInfo = b.info
                if (b.info.protoMajor != ProtocolV2.VERSION_MAJOR || b.info.protoMinor != ProtocolV2.VERSION_MINOR) {
                    lastWarning = "裝置協定 v${b.info.protoMajor}.${b.info.protoMinor}，App 是 v${ProtocolV2.VERSION_MAJOR}.${ProtocolV2.VERSION_MINOR}"
                }
            }
            is DeviceMessage.Body.Status -> applyStatus(b.status)
            else -> {}
        }
    }

    private fun applyStatus(s: StatusSnapshot) {
        device = s
        recorder.status(s)
        if (!s.syncing) sync.deviceTransferIdle() // 裝置傳完了但還沒收滿：最後幾塊遺失，立刻重讀
        autoSyncIfNeeded()
    }

    // 檔案同步（F5）

    /** 連上後、或還有未同步檔案時自動同步（device-ux.md）。失敗時不要每個狀態都重來：至少隔 15 秒。 */
    private fun autoSyncIfNeeded() {
        if (selfTest != null) return
        val d = device ?: return
        if (d.unsyncedFiles <= 0 || link.state != LinkState.Ready || sync.phase != FileSyncClient.Phase.Idle) return
        if (lastAutoSyncMs?.let { scheduler.nowMs() - it < 15_000 } == true) return
        startSync("unsynced=${d.unsyncedFiles}")
    }

    private fun startSync(reason: String) {
        if (link.state != LinkState.Ready || selfTest != null) return
        lastAutoSyncMs = scheduler.nowMs()
        logEvent("sync_start", reason)
        sync.start()
    }

    private fun key(p: FileSyncClient.Progress): Any = when (val ph = p.phase) {
        is FileSyncClient.Phase.Reading -> ph.session to (if (ph.total > 0) ph.received.toLong() * 100 / ph.total else -1L)
        else -> ph
    }

    // 音訊

    private fun handleAudio(data: Bytes) {
        val p = StreamPacket.decode(data) ?: return logEvent("bad_packet", "len=${data.size}")
        windowBytes += data.size
        if (p.flags and ProtocolV2.StreamFlags.RESEND != 0) {
            stats.recordResent(p, data.size)
            recorder.handleResent(p)
            resend.handleResent(p, recorder.assembler)
        } else {
            val before = stats.lost
            stats.record(p, data.size)
            if (stats.lost > before) logEvent("gap", "session=${p.session} seq=${p.seq} missing=${stats.lost - before}")
            if (recorder.handle(p)) resend.poll(recorder.assembler)
        }
    }

    /** 每秒：吞吐量、一行 stat、指令逾時、定期存檔、重試、更新畫面。 */
    private fun tick() {
        val now = scheduler.nowMs()
        val dt = now - windowStartMs
        if (dt > 0) kBps1s = windowBytes.toDouble() / dt
        windowBytes = 0
        windowStartMs = now
        val expired = pending.filterValues { now - it.sentMs > 3000 }
        for ((req, p) in expired) {
            pending.remove(req)
            lastError = "${p.op.label}逾時（3 秒沒有回應）"
            logEvent("cmd_timeout", "${p.op} req=$req")
        }
        recorder.periodicSave()
        sync.tick(now)
        if (link.state == LinkState.Ready && selfTest == null) resend.poll(recorder.assembler, now)
        autoSyncIfNeeded()
        // 沒連線時不寫，log 檔才不會一直長
        if (link.state != LinkState.Idle) logger.write("stat", context, stats, kBps1s, averageKBps(), link.mtu)
        publish()
    }

    private fun averageKBps(): Double {
        val ms = scheduler.nowMs() - statsStartMs
        return if (ms > 0) stats.bytes.toDouble() / ms else 0.0
    }

    private fun logEvent(event: String, detail: String = "") {
        logger.write(event, context, stats, kBps1s, averageKBps(), link.mtu, detail)
        onLogLine?.invoke("$event $detail".trim())
    }

    private fun publish() {
        snapshot = RxSnapshot(
            linkKind = link.kind, pairingLost = pairingLost, pairingFailed = pairingFailed, unpairing = unpairDone != null,
            selfTestRunning = selfTest != null, selfTestSummary = selfTestSummary, selfTestChecks = selfTestChecks,
            selfTestReport = selfTestReport,
            link = link.state, deviceName = link.deviceName, mtu = link.mtu, disconnects = disconnects,
            device = device, deviceInfo = deviceInfo, lastError = lastError, lastWarning = lastWarning, liveFile = recorder.meta,
            sync = syncProgress, syncCompleted = sync.completedCount, syncResumed = sync.resumedCount,
            syncRereads = sync.rereadCount, syncCrcFailures = sync.crcFailures, syncLast = syncLast,
            resendRequests = resend.requests, resendInFlight = resend.inFlight?.range, fault = fault,
            received = stats.received, receivedFrames = stats.receivedFrames, lost = stats.lost, duplicates = stats.duplicates,
            outOfOrder = stats.outOfOrder, recovered = stats.recovered, maxGap = stats.maxGap, segments = stats.segments,
            lastSeq = stats.lastSeq, kBps1s = kBps1s, kBpsAvg = averageKBps(), context = context, logFile = logger.file.name,
        )
        onSnapshot?.invoke(snapshot)
    }

    // DeviceLinkDelegate（scheduler 執行緒）

    // 換掉的 link 可能還有排隊中的回呼，不處理

    override fun onStateChanged(link: DeviceLink, state: LinkState) {
        if (link !== this.link) return
        logEvent("conn_state", state.label)
        if (state == LinkState.Ready) {
            pairingLost = false
            pairingFailed = false
            handshake()
        } else { sync.linkDown(); resend.linkDown() }
        publish()
    }

    // 自我測試進行中：notify 只給測試看，不存檔、不同步

    override fun onAudio(link: DeviceLink, data: Bytes) {
        if (link !== this.link) return
        selfTest?.receiveAudio(data) ?: handleAudio(data)
    }

    override fun onStatus(link: DeviceLink, data: Bytes) {
        if (link !== this.link) return
        selfTest?.let { return it.receiveStatus(data) }
        handleMessage(DeviceMessage.decode(data) ?: return logEvent("bad_status", data.hex()))
    }

    override fun onFile(link: DeviceLink, data: Bytes) {
        if (link !== this.link) return
        selfTest?.let { return it.receiveFile(data) }
        sync.handleChunk(FileChunk.decode(data) ?: return logEvent("bad_file_chunk", "len=${data.size}"))
    }

    override fun onEvent(link: DeviceLink, event: String, detail: String) {
        if (link !== this.link) return
        when (event) {
            "disconnected" -> disconnects++
            "pairing_lost" -> pairingLost = true
            "pairing_failed" -> pairingFailed = true
            "pairing_suspect" -> lastWarning = "裝置一直在就緒前斷線。如果裝置被重置過，請移除裝置後重新設定。"
        }
        logEvent(event, detail)
    }
}

// 顯示文字

val Opcode.label: String
    get() = when (this) {
        Opcode.START_RECORDING -> "開始錄音"
        Opcode.STOP_RECORDING -> "停止錄音"
        Opcode.ADD_MARKER -> "加標記"
        Opcode.UNPAIR -> "解除配對"
        Opcode.SET_TIME -> "對時"
        Opcode.GET_INFO -> "讀取裝置資訊"
        Opcode.GET_STATUS -> "讀取狀態"
        Opcode.LIST_FILES -> "列出檔案"
        Opcode.READ_FILE -> "讀檔"
        Opcode.DELETE_FILE -> "刪除裝置檔案"
        Opcode.GET_MARKERS -> "讀取標記"
        Opcode.RESEND -> "補傳"
        Opcode.SET_FAULT -> "故障注入"
    }

val Result.label: String
    get() = when (this) {
        Result.OK -> "成功"
        Result.INVALID_STATE -> "裝置目前狀態不允許"
        Result.NO_SPACE -> "裝置空間不足"
        Result.STORAGE_ERROR -> "裝置儲存錯誤"
        Result.UNSUPPORTED -> "裝置不支援"
        Result.BUSY -> "裝置忙碌中"
        Result.NOT_FOUND -> "找不到"
        Result.BAD_PARAM -> "參數錯誤"
        Result.UNKNOWN_OPCODE -> "裝置不認得此指令"
    }

val Warning.label: String
    get() = when (this) {
        Warning.BATTERY_LOW -> "裝置電量低"
        Warning.STORAGE_NEARLY_FULL -> "裝置空間快滿"
        Warning.STORAGE_ERROR -> "裝置儲存錯誤"
        Warning.STORAGE_FULL -> "裝置空間已滿"
    }

val Source.label: String
    get() = when (this) {
        Source.DEVICE -> "裝置按鍵"
        Source.APP -> "App"
        Source.AUTO -> "裝置自動"
    }
