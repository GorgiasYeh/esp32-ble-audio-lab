// 與傳輸無關的裝置邏輯（協定 v0.2）。對應 Swift：shared/BLEAudioKit/Sources/BLEAudioKit/VirtualDevice.swift。
// 規格：docs/research/ble-gatt.md、docs/research/device-ux.md；韌體要實作相同行為。
package lab.esp32bleaudio.core

/** 虛擬裝置對外送資料的出口（GATT notify）。由 [LoopbackLink] 實作。 */
interface VirtualDeviceTransport {
    /** 送出 Audio notify。回傳 false 代表傳送佇列滿，稍後會收到 `transportReady()`。 */
    fun sendAudio(data: Bytes): Boolean
    fun sendStatus(data: Bytes)
    /** 送出 File notify（檔案分塊）。回傳 false 代表傳送佇列滿。 */
    fun sendFile(data: Bytes): Boolean
    /** 一個 notify 最多幾 bytes（MTU − 3）。 */
    val maxNotifyLength: Int get() = ProtocolV2.MINIMUM_MTU - 3
    /** 裝置開關機（關機時應中斷連線、停止廣播）。 */
    fun devicePowerChanged(on: Boolean) {}
    /** 故障注入：裝置主動中斷連線（傳輸層之後照常自動重連）。 */
    fun dropConnection(reason: String) {}
}

/**
 * 錄音狀態機、PWR 鍵與觸控、LED / 畫面模型、Control 指令與回應、即時串流與背壓、
 * 檔案列表 / 讀取 / 刪除（模擬 SD 卡）、補傳、故障注入、本機試聽（ADR 0010）。
 * 所有方法都必須在 [scheduler] 的執行緒上呼叫。
 */
class VirtualDevice(private val config: Config = Config(), private val scheduler: Scheduler) {
    class Config {
        var firmware = "virtual-0.2"
        var name = "VirtualDevice"
        /** 背壓佇列上限（超過就丟最舊的，計入 droppedLocal）。預設 60 秒。 */
        var pendingLimit = 3000
        /** false 時不啟動 20 ms 計時器，由測試呼叫 `tick()`。 */
        var usesTimer = true
        var shortPressMaxMs = 1000L
        var longPressMs = 1500L
        var infoPageMs = 10_000L
        var markerMinIntervalMs = 1000L
        var batteryPercent = 87
        /** 模擬 SD 卡可錄的總分鐘數。 */
        var storageMinutes = 600
        var firstSession = 1L
        /** 已同步保留（ADR 0010）：可錄分鐘數低於這個值時，從最舊的已同步段開始刪。 */
        var minFreeMinutes = 60
        /** 已同步保留段數上限（滿了先刪最舊的）。 */
        var maxKeptFiles = 200
        /** 檔案傳輸節流：每 filePumpIntervalMs 送 fileChunksPerPump 個分塊。 */
        var fileChunksPerPump = 2
        var filePumpIntervalMs = 10L
        /** 故障注入的亂數種子（0 = 每次不同）。測試用固定種子重現。 */
        var faultSeed = 0L
        var makeSource: () -> AudioSource = { ToneSource() }
        /** 每段重新建立編碼器。App 換成 MediaCodec Opus。 */
        var makeEncoder: () -> FrameEncoder = { FakeEncoder() }
    }

    class Recording internal constructor(val session: Long, val startUnix: Long) {
        internal val frameList = ArrayList<Bytes>()
        internal val markerList = ArrayList<Long>()
        val frames: List<Bytes> get() = frameList
        val markers: List<Long> get() = markerList
        /** 結束時產生的 `.baf` 內容（錄音中為空）。 */
        var fileData: Bytes = Bytes.EMPTY; internal set
        var crc32 = 0L; internal set

        internal val entry: FileEntry
            get() {
                val size = if (fileData.size == 0) RecordingFileHeader.SIZE + frameList.sumOf { 1 + it.size } else fileData.size
                return FileEntry(session, startUnix, frameList.size.toLong(), size.toLong(), crc32, markerList.size,
                    recording = fileData.size == 0)
            }
    }

    /** 觸控分區（電子紙 x 座標三等分，ADR 0010）。 */
    enum class TouchZone { LEFT, CENTER, RIGHT }

    /** 給宿主的試聽指令（韌體是 ops.play_start / play_pause / play_stop）。 */
    sealed interface Playback {
        /** 開始播放這些 Opus frame（播放中再送 = 換段）。播完呼叫 `playFinished(token)`。 */
        data class Start(val token: Int, val session: Long, val frames: List<Bytes>) : Playback
        data class Pause(val paused: Boolean) : Playback
        data object Stop : Playback
    }

    private class Player(val session: Long, val token: Int, var paused: Boolean = false)

    private class Transfer(val session: Long, val data: Bytes, var next: Int, val end: Int, var lastPercent: Int)

    /** 進行中的補傳：`frames[i]` 是 seq = firstSeq + i 的 frame。 */
    private class ResendJob(val session: Long, val firstSeq: Long, val frames: List<Bytes>, var next: Int = 0)

    /** 故障注入設定（setFault，只有虛擬裝置）。 */
    data class Fault(
        /** Audio / File notify 每千個丟幾個（假裝送出、其實沒送）。Status 不丟。 */
        val dropPermille: Int = 0,
        /** 連上後約這麼久（隨機 0.5–1.5 倍）主動斷線；0 = 不斷。 */
        val disconnectAfterMs: Long = 0,
        /** 降速：每次送出有這個百分比的機率遇到「傳送佇列滿」（背壓）。 */
        val throttlePercent: Int = 0,
    ) {
        val isActive: Boolean get() = dropPermille > 0 || disconnectAfterMs > 0 || throttlePercent > 0
    }

    var transport: VirtualDeviceTransport? = null
    var onLog: ((String) -> Unit)? = null
    /** 畫面模型與這次刷新方式（狀態有變才呼叫）。 */
    var onUIChange: ((DeviceUI, EPaperRefresh) -> Unit)? = null
    var onFlash: ((DeviceUI.Flash) -> Unit)? = null
    /** App 送了 unpair（ADR 0012）：回應已送出，傳輸層接著斷線。 */
    var onUnpair: (() -> Unit)? = null
    /** 本機試聽（ADR 0010）：宿主解碼 Opus 後從喇叭播出。 */
    var onPlayback: ((Playback) -> Unit)? = null

    // 狀態（唯讀）
    var poweredOn = true; private set
    var recording: Recording? = null; private set
    private val stored = ArrayList<Recording>()
    private val kept = ArrayList<Recording>()
    /** 已結束、尚未被 App 刪除的段（模擬 SD 卡）。 */
    val storedRecordings: List<Recording> get() = stored
    /** App 已 deleteFile 的段：標為已同步、保留供試聽，App 看不到（ADR 0010）。依 session 遞增。 */
    val keptRecordings: List<Recording> get() = kept
    var subscriberCount = 0; private set
    /** 裝置時間 − 牆上時間（毫秒）；未對時為 null。 */
    var timeOffsetMs: Long? = null; private set
    var lastSource = Source.DEVICE; private set
    var ui = DeviceUI(DeviceUI.Screen.Idle(0), false, null, config.batteryPercent, DeviceUI.LED.OFF); private set
    var sent = 0L; private set
    var maxPending = 0; private set
    var backpressureEvents = 0; private set
    var droppedLocal = 0; private set
    val pendingCount: Int get() = pending.size
    var fileBytesSent = 0L; private set
    var resendFramesSent = 0; private set
    var fault = Fault(); private set
    /** 故障注入丟掉的 notify 數（Audio + File）。 */
    var faultDrops = 0; private set
    var faultDisconnects = 0; private set
    val transferring: Boolean get() = transfer != null
    val resending: Boolean get() = resendJob != null
    val connected: Boolean get() = subscriberCount > 0
    val playing: Boolean get() = player != null
    val playingSession: Long? get() = player?.session
    val sourceName: String get() = source.name

    private var nextSession = config.firstSession
    private var source: AudioSource = config.makeSource()
    private var encoder: FrameEncoder? = null
    private var timer: Cancellable? = null
    private val pending = ArrayDeque<Bytes>()
    private val refreshPolicy = EPaperRefreshPolicy()
    private var lastStopMs: Long? = null
    private var showingInfo = false
    private var infoGeneration = 0
    private var buttonDownAt: Long? = null
    private var longPressFired = false
    private var longPressWork: Cancellable? = null
    private var lastMarkerAt: Long? = null
    private var transfer: Transfer? = null
    private var resendJob: ResendJob? = null
    private var bulkTimer: Cancellable? = null
    private val rng = SplitMix64(if (config.faultSeed != 0L) config.faultSeed else System.nanoTime() or 1)
    private var player: Player? = null
    private var playToken = 0
    private var faultGeneration = 0

    /** 換音訊來源（下一個 frame 起生效）。 */
    fun setSource(s: AudioSource) {
        source = s
        onLog?.invoke("音訊來源：${s.name}")
    }

    // MARK: - 實體輸入（device-ux.md「按鍵對應」）

    /** PWR 鍵按下 / 放開。短按（放開時 < shortPressMaxMs）與長按（按住滿 longPressMs 當下觸發）由這裡判斷。 */
    fun setPowerButton(pressed: Boolean) {
        if (pressed) {
            if (buttonDownAt != null) return
            buttonDownAt = scheduler.nowMs()
            longPressFired = false
            longPressWork = scheduler.postDelayed(config.longPressMs) {
                if (buttonDownAt != null) {
                    longPressFired = true
                    longPress()
                }
            }
        } else {
            val down = buttonDownAt ?: return
            buttonDownAt = null
            longPressWork?.cancel()
            longPressWork = null
            val heldMs = scheduler.nowMs() - down
            if (!longPressFired && heldMs < config.shortPressMaxMs) shortPress()
        }
    }

    /**
     * 觸控螢幕：待機 → 資訊頁；資訊頁 → 播放最近一段；錄音中 → 標記；
     * 播放中 → 左 = 上一段（較新）、中 = 暫停 / 繼續、右 = 下一段（較舊）。
     */
    fun touch(zone: TouchZone = TouchZone.CENTER) {
        if (!poweredOn) return
        if (player != null) {
            when (zone) {
                TouchZone.LEFT -> skip(older = false)
                TouchZone.RIGHT -> skip(older = true)
                TouchZone.CENTER -> togglePause()
            }
        } else if (recording != null) {
            val last = lastMarkerAt
            if (last != null && scheduler.nowMs() - last < config.markerMinIntervalMs) return
            addMarker(Source.DEVICE)
        } else if (showingInfo && latest != null) {
            startPlayback(latest!!)
        } else {
            showingInfo = true
            val gen = ++infoGeneration
            render()
            scheduler.postDelayed(config.infoPageMs) {
                if (infoGeneration == gen && showingInfo) {
                    showingInfo = false
                    render()
                }
            }
        }
    }

    /** 已判斷好的短按（不經按住計時）。測試用。 */
    fun shortPress() {
        if (!poweredOn) { powerOn(); return }
        if (player != null) { stopPlayback("PWR 退出"); return } // 退出播放器，不順便開始錄音
        if (recording != null) return // 錄音中短按無作用（防誤觸）
        startRecording(Source.DEVICE)
    }

    /** 已判斷好的長按。 */
    fun longPress() {
        if (!poweredOn) return
        onFlash?.invoke(DeviceUI.Flash.ACK)
        if (player != null) { stopPlayback("PWR 長按退出"); return } // 退出播放器，不關機
        if (recording != null) stopRecording(Source.DEVICE, StopReason.USER) else powerOff()
    }

    // MARK: - 傳輸層事件

    fun subscriberCountChanged(count: Int) {
        val before = subscriberCount
        subscriberCount = count
        if (count == 0) {
            pending.clear()
            cancelTransfer("斷線")
            cancelResend("斷線")
            faultGeneration++
        }
        if (before == 0 && count > 0) {
            sendStatusSnapshot()
            scheduleFaultDisconnect()
        }
        if ((before == 0) != (count == 0)) render()
    }

    /** 傳輸層佇列有空位時呼叫，補送背壓佇列。 */
    fun transportReady() {
        flush()
        pumpFile()
    }

    fun shutdown() {
        cancelTransfer("關閉")
        cancelResend("關閉")
        faultGeneration++
        stopPlayback("結束")
        if (recording != null) stopRecording(Source.DEVICE, StopReason.USER)
        stopTimer()
    }

    // MARK: - Control

    fun handleControl(data: Bytes) {
        if (!poweredOn) return
        when (val d = Command.decode(data)) {
            Command.Decoded.TooShort ->
                sendMessage(DeviceMessage.Response(if (data.size > 0) data[0] else 0, 0, Result.BAD_PARAM))
            is Command.Decoded.UnknownOpcode -> {
                onLog?.invoke("Control：未知 opcode 0x%02X".format(d.opcode))
                sendMessage(DeviceMessage.Response(d.opcode, d.reqId, Result.UNKNOWN_OPCODE))
            }
            is Command.Decoded.BadParam -> respond(d.opcode, d.reqId, Result.BAD_PARAM)
            is Command.Decoded.Ok -> handle(d.command, d.reqId)
        }
    }

    private fun handle(cmd: Command, req: Int) {
        val op = cmd.opcode
        when (cmd) {
            Command.GetInfo -> respond(op, req, Result.OK,
                DeviceMessage.Body.Info(DeviceInfo(capabilities = ProtocolV2.Capabilities.FAULT_INJECTION, firmware = config.firmware)))
            Command.StartRecording -> {
                if (recording != null) return respond(op, req, Result.INVALID_STATE)
                reclaim()
                if (freeMinutes <= 0) return respond(op, req, Result.NO_SPACE)
                respond(op, req, Result.OK, DeviceMessage.Body.Session(nextSession))
                startRecording(Source.APP)
            }
            Command.StopRecording -> {
                val r = recording ?: return respond(op, req, Result.INVALID_STATE)
                respond(op, req, Result.OK, DeviceMessage.Body.Session(r.session))
                stopRecording(Source.APP, StopReason.USER)
            }
            Command.GetStatus -> respond(op, req, Result.OK, DeviceMessage.Body.Status(snapshot))
            is Command.SetTime -> {
                timeOffsetMs = cmd.unix * 1000 - scheduler.wallMs()
                respond(op, req, Result.OK)
                render()
            }
            Command.AddMarker -> {
                if (recording == null) return respond(op, req, Result.INVALID_STATE)
                respond(op, req, Result.OK)
                addMarker(Source.APP)
            }
            Command.Unpair -> {
                // ADR 0012：先回應，再由傳輸層刪除這支手機的綁定並斷線
                respond(op, req, Result.OK)
                onUnpair?.invoke()
            }
            is Command.ListFiles -> {
                val all = stored.map { it.entry } + listOfNotNull(recording?.entry)
                val n = DeviceMessage.maxFileEntries(maxNotify + 3)
                val page = all.drop(cmd.startIndex).take(n)
                respond(op, req, Result.OK, DeviceMessage.Body.Files(all.size, cmd.startIndex, page))
            }
            is Command.ReadFile -> {
                if (recording?.session == cmd.session) return respond(op, req, Result.INVALID_STATE)
                val r = stored.firstOrNull { it.session == cmd.session } ?: return respond(op, req, Result.NOT_FOUND)
                val size = r.fileData.size
                if (cmd.offset > size) return respond(op, req, Result.BAD_PARAM)
                val remaining = size - cmd.offset.toInt()
                val n = if (cmd.length == 0L) remaining else minOf(cmd.length, remaining.toLong()).toInt()
                respond(op, req, Result.OK, DeviceMessage.Body.ReadFile(n.toLong()))
                // 新的 readFile 取代進行中的傳檔（App 發現缺塊時立刻從缺的地方重讀，ADR 0006）。
                transfer?.let { old ->
                    stopTransfer()
                    onLog?.invoke("傳檔改從 ${cmd.offset} 重讀 session=${cmd.session}（原本在 ${old.next}）")
                }
                startTransfer(Transfer(cmd.session, r.fileData, cmd.offset.toInt(), cmd.offset.toInt() + n, -1))
            }
            is Command.DeleteFile -> {
                if (recording?.session == cmd.session) return respond(op, req, Result.INVALID_STATE)
                val i = stored.indexOfFirst { it.session == cmd.session }
                if (i < 0) return respond(op, req, Result.NOT_FOUND)
                if (transfer?.session == cmd.session) cancelTransfer("刪除")
                if (resendJob?.session == cmd.session) cancelResend("刪除")
                addKept(stored.removeAt(i))
                onLog?.invoke("刪除 session=${cmd.session}（App 已確認；保留供試聽）")
                respond(op, req, Result.OK)
                sendStatusSnapshot()
                render()
            }
            is Command.GetMarkers -> {
                val markers = recording?.takeIf { it.session == cmd.session }?.markers
                    ?: stored.firstOrNull { it.session == cmd.session }?.markers
                    ?: return respond(op, req, Result.NOT_FOUND)
                val n = DeviceMessage.maxMarkerFrames(maxNotify + 3)
                respond(op, req, Result.OK, DeviceMessage.Body.Markers(markers.size, cmd.startIndex, markers.drop(cmd.startIndex).take(n)))
            }
            is Command.Resend -> {
                val frames = recording?.takeIf { it.session == cmd.session }?.frames
                    ?: stored.firstOrNull { it.session == cmd.session }?.frames
                    ?: return respond(op, req, Result.NOT_FOUND)
                if (cmd.toSeq >= frames.size) return respond(op, req, Result.BAD_PARAM)
                respond(op, req, Result.OK)
                // 新的 resend 取代進行中的（App 一次只等一個範圍）。
                resendJob = ResendJob(cmd.session, cmd.fromSeq, frames.subList(cmd.fromSeq.toInt(), cmd.toSeq.toInt() + 1).toList())
                startBulkTimer()
                pump()
            }
            is Command.SetFault -> {
                fault = Fault(cmd.dropPermille, cmd.disconnectAfterMs, cmd.throttlePercent)
                onLog?.invoke("故障注入：掉包 ${cmd.dropPermille}‰、斷線 ${cmd.disconnectAfterMs} ms、降速 ${cmd.throttlePercent}%")
                respond(op, req, Result.OK)
                scheduleFaultDisconnect()
            }
        }
    }

    // MARK: - 錄音

    private fun startRecording(src: Source) {
        stopPlayback("開始錄音") // 喇叭聲會被麥克風收進去
        reclaim()
        val session = nextSession
        nextSession = (nextSession + 1) and 0xFFFF_FFFFL
        val start = deviceNowMs?.let { (it / 1000).coerceIn(0, 0xFFFF_FFFFL) } ?: 0
        recording = Recording(session, start)
        lastSource = src
        showingInfo = false
        encoder?.close()
        encoder = config.makeEncoder()
        pending.clear()
        onLog?.invoke("開始錄音 session=$session（來源：$src，音訊：${source.name}）")
        sendMessage(DeviceMessage.SessionStarted(session, start, src))
        sendStatusSnapshot()
        render()
        if (config.usesTimer) startTimer()
    }

    private fun stopRecording(src: Source, reason: StopReason) {
        if (recording == null) return
        stopTimer()
        // 最後一包（flags bit2）：把停止當下這 20 ms 編進去。
        encodeAndSend(final = true)
        val r = recording ?: return
        recording = null
        encoder?.close()
        encoder = null
        r.fileData = Baf.encode(RecordingFileHeader(r.session, r.startUnix), r.frames)
        r.crc32 = CRC32.checksum(r.fileData)
        stored += r
        reclaim()
        lastSource = src
        lastStopMs = deviceNowMs ?: scheduler.wallMs()
        onLog?.invoke("停止錄音 session=${r.session}，${r.frames.size} frames，標記 ${r.markers.size}（來源：$src）")
        sendMessage(DeviceMessage.SessionStopped(r.session, r.frames.size.toLong(), reason, src))
        sendStatusSnapshot()
        render()
    }

    private fun addMarker(src: Source) {
        val r = recording ?: return
        val frame = r.frames.size.toLong()
        r.markerList += frame
        lastMarkerAt = scheduler.nowMs()
        onFlash?.invoke(DeviceUI.Flash.MARKER)
        sendMessage(DeviceMessage.Marker(r.session, frame, r.markers.size, src))
        render()
    }

    /** 每 20 ms：取一個 frame 的 PCM → 編碼 → 存檔 → 有人訂閱就送出。測試可直接呼叫。 */
    fun tick() {
        if (recording == null) return
        encodeAndSend(final = false)
        // 每分鐘：更新畫面（時長以分鐘顯示）並送一次狀態快照。
        val r = recording
        if (r != null && r.frames.isNotEmpty() && r.frames.size % (60_000 / ProtocolV2.FRAME_MS) == 0) {
            sendStatusSnapshot()
            render()
        }
    }

    private fun encodeAndSend(final: Boolean) {
        val r = recording ?: return
        val enc = encoder ?: return
        val frames = enc.encode(source.nextFrame())
        if (frames.isEmpty() && !final) return
        val seq = r.frames.size.toLong()
        r.frameList += frames
        if (!connected) return
        var flags = 0
        if (seq == 0L) flags = flags or ProtocolV2.StreamFlags.SESSION_START
        if (final) flags = flags or ProtocolV2.StreamFlags.SESSION_END
        enqueue(StreamPacket(r.session, seq, flags, frames).encode())
    }

    // MARK: - 補傳（F4）

    /** 送出下一批補傳封包（flags bit0）。每包塞滿 MTU 能放的 frame。回傳剩下的 budget。 */
    private fun pumpResend(budgetIn: Int): Int {
        var budget = budgetIn
        val job = resendJob ?: return budget
        val limit = maxNotify
        while (budget > 0 && job.next < job.frames.size) {
            val batch = ArrayList<Bytes>()
            var size = ProtocolV2.STREAM_HEADER_SIZE
            while (job.next + batch.size < job.frames.size && batch.size < 255) {
                val f = job.frames[job.next + batch.size]
                if (size + 1 + f.size > limit && batch.isNotEmpty()) break
                batch += f
                size += 1 + f.size
            }
            val packet = StreamPacket(job.session, job.firstSeq + job.next, ProtocolV2.StreamFlags.RESEND, batch)
            if (!emitAudio(packet.encode())) { backpressureEvents++; budget = 0; break }
            job.next += batch.size
            resendFramesSent += batch.size
            budget--
        }
        if (job.next >= job.frames.size) {
            resendJob = null
            onLog?.invoke("補傳完成 session=${job.session} seq ${job.firstSeq}...${job.firstSeq + job.frames.size - 1}")
        }
        return budget
    }

    private fun cancelResend(reason: String) {
        val job = resendJob ?: return
        resendJob = null
        onLog?.invoke("補傳中斷 session=${job.session}（$reason）")
    }

    // MARK: - 故障注入（F7）

    /** 經過故障注入的 Audio notify。回傳 false = 背壓（降速）；被「丟掉」的也回 true（裝置以為送出了）。 */
    private fun emitAudio(data: Bytes): Boolean {
        val t = transport ?: return false
        if (throttled()) return false
        if (dropped()) return true
        return t.sendAudio(data)
    }

    private fun emitFile(data: Bytes): Boolean {
        val t = transport ?: return false
        if (throttled()) return false
        if (dropped()) return true
        return t.sendFile(data)
    }

    private fun throttled(): Boolean = fault.throttlePercent > 0 && rng.nextMod(100) < fault.throttlePercent

    private fun dropped(): Boolean {
        if (fault.dropPermille <= 0 || rng.nextMod(1000) >= fault.dropPermille) return false
        faultDrops++
        return true
    }

    private fun scheduleFaultDisconnect() {
        faultGeneration++
        if (!connected || fault.disconnectAfterMs <= 0) return
        val gen = faultGeneration
        val ms = (fault.disconnectAfterMs * (0.5 + rng.nextMod(1000) / 1000.0)).toLong()
        scheduler.postDelayed(ms) {
            if (faultGeneration == gen && connected) {
                faultDisconnects++
                onLog?.invoke("故障注入：主動斷線（連上 $ms ms 後）")
                transport?.dropConnection("fault")
            }
        }
    }

    // MARK: - 檔案傳輸

    private val maxNotify: Int get() = transport?.maxNotifyLength ?: (ProtocolV2.MINIMUM_MTU - 3)

    private fun startTransfer(t: Transfer) {
        transfer = t
        onLog?.invoke("傳檔 session=${t.session} bytes ${t.next}..<${t.end}")
        sendStatusSnapshot()
        render()
        if (t.next >= t.end) { finishTransfer(); return }
        startBulkTimer()
    }

    /** 補傳與傳檔共用的計時器：每 filePumpIntervalMs 送 fileChunksPerPump 個 notify。 */
    private fun startBulkTimer() {
        if (!config.usesTimer || bulkTimer != null) return
        bulkTimer = scheduler.repeat(config.filePumpIntervalMs, 0) { pump() }
    }

    private fun stopBulkTimerIfIdle() {
        if (transfer != null || resendJob != null) return
        bulkTimer?.cancel()
        bulkTimer = null
    }

    /** 送出下一批補傳封包與檔案分塊。測試可直接呼叫。 */
    fun pumpFile() = pump()

    /** 優先順序：即時音訊 > 補傳 > 檔案。即時音訊背壓佇列有東西時，先不送其他的。 */
    private fun pump() {
        flush()
        if (pending.isNotEmpty()) return
        val budget = pumpResend(config.fileChunksPerPump)
        pumpFileChunks(budget)
        stopBulkTimerIfIdle()
    }

    private fun pumpFileChunks(budget: Int) {
        val t = transfer ?: return
        if (budget <= 0) return
        val chunk = maxOf(1, maxNotify - ProtocolV2.FILE_CHUNK_HEADER_SIZE)
        val raw = t.data.raw() // 不複製整個檔案（每 10 ms 呼叫一次）
        for (k in 0 until budget) {
            if (t.next >= t.end) break
            val n = minOf(chunk, t.end - t.next)
            val data = FileChunk(t.session, t.next.toLong(), Bytes(raw.copyOfRange(t.next, t.next + n))).encode()
            if (!emitFile(data)) { backpressureEvents++; break }
            t.next += n
            fileBytesSent += n
        }
        val percent = if (t.data.size == 0) 100 else t.next * 100 / t.data.size
        val redraw = percent / 10 != t.lastPercent / 10
        t.lastPercent = percent
        if (t.next >= t.end) finishTransfer() else if (redraw) render()
    }

    private fun finishTransfer() {
        val t = transfer ?: return
        stopTransfer()
        onLog?.invoke("傳檔完成 session=${t.session}")
        sendStatusSnapshot() // syncing = 0：App 若還沒收滿（最後幾塊遺失）可立刻重讀
        render()
    }

    private fun cancelTransfer(reason: String) {
        val t = transfer ?: return
        stopTransfer()
        onLog?.invoke("傳檔中斷 session=${t.session} 於 ${t.next}（$reason）")
        render()
    }

    private fun stopTransfer() {
        transfer = null
        stopBulkTimerIfIdle()
    }

    // MARK: - 本機試聽（ADR 0010）

    /** 播放清單 = 未同步 + 已同步保留，依 session 由新到舊。 */
    private val playable: List<Recording>
        get() = (stored + kept).filter { it.frames.isNotEmpty() }.sortedByDescending { it.session }

    private val latest: Recording? get() = playable.firstOrNull()

    private fun startPlayback(r: Recording) {
        if (recording != null) return
        showingInfo = false
        playToken++
        player = Player(r.session, playToken)
        onLog?.invoke("播放 session=${r.session}（${r.frames.size} frames）")
        onPlayback?.invoke(Playback.Start(playToken, r.session, r.frames.toList()))
        render()
    }

    private fun stopPlayback(reason: String) {
        val p = player ?: return
        player = null
        onPlayback?.invoke(Playback.Stop)
        onLog?.invoke("停止播放 session=${p.session}（$reason）")
        render()
    }

    private fun togglePause() {
        val p = player ?: return
        p.paused = !p.paused
        onPlayback?.invoke(Playback.Pause(p.paused))
        onLog?.invoke("${if (p.paused) "暫停" else "繼續"} session=${p.session}")
        render()
    }

    /** 換段：上一段（較新）到頂就從頭重播這段；下一段（較舊）到底就不動。暫停中換段會直接播。 */
    private fun skip(older: Boolean) {
        val cur = player?.session ?: return
        val list = playable
        val target = if (older) list.firstOrNull { it.session < cur }
        else list.lastOrNull { it.session > cur } ?: list.firstOrNull { it.session == cur }
        target ?: return
        onLog?.invoke(if (older) "下一段" else "上一段")
        startPlayback(target)
    }

    /** 宿主播完時呼叫；token 對不上的丟掉（換段時舊段剛好也播完）。自動接下一段，最舊的播完回待機。 */
    fun playFinished(token: Int) {
        val p = player ?: return
        if (p.token != token) return
        onLog?.invoke("播放完畢 session=${p.session}")
        val next = playable.firstOrNull { it.session < p.session }
        if (next != null) {
            startPlayback(next)
        } else {
            player = null
            onLog?.invoke("全部播完")
            render()
        }
    }

    /** 加進已同步保留（保持 session 遞增）；滿了先刪最舊的。 */
    private fun addKept(r: Recording) {
        if (kept.size >= config.maxKeptFiles) oldestReclaimable?.let { dropKept(it, "保留段數已滿") }
        val at = kept.indexOfFirst { it.session > r.session }.takeIf { it >= 0 } ?: kept.size
        kept.add(at, r)
    }

    /** 空間不夠時從最舊的已同步段開始刪（正在播的那段不刪）。 */
    private fun reclaim() {
        while (freeMinutes < config.minFreeMinutes) {
            val i = oldestReclaimable ?: break
            dropKept(i, "空間不足")
        }
    }

    private val oldestReclaimable: Int?
        get() = kept.indexOfFirst { it.session != player?.session }.takeIf { it >= 0 }

    private fun dropKept(i: Int, why: String) {
        val r = kept.removeAt(i)
        onLog?.invoke("回收已同步 session=${r.session}（$why）")
    }

    // MARK: - 開關機

    private fun powerOff() {
        stopPlayback("關機")
        stopTimer()
        showingInfo = false
        poweredOn = false
        onLog?.invoke("關機")
        render(forceFull = true)
        transport?.devicePowerChanged(false)
    }

    private fun powerOn() {
        poweredOn = true
        onLog?.invoke("開機")
        render(forceFull = true)
        transport?.devicePowerChanged(true)
    }

    // MARK: - 串流與背壓

    private fun enqueue(packet: Bytes) {
        if (pending.size >= config.pendingLimit) {
            pending.removeFirst()
            droppedLocal++
        }
        pending.addLast(packet)
        maxPending = maxOf(maxPending, pending.size)
        flush()
    }

    /** 背壓時暫存、不跳 seq，App 看到的缺口才是傳輸層造成的真缺口。 */
    private fun flush() {
        if (transport == null) return
        while (pending.isNotEmpty()) {
            if (emitAudio(pending.first())) {
                pending.removeFirst()
                sent++
            } else {
                backpressureEvents++
                return
            }
        }
    }

    private fun startTimer() {
        stopTimer()
        timer = scheduler.repeat(ProtocolV2.FRAME_MS.toLong()) { tick() }
    }

    private fun stopTimer() {
        timer?.cancel()
        timer = null
    }

    // MARK: - Status

    val snapshot: StatusSnapshot
        get() = StatusSnapshot(
            state = if (recording == null) StatusSnapshot.State.IDLE else StatusSnapshot.State.RECORDING,
            session = recording?.session ?: 0,
            frames = (recording?.frames?.size ?: 0).toLong(),
            markers = recording?.markers?.size ?: 0,
            batteryPercent = config.batteryPercent,
            timeValid = timeOffsetMs != null,
            syncing = transfer != null,
            freeMinutes = freeMinutes.coerceIn(0, 0xFFFF),
            unsyncedFiles = stored.size,
            source = lastSource,
        )

    /** Status 的 Read 值。 */
    val statusData: Bytes get() = DeviceMessage.Status(snapshot).encode()

    private val freeMinutes: Int
        get() {
            val usedFrames = (stored + kept).sumOf { it.frames.size } + (recording?.frames?.size ?: 0)
            return maxOf(0, config.storageMinutes - (usedFrames.toLong() * ProtocolV2.FRAME_MS / 60_000).toInt())
        }

    private val deviceNowMs: Long? get() = timeOffsetMs?.let { scheduler.wallMs() + it }

    private fun sendStatusSnapshot() = sendMessage(DeviceMessage.Status(snapshot))

    private fun respond(op: Opcode, req: Int, result: Result, body: DeviceMessage.Body = DeviceMessage.Body.None) =
        sendMessage(DeviceMessage.Response(op, req, result, if (result == Result.OK) body else DeviceMessage.Body.None))

    private fun sendMessage(m: DeviceMessage) {
        if (!connected) return
        transport?.sendStatus(m.encode())
    }

    // MARK: - 畫面

    private fun render(forceFull: Boolean = false) {
        val r = recording
        val p = player
        val t = transfer
        val (screen, led) = when {
            !poweredOn -> DeviceUI.Screen.Off(stored.size, lastStopMs, config.batteryPercent) to DeviceUI.LED.OFF
            r != null -> DeviceUI.Screen.Recording(r.frames.size * ProtocolV2.FRAME_MS / 60_000, r.markers.size, !connected) to
                (if (connected) DeviceUI.LED.ON else DeviceUI.LED.SLOW_BLINK)
            p != null -> {
                val list = playable
                DeviceUI.Screen.Playing(p.session, list.indexOfFirst { it.session == p.session }.coerceAtLeast(0) + 1,
                    list.size, p.paused) to DeviceUI.LED.OFF
            }
            t != null -> DeviceUI.Screen.Syncing(
                if (t.data.size == 0) 100 else minOf(100, t.next * 100 / t.data.size) / 10 * 10, stored.size,
            ) to DeviceUI.LED.SYNC_PULSE
            showingInfo -> DeviceUI.Screen.Info(config.batteryPercent, freeMinutes, config.firmware, config.name, latest != null) to
                DeviceUI.LED.OFF
            else -> DeviceUI.Screen.Idle(stored.size) to DeviceUI.LED.OFF
        }
        val new = DeviceUI(screen, connected, deviceNowMs, config.batteryPercent, led)
        // 時間只顯示到分鐘：只有分鐘變了才算畫面變化。
        val compare = if (minute(new.clockMs) == minute(ui.clockMs)) new.copy(clockMs = ui.clockMs) else new
        if (compare == ui && !forceFull) return
        ui = new
        val refresh = refreshPolicy.next(forceFull || !poweredOn, deferFull = player != null)
        onUIChange?.invoke(ui, refresh)
    }

    private fun minute(ms: Long?): Long? = ms?.let { it / 60_000 }
}

/** 小而快、可設定種子的亂數產生器（故障注入可重現）。跟 Swift 版同一個演算法。 */
internal class SplitMix64(private var state: Long) {
    fun next(): Long {
        state += -0x61c8864680b583ebL // 0x9E3779B97F4A7C15
        var z = state
        z = (z xor (z ushr 30)) * -0x40a7b892e31b1a47L // 0xBF58476D1CE4E5B9
        z = (z xor (z ushr 27)) * -0x6b2fb644ecceee15L // 0x94D049BB133111EB
        return z xor (z ushr 31)
    }

    /** 無號取餘數（Swift 的 UInt64 %）。 */
    fun nextMod(n: Int): Int = java.lang.Long.remainderUnsigned(next(), n.toLong()).toInt()
}
