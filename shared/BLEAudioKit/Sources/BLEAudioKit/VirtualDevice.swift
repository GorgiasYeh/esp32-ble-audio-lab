import Foundation

/// 虛擬裝置對外送資料的出口（GATT notify）。由 LoopbackLink 或 mac-sim 的 CBPeripheralManager 轉接實作。
public protocol VirtualDeviceTransport: AnyObject {
    /// 送出 Audio notify。回傳 false 代表傳送佇列滿，稍後會收到 `transportReady()`。
    func sendAudio(_ data: Data) -> Bool
    func sendStatus(_ data: Data)
    /// 送出 File notify（檔案分塊）。回傳 false 代表傳送佇列滿。
    func sendFile(_ data: Data) -> Bool
    /// 一個 notify 最多幾 bytes（MTU − 3）。
    var maxNotifyLength: Int { get }
    /// 裝置開關機（關機時應中斷連線、停止廣播）。
    func devicePowerChanged(on: Bool)
    /// 故障注入：裝置主動中斷連線（傳輸層之後照常自動重連）。
    func dropConnection(reason: String)
}

public extension VirtualDeviceTransport {
    func devicePowerChanged(on: Bool) {}
    func dropConnection(reason: String) {}
    var maxNotifyLength: Int { AudioProtocol.minimumMTU - 3 }
}

/// 與傳輸無關的裝置邏輯（協定 v0.2）：錄音狀態機、PWR 鍵與觸控、LED / 畫面模型、
/// Control 指令與回應、即時串流與背壓、檔案列表 / 讀取 / 刪除（模擬 SD 卡）。韌體要實作相同行為
/// （規格：docs/research/ble-gatt.md、docs/research/device-ux.md）。
/// 所有方法都必須在建立時傳入的 queue 上呼叫。
public final class VirtualDevice {
    public struct Config {
        public var firmware = "virtual-0.2"
        public var name = "VirtualDevice"
        /// 背壓佇列上限（超過就丟最舊的，計入 droppedLocal）。預設 60 秒。
        public var pendingLimit = 3000
        /// false 時不啟動 20 ms 計時器，由測試呼叫 `tick()`。
        public var usesTimer = true
        public var shortPressMaxMs = 1000
        public var longPressMs = 1500
        public var infoPageSeconds = 10.0
        public var markerMinIntervalMs = 1000
        public var batteryPercent = 87
        /// 模擬 SD 卡可錄的總分鐘數。
        public var storageMinutes = 600
        public var firstSession: UInt32 = 1
        /// 已同步保留（ADR 0010）：可錄分鐘數低於這個值時，從最舊的已同步段開始刪（預設 60 分鐘）。
        public var minFreeMinutes = 60
        /// 已同步保留段數上限（滿了先刪最舊的）。
        public var maxKeptFiles = 200
        /// 檔案傳輸節流：每 filePumpIntervalMs 送 fileChunksPerPump 個分塊（MTU 185 時約 35 KB/s）。
        public var fileChunksPerPump = 2
        public var filePumpIntervalMs = 10
        /// 故障注入的亂數種子（0 = 每次不同）。測試用固定種子重現。
        public var faultSeed: UInt64 = 0
        public var makeSource: () -> AudioSource = { ToneSource() }
        /// 每段重新建立編碼器。Opus 不可用時退回假資料。
        public var makeEncoder: () -> FrameEncoder = {
            (try? OpusEncoder(bitrate: 24000)) ?? FakeEncoder()
        }

        public init() {}
    }

    public struct Recording: Equatable {
        public var session: UInt32
        public var startUnix: UInt32
        public var frames: [Data]
        public var markers: [UInt32]
        /// 結束時產生的 `.baf` 內容（錄音中為空）。
        public var fileData = Data()
        public var crc32: UInt32 = 0

        var entry: FileEntry {
            let size = fileData.isEmpty
                ? RecordingFileHeader.size + frames.reduce(0) { $0 + 1 + $1.count } : fileData.count
            return FileEntry(session: session, startUnix: startUnix, frames: UInt32(frames.count), size: UInt32(size),
                             crc32: crc32, markers: UInt16(markers.count), recording: fileData.isEmpty)
        }
    }

    /// 觸控分區（電子紙 x 座標三等分，ADR 0010）。
    public enum TouchZone { case left, center, right }

    /// 給宿主的試聽指令（韌體是 ops.play_start / play_pause / play_stop）。
    public enum Playback: Equatable {
        /// 開始播放這些 Opus frame（播放中再送 = 換段，舊的立刻停、不回報播完）。播完呼叫 `playFinished(token:)`。
        case start(token: Int, session: UInt32, frames: [Data])
        case pause(Bool)
        case stop
    }

    private struct Player {
        var session: UInt32
        var paused = false
        var token: Int
    }

    private struct Transfer {
        var session: UInt32
        var data: Data
        var next: Int
        var end: Int
        var lastPercent: Int
    }

    /// 進行中的補傳：`frames[i]` 是 seq = firstSeq + i 的 frame。
    private struct ResendJob {
        var session: UInt32
        var firstSeq: UInt32
        var frames: [Data]
        var next = 0
    }

    /// 故障注入設定（setFault，只有虛擬裝置）。
    public struct Fault: Equatable {
        /// Audio / File notify 每千個丟幾個（假裝送出、其實沒送）。Status 不丟，指令與回應保持可靠。
        public var dropPermille: UInt16 = 0
        /// 連上後約這麼久（隨機 0.5–1.5 倍）主動斷線；0 = 不斷。每次重連都重新計時。
        public var disconnectAfterMs: UInt32 = 0
        /// 降速：每次送出有這個百分比的機率遇到「傳送佇列滿」（背壓），實際吞吐量約剩 (100 − N)%。
        public var throttlePercent: UInt8 = 0

        public init(dropPermille: UInt16 = 0, disconnectAfterMs: UInt32 = 0, throttlePercent: UInt8 = 0) {
            self.dropPermille = dropPermille
            self.disconnectAfterMs = disconnectAfterMs
            self.throttlePercent = throttlePercent
        }

        public var isActive: Bool { dropPermille > 0 || disconnectAfterMs > 0 || throttlePercent > 0 }
    }

    public weak var transport: VirtualDeviceTransport?
    public var onLog: ((String) -> Void)?
    /// 畫面模型與這次刷新方式（狀態有變才呼叫）。
    public var onUIChange: ((DeviceUI, EPaperRefresh) -> Void)?
    public var onFlash: ((DeviceUI.Flash) -> Void)?
    /// App 送了 unpair（ADR 0012）：回應已送出，傳輸層接著斷線。
    public var onUnpair: (() -> Void)?
    /// 本機試聽（ADR 0010）：宿主解碼 Opus 後從喇叭播出。
    public var onPlayback: ((Playback) -> Void)?

    // MARK: 狀態（唯讀）

    public private(set) var poweredOn = true
    public private(set) var recording: Recording?
    /// 已結束、尚未被 App 刪除的段（模擬 SD 卡）。
    public private(set) var storedRecordings: [Recording] = []
    /// App 已 deleteFile 的段：標為已同步、保留供試聽，App 看不到（ADR 0010）。依 session 遞增。
    public private(set) var keptRecordings: [Recording] = []
    public private(set) var subscriberCount = 0
    public private(set) var timeOffset: TimeInterval?
    public private(set) var lastSource = ProtocolV2.Source.device
    public private(set) var ui: DeviceUI
    public private(set) var sent: UInt32 = 0
    public private(set) var maxPending = 0
    public private(set) var backpressureEvents = 0
    public private(set) var droppedLocal = 0
    public var pendingCount: Int { pending.count }
    public private(set) var fileBytesSent = 0
    public private(set) var resendFramesSent = 0
    public private(set) var fault = Fault()
    /// 故障注入丟掉的 notify 數（Audio + File）。
    public private(set) var faultDrops = 0
    public private(set) var faultDisconnects = 0
    public var transferring: Bool { transfer != nil }
    public var resending: Bool { resendJob != nil }
    public var connected: Bool { subscriberCount > 0 }
    public var playing: Bool { player != nil }
    public var playingSession: UInt32? { player?.session }
    public var sourceName: String { source.name }

    private let config: Config
    private let queue: DispatchQueue
    private var nextSession: UInt32
    private var source: AudioSource
    private var encoder: FrameEncoder?
    private var timer: DispatchSourceTimer?
    private var pending: [Data] = []
    private var refreshPolicy = EPaperRefreshPolicy()
    private var lastStopDate: Date?
    private var showingInfo = false
    private var infoGeneration = 0
    private var buttonDownAt: DispatchTime?
    private var longPressFired = false
    private var longPressWork: DispatchWorkItem?
    private var lastMarkerAt: DispatchTime?
    private var transfer: Transfer?
    private var resendJob: ResendJob?
    private var bulkTimer: DispatchSourceTimer?
    private var rng: SplitMix64
    private var player: Player?
    private var playToken = 0
    private var faultGeneration = 0

    public init(config: Config = Config(), queue: DispatchQueue) {
        self.config = config
        self.queue = queue
        nextSession = config.firstSession
        source = config.makeSource()
        rng = SplitMix64(seed: config.faultSeed != 0 ? config.faultSeed : UInt64.random(in: 1 ... .max))
        ui = DeviceUI(screen: .idle(unsynced: 0), connected: false, clock: nil,
                      battery: config.batteryPercent, led: .off)
    }

    /// 換音訊來源（下一個 frame 起生效）。
    public func setSource(_ s: AudioSource) {
        source = s
        onLog?("音訊來源：\(s.name)")
    }

    // MARK: - 實體輸入（device-ux.md「按鍵對應」）

    /// PWR 鍵按下 / 放開。短按（放開時 < shortPressMaxMs）與長按（按住滿 longPressMs 當下觸發）由這裡判斷。
    public func setPowerButton(pressed: Bool) {
        if pressed {
            guard buttonDownAt == nil else { return }
            buttonDownAt = .now()
            longPressFired = false
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.buttonDownAt != nil else { return }
                self.longPressFired = true
                self.longPress()
            }
            longPressWork = work
            queue.asyncAfter(deadline: .now() + .milliseconds(config.longPressMs), execute: work)
        } else {
            guard let down = buttonDownAt else { return }
            buttonDownAt = nil
            longPressWork?.cancel()
            longPressWork = nil
            let heldMs = (DispatchTime.now().uptimeNanoseconds - down.uptimeNanoseconds) / 1_000_000
            if !longPressFired, heldMs < config.shortPressMaxMs { shortPress() }
        }
    }

    /// 觸控螢幕：待機 → 資訊頁；資訊頁 → 播放最近一段；錄音中 → 標記；
    /// 播放中 → 左 = 上一段（較新）、中 = 暫停 / 繼續、右 = 下一段（較舊）。
    public func touch(zone: TouchZone = .center) {
        guard poweredOn else { return }
        if player != nil {
            switch zone {
            case .left: skip(older: false)
            case .right: skip(older: true)
            case .center: togglePause()
            }
        } else if recording != nil {
            if let last = lastMarkerAt,
               DispatchTime.now().uptimeNanoseconds - last.uptimeNanoseconds < UInt64(config.markerMinIntervalMs) * 1_000_000 {
                return
            }
            addMarker(source: .device)
        } else if showingInfo, let s = latest {
            startPlayback(s)
        } else {
            showingInfo = true
            infoGeneration += 1
            let gen = infoGeneration
            render()
            queue.asyncAfter(deadline: .now() + config.infoPageSeconds) { [weak self] in
                guard let self, self.infoGeneration == gen, self.showingInfo else { return }
                self.showingInfo = false
                self.render()
            }
        }
    }

    /// 已判斷好的短按（不經按住計時）。mac-sim 的 --autostart 與測試用。
    public func shortPress() {
        if !poweredOn { powerOn(); return }
        if player != nil { stopPlayback(reason: "PWR 退出"); return } // 退出播放器，不順便開始錄音
        guard recording == nil else { return } // 錄音中短按無作用（防誤觸）
        startRecording(source: .device)
    }

    /// 已判斷好的長按。
    public func longPress() {
        guard poweredOn else { return }
        onFlash?(.ack)
        if player != nil { stopPlayback(reason: "PWR 長按退出"); return } // 退出播放器，不關機
        if recording != nil { stopRecording(source: .device, reason: .user) }
        else { powerOff() }
    }

    // MARK: - 傳輸層事件

    public func subscriberCountChanged(_ count: Int) {
        let before = subscriberCount
        subscriberCount = count
        if count == 0 {
            pending.removeAll()
            cancelTransfer(reason: "斷線")
            cancelResend(reason: "斷線")
            faultGeneration += 1
        }
        if before == 0, count > 0 {
            sendStatusSnapshot()
            scheduleFaultDisconnect()
        }
        if (before == 0) != (count == 0) { render() }
    }

    /// 傳輸層佇列有空位時呼叫，補送背壓佇列。
    public func transportReady() {
        flush()
        pumpFile()
    }

    public func shutdown() {
        cancelTransfer(reason: "關閉")
        cancelResend(reason: "關閉")
        faultGeneration += 1
        stopPlayback(reason: "結束")
        if recording != nil { stopRecording(source: .device, reason: .user) }
        stopTimer()
    }

    // MARK: - Control

    public func handleControl(_ data: Data) {
        guard poweredOn else { return }
        switch Command.decode(data) {
        case let .failure(err):
            switch err {
            case .tooShort:
                sendMessage(.response(.init(rawOpcode: data.first ?? 0, reqID: 0, result: .badParam)))
            case let .unknownOpcode(op, req):
                onLog?(String(format: "Control：未知 opcode 0x%02X", op))
                sendMessage(.response(.init(rawOpcode: op, reqID: req, result: .unknownOpcode)))
            case let .badParam(op, req): respond(op, req, .badParam)
            }
        case let .success((req, cmd)):
            handle(cmd, req)
        }
    }

    private func handle(_ cmd: Command, _ req: UInt8) {
        let op = cmd.opcode
        switch cmd {
        case .getInfo:
            respond(op, req, .ok, .info(DeviceInfo(capabilities: ProtocolV2.Capabilities.faultInjection,
                                                   firmware: config.firmware)))
        case .startRecording:
            guard recording == nil else { return respond(op, req, .invalidState) }
            reclaim()
            guard freeMinutes > 0 else { return respond(op, req, .noSpace) }
            respond(op, req, .ok, .session(nextSession))
            startRecording(source: .app)
        case .stopRecording:
            guard let r = recording else { return respond(op, req, .invalidState) }
            respond(op, req, .ok, .session(r.session))
            stopRecording(source: .app, reason: .user)
        case .getStatus:
            respond(op, req, .ok, .status(snapshot))
        case let .setTime(unix, _):
            timeOffset = TimeInterval(unix) - Date().timeIntervalSince1970
            respond(op, req, .ok)
            render()
        case .addMarker:
            guard recording != nil else { return respond(op, req, .invalidState) }
            respond(op, req, .ok)
            addMarker(source: .app)
        case .unpair:
            // ADR 0012：先回應，再由傳輸層刪除這支手機的綁定並斷線（mac-sim 無法刪除 macOS 的綁定，只能斷線）
            respond(op, req, .ok)
            onUnpair?()
        case let .listFiles(start):
            var all = storedRecordings.map(\.entry)
            if let r = recording { all.append(r.entry) }
            let n = DeviceMessage.maxFileEntries(mtu: maxNotify + 3)
            let page = Array(all.dropFirst(Int(start)).prefix(n))
            respond(op, req, .ok, .files(total: UInt16(all.count), startIndex: start, entries: page))
        case let .readFile(session, offset, length):
            if recording?.session == session { return respond(op, req, .invalidState) }
            guard let r = storedRecordings.first(where: { $0.session == session }) else { return respond(op, req, .notFound) }
            let size = r.fileData.count
            guard Int(offset) <= size else { return respond(op, req, .badParam) }
            let remaining = size - Int(offset)
            let n = length == 0 ? remaining : min(Int(length), remaining)
            respond(op, req, .ok, .readFile(length: UInt32(n)))
            // 新的 readFile 取代進行中的傳檔（App 發現缺塊時立刻從缺的地方重讀，ADR 0006）。
            if let old = transfer { stopTransfer(); onLog?("傳檔改從 \(offset) 重讀 session=\(session)（原本在 \(old.next)）") }
            startTransfer(Transfer(session: session, data: r.fileData, next: Int(offset), end: Int(offset) + n,
                                   lastPercent: -1))
        case let .deleteFile(session):
            if recording?.session == session { return respond(op, req, .invalidState) }
            guard let i = storedRecordings.firstIndex(where: { $0.session == session }) else { return respond(op, req, .notFound) }
            if transfer?.session == session { cancelTransfer(reason: "刪除") }
            if resendJob?.session == session { cancelResend(reason: "刪除") }
            addKept(storedRecordings.remove(at: i))
            onLog?("刪除 session=\(session)（App 已確認；保留供試聽）")
            respond(op, req, .ok)
            sendStatusSnapshot()
            render()
        case let .getMarkers(session, start):
            let markers: [UInt32]
            if recording?.session == session { markers = recording!.markers }
            else if let r = storedRecordings.first(where: { $0.session == session }) { markers = r.markers }
            else { return respond(op, req, .notFound) }
            let n = DeviceMessage.maxMarkerFrames(mtu: maxNotify + 3)
            respond(op, req, .ok, .markers(total: UInt16(markers.count), startIndex: start,
                                          frames: Array(markers.dropFirst(Int(start)).prefix(n))))
        case let .resend(session, from, to):
            let frames: [Data]
            if recording?.session == session { frames = recording!.frames }
            else if let r = storedRecordings.first(where: { $0.session == session }) { frames = r.frames }
            else { return respond(op, req, .notFound) }
            guard to < UInt32(frames.count) else { return respond(op, req, .badParam) }
            respond(op, req, .ok)
            // 新的 resend 取代進行中的（App 一次只等一個範圍）。
            resendJob = ResendJob(session: session, firstSeq: from, frames: Array(frames[Int(from) ... Int(to)]))
            startBulkTimer()
            pump()
        case let .setFault(drop, ms, throttle):
            fault = Fault(dropPermille: drop, disconnectAfterMs: ms, throttlePercent: throttle)
            onLog?("故障注入：掉包 \(drop)‰、斷線 \(ms) ms、降速 \(throttle)%")
            respond(op, req, .ok)
            scheduleFaultDisconnect()
        }
    }

    // MARK: - 錄音

    private func startRecording(source src: ProtocolV2.Source) {
        stopPlayback(reason: "開始錄音") // 喇叭聲會被麥克風收進去
        reclaim()
        let session = nextSession
        nextSession &+= 1
        let start = UInt32(clamping: Int(deviceNow?.timeIntervalSince1970 ?? 0))
        recording = Recording(session: session, startUnix: start, frames: [], markers: [])
        lastSource = src
        showingInfo = false
        encoder = config.makeEncoder()
        pending.removeAll()
        onLog?("開始錄音 session=\(session)（來源：\(src)，音訊：\(source.name)）")
        sendMessage(.sessionStarted(session: session, startUnix: start, source: src))
        sendStatusSnapshot()
        render()
        if config.usesTimer { startTimer() }
    }

    private func stopRecording(source src: ProtocolV2.Source, reason: ProtocolV2.StopReason) {
        guard recording != nil else { return }
        stopTimer()
        // 最後一包（flags bit2）：把停止當下這 20 ms 編進去。
        encodeAndSend(final: true)
        guard var r = recording else { return }
        recording = nil
        r.fileData = BAF.encode(header: RecordingFileHeader(session: r.session, startUnix: r.startUnix), frames: r.frames)
        r.crc32 = CRC32.checksum(r.fileData)
        storedRecordings.append(r)
        reclaim()
        lastSource = src
        lastStopDate = deviceNow ?? Date()
        onLog?("停止錄音 session=\(r.session)，\(r.frames.count) frames，標記 \(r.markers.count)（來源：\(src)）")
        sendMessage(.sessionStopped(session: r.session, frames: UInt32(r.frames.count), reason: reason, source: src))
        sendStatusSnapshot()
        render()
    }

    private func addMarker(source src: ProtocolV2.Source) {
        guard var r = recording else { return }
        let frame = UInt32(r.frames.count)
        r.markers.append(frame)
        recording = r
        lastMarkerAt = .now()
        onFlash?(.marker)
        sendMessage(.marker(session: r.session, frame: frame, index: UInt16(r.markers.count), source: src))
        render()
    }

    /// 每 20 ms：取一個 frame 的 PCM → 編碼 → 存檔 → 有人訂閱就送出。測試可直接呼叫。
    public func tick() {
        guard recording != nil else { return }
        encodeAndSend(final: false)
        // 每分鐘：更新畫面（時長以分鐘顯示）並送一次狀態快照。
        if let r = recording, r.frames.count > 0, r.frames.count % (60_000 / ProtocolV2.frameMs) == 0 {
            sendStatusSnapshot()
            render()
        }
    }

    private func encodeAndSend(final: Bool) {
        guard var r = recording, let encoder else { return }
        let frames = encoder.encode(source.nextFrame())
        guard !frames.isEmpty || final else { return }
        let seq = UInt32(r.frames.count)
        r.frames += frames
        recording = r
        guard connected else { return }
        var flags: UInt8 = 0
        if seq == 0 { flags |= ProtocolV2.StreamFlags.sessionStart }
        if final { flags |= ProtocolV2.StreamFlags.sessionEnd }
        enqueue(StreamPacket(session: r.session, seq: seq, flags: flags, frames: frames).encode())
    }

    // MARK: - 補傳（F4）

    /// 送出下一批補傳封包（flags bit0）。每包塞滿 MTU 能放的 frame。
    private func pumpResend(budget: inout Int) {
        guard var job = resendJob else { return }
        let limit = maxNotify
        while budget > 0, job.next < job.frames.count {
            var batch: [Data] = []
            var size = ProtocolV2.streamHeaderSize
            while job.next + batch.count < job.frames.count, batch.count < 255 {
                let f = job.frames[job.next + batch.count]
                guard size + 1 + f.count <= limit || batch.isEmpty else { break }
                batch.append(f)
                size += 1 + f.count
            }
            let packet = StreamPacket(session: job.session, seq: job.firstSeq + UInt32(job.next),
                                      flags: ProtocolV2.StreamFlags.resend, frames: batch)
            guard emitAudio(packet.encode()) else { backpressureEvents += 1; budget = 0; break }
            job.next += batch.count
            resendFramesSent += batch.count
            budget -= 1
        }
        if job.next >= job.frames.count {
            resendJob = nil
            onLog?("補傳完成 session=\(job.session) seq \(job.firstSeq)...\(job.firstSeq + UInt32(job.frames.count) - 1)")
        } else {
            resendJob = job
        }
    }

    private func cancelResend(reason: String) {
        guard let job = resendJob else { return }
        resendJob = nil
        onLog?("補傳中斷 session=\(job.session)（\(reason)）")
    }

    // MARK: - 故障注入（F7）

    /// 經過故障注入的 Audio notify。回傳 false = 背壓（降速）；被「丟掉」的也回 true（裝置以為送出了）。
    private func emitAudio(_ data: Data) -> Bool {
        guard let transport else { return false }
        if throttled() { return false }
        if dropped() { return true }
        return transport.sendAudio(data)
    }

    private func emitFile(_ data: Data) -> Bool {
        guard let transport else { return false }
        if throttled() { return false }
        if dropped() { return true }
        return transport.sendFile(data)
    }

    private func throttled() -> Bool {
        fault.throttlePercent > 0 && rng.next() % 100 < UInt64(fault.throttlePercent)
    }

    private func dropped() -> Bool {
        guard fault.dropPermille > 0, rng.next() % 1000 < UInt64(fault.dropPermille) else { return false }
        faultDrops += 1
        return true
    }

    private func scheduleFaultDisconnect() {
        faultGeneration += 1
        guard connected, fault.disconnectAfterMs > 0 else { return }
        let gen = faultGeneration
        let base = Double(fault.disconnectAfterMs)
        let ms = Int(base * (0.5 + Double(rng.next() % 1000) / 1000))
        queue.asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in
            guard let self, self.faultGeneration == gen, self.connected else { return }
            self.faultDisconnects += 1
            self.onLog?("故障注入：主動斷線（連上 \(ms) ms 後）")
            self.transport?.dropConnection(reason: "fault")
        }
    }

    // MARK: - 檔案傳輸

    private var maxNotify: Int { transport?.maxNotifyLength ?? (AudioProtocol.minimumMTU - 3) }

    private func startTransfer(_ t: Transfer) {
        transfer = t
        onLog?("傳檔 session=\(t.session) bytes \(t.next)..<\(t.end)")
        sendStatusSnapshot()
        render()
        if t.next >= t.end { finishTransfer(); return }
        startBulkTimer()
    }

    /// 補傳與傳檔共用的計時器：每 filePumpIntervalMs 送 fileChunksPerPump 個 notify。
    private func startBulkTimer() {
        guard config.usesTimer, bulkTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(config.filePumpIntervalMs))
        timer.setEventHandler { [weak self] in self?.pump() }
        bulkTimer = timer
        timer.resume()
    }

    private func stopBulkTimerIfIdle() {
        guard transfer == nil, resendJob == nil else { return }
        bulkTimer?.cancel()
        bulkTimer = nil
    }

    /// 送出下一批補傳封包與檔案分塊。測試可直接呼叫。
    public func pumpFile() { pump() }

    /// 優先順序：即時音訊 > 補傳 > 檔案。即時音訊背壓佇列有東西時，先不送其他的。
    private func pump() {
        flush()
        guard pending.isEmpty else { return }
        var budget = config.fileChunksPerPump
        pumpResend(budget: &budget)
        pumpFileChunks(budget: budget)
        stopBulkTimerIfIdle()
    }

    private func pumpFileChunks(budget: Int) {
        guard var t = transfer, budget > 0 else { return }
        let chunk = max(1, maxNotify - ProtocolV2.fileChunkHeaderSize)
        for _ in 0 ..< budget {
            guard t.next < t.end else { break }
            let n = min(chunk, t.end - t.next)
            let data = FileChunk(session: t.session, offset: UInt32(t.next), data: t.data.subdata(in: t.next ..< t.next + n)).encode()
            guard emitFile(data) else { backpressureEvents += 1; break }
            t.next += n
            fileBytesSent += n
        }
        let percent = t.data.isEmpty ? 100 : t.next * 100 / t.data.count
        let redraw = percent / 10 != t.lastPercent / 10
        t.lastPercent = percent
        transfer = t
        if t.next >= t.end { finishTransfer() } else if redraw { render() }
    }

    private func finishTransfer() {
        guard let t = transfer else { return }
        stopTransfer()
        onLog?("傳檔完成 session=\(t.session)")
        sendStatusSnapshot() // syncing = 0：App 若還沒收滿（最後幾塊遺失）可立刻重讀
        render()
    }

    private func cancelTransfer(reason: String) {
        guard let t = transfer else { return }
        stopTransfer()
        onLog?("傳檔中斷 session=\(t.session) 於 \(t.next)（\(reason)）")
        render()
    }

    private func stopTransfer() {
        transfer = nil
        stopBulkTimerIfIdle()
    }

    // MARK: - 本機試聽（ADR 0010）

    /// 播放清單 = 未同步 + 已同步保留，依 session 由新到舊。不另存清單，每次用 session 找相鄰的一段。
    private var playable: [Recording] {
        (storedRecordings + keptRecordings).filter { !$0.frames.isEmpty }.sorted { $0.session > $1.session }
    }

    private var latest: Recording? { playable.first }

    private func startPlayback(_ r: Recording) {
        guard recording == nil else { return }
        showingInfo = false
        playToken += 1
        player = Player(session: r.session, token: playToken)
        onLog?("播放 session=\(r.session)（\(r.frames.count) frames）")
        onPlayback?(.start(token: playToken, session: r.session, frames: r.frames))
        render()
    }

    private func stopPlayback(reason: String) {
        guard let p = player else { return }
        player = nil
        onPlayback?(.stop)
        onLog?("停止播放 session=\(p.session)（\(reason)）")
        render()
    }

    private func togglePause() {
        guard var p = player else { return }
        p.paused.toggle()
        player = p
        onPlayback?(.pause(p.paused))
        onLog?("\(p.paused ? "暫停" : "繼續") session=\(p.session)")
        render()
    }

    /// 換段：上一段（較新）到頂就從頭重播這段；下一段（較舊）到底就不動。暫停中換段會直接播。
    private func skip(older: Bool) {
        guard let cur = player?.session else { return }
        let list = playable
        let target = older ? list.first { $0.session < cur } : (list.last { $0.session > cur } ?? list.first { $0.session == cur })
        guard let target else { return }
        onLog?(older ? "下一段" : "上一段")
        startPlayback(target)
    }

    /// 宿主播完（不是被 stop 停掉）時呼叫；token 對不上的丟掉（換段時舊段剛好也播完）。自動接下一段，最舊的播完回待機。
    public func playFinished(token: Int) {
        guard let p = player, p.token == token else { return }
        onLog?("播放完畢 session=\(p.session)")
        if let next = playable.first(where: { $0.session < p.session }) {
            startPlayback(next)
        } else {
            player = nil
            onLog?("全部播完")
            render()
        }
    }

    /// 加進已同步保留（保持 session 遞增）；滿了先刪最舊的。
    private func addKept(_ r: Recording) {
        if keptRecordings.count >= config.maxKeptFiles, let i = oldestReclaimable { dropKept(i, why: "保留段數已滿") }
        let at = keptRecordings.firstIndex { $0.session > r.session } ?? keptRecordings.count
        keptRecordings.insert(r, at: at)
    }

    /// 空間不夠時從最舊的已同步段開始刪（正在播的那段不刪）。
    private func reclaim() {
        while freeMinutes < config.minFreeMinutes, let i = oldestReclaimable { dropKept(i, why: "空間不足") }
    }

    private var oldestReclaimable: Int? { keptRecordings.firstIndex { $0.session != player?.session } }

    private func dropKept(_ i: Int, why: String) {
        let r = keptRecordings.remove(at: i)
        onLog?("回收已同步 session=\(r.session)（\(why)）")
    }

    // MARK: - 開關機

    private func powerOff() {
        stopPlayback(reason: "關機")
        stopTimer()
        showingInfo = false
        poweredOn = false
        onLog?("關機")
        render(forceFull: true)
        transport?.devicePowerChanged(on: false)
    }

    private func powerOn() {
        poweredOn = true
        onLog?("開機")
        render(forceFull: true)
        transport?.devicePowerChanged(on: true)
    }

    // MARK: - 串流與背壓

    private func enqueue(_ packet: Data) {
        if pending.count >= config.pendingLimit {
            pending.removeFirst()
            droppedLocal += 1
        }
        pending.append(packet)
        maxPending = max(maxPending, pending.count)
        flush()
    }

    /// 背壓時暫存、不跳 seq，App 看到的缺口才是傳輸層造成的真缺口。
    private func flush() {
        guard transport != nil else { return }
        while let next = pending.first {
            if emitAudio(next) {
                pending.removeFirst()
                sent &+= 1
            } else {
                backpressureEvents += 1
                return
            }
        }
    }

    private func startTimer() {
        stopTimer()
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now() + .milliseconds(ProtocolV2.frameMs),
                   repeating: .milliseconds(ProtocolV2.frameMs), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    // MARK: - Status

    public var snapshot: StatusSnapshot {
        StatusSnapshot(
            state: recording == nil ? .idle : .recording,
            session: recording?.session ?? 0,
            frames: UInt32(recording?.frames.count ?? 0),
            markers: UInt16(recording?.markers.count ?? 0),
            batteryPercent: UInt8(config.batteryPercent),
            timeValid: timeOffset != nil,
            syncing: transfer != nil,
            freeMinutes: UInt16(clamping: freeMinutes),
            unsyncedFiles: UInt16(storedRecordings.count),
            source: lastSource)
    }

    /// Status 的 Read 值。
    public var statusData: Data { DeviceMessage.status(snapshot).encode() }

    private var freeMinutes: Int {
        let usedFrames = (storedRecordings + keptRecordings).reduce(0) { $0 + $1.frames.count } + (recording?.frames.count ?? 0)
        return max(0, config.storageMinutes - usedFrames * ProtocolV2.frameMs / 60_000)
    }

    private var deviceNow: Date? { timeOffset.map { Date().addingTimeInterval($0) } }

    private func sendStatusSnapshot() { sendMessage(.status(snapshot)) }

    private func respond(_ op: ProtocolV2.Opcode, _ req: UInt8, _ result: ProtocolV2.Result,
                         _ body: DeviceMessage.Body = .none) {
        sendMessage(.response(.init(opcode: op, reqID: req, result: result, body: result == .ok ? body : .none)))
    }

    private func sendMessage(_ m: DeviceMessage) {
        guard connected else { return }
        transport?.sendStatus(m.encode())
    }

    // MARK: - 畫面

    private func render(forceFull: Bool = false) {
        let screen: DeviceUI.Screen
        let led: DeviceUI.LED
        if !poweredOn {
            screen = .off(unsynced: storedRecordings.count, lastRecording: lastStopDate, battery: config.batteryPercent)
            led = .off
        } else if let r = recording {
            screen = .recording(minutes: r.frames.count * ProtocolV2.frameMs / 60_000, markers: r.markers.count,
                                offline: !connected)
            led = connected ? .on : .slowBlink
        } else if let p = player {
            let list = playable
            screen = .playing(session: p.session, index: (list.firstIndex { $0.session == p.session } ?? 0) + 1,
                              total: list.count, paused: p.paused)
            led = .off
        } else if let t = transfer {
            screen = .syncing(percent: t.data.isEmpty ? 100 : min(100, t.next * 100 / t.data.count) / 10 * 10,
                              unsynced: storedRecordings.count)
            led = .syncPulse
        } else if showingInfo {
            screen = .info(battery: config.batteryPercent, freeMinutes: freeMinutes, firmware: config.firmware,
                           name: config.name, canPlay: latest != nil)
            led = .off
        } else {
            screen = .idle(unsynced: storedRecordings.count)
            led = .off
        }
        let new = DeviceUI(screen: screen, connected: connected, clock: deviceNow, battery: config.batteryPercent, led: led)
        // 時間只顯示到分鐘：只有分鐘變了才算畫面變化。
        let sameMinute = Self.minute(new.clock) == Self.minute(ui.clock)
        var compare = new
        if sameMinute { compare.clock = ui.clock }
        guard compare != ui || forceFull else { return }
        ui = new
        let refresh = refreshPolicy.next(forceFull: forceFull || !poweredOn, deferFull: player != nil)
        onUIChange?(ui, refresh)
    }

    private static func minute(_ d: Date?) -> Int? { d.map { Int($0.timeIntervalSince1970 / 60) } }
}

/// 小而快、可設定種子的亂數產生器（故障注入可重現）。
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
