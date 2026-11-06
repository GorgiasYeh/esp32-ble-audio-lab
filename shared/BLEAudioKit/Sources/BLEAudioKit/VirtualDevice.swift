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
}

public extension VirtualDeviceTransport {
    func devicePowerChanged(on: Bool) {}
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
        /// 檔案傳輸節流：每 filePumpIntervalMs 送 fileChunksPerPump 個分塊（MTU 185 時約 35 KB/s）。
        public var fileChunksPerPump = 2
        public var filePumpIntervalMs = 10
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

    private struct Transfer {
        var session: UInt32
        var data: Data
        var next: Int
        var end: Int
        var lastPercent: Int
    }

    public weak var transport: VirtualDeviceTransport?
    public var onLog: ((String) -> Void)?
    /// 畫面模型與這次刷新方式（狀態有變才呼叫）。
    public var onUIChange: ((DeviceUI, EPaperRefresh) -> Void)?
    public var onFlash: ((DeviceUI.Flash) -> Void)?

    // MARK: 狀態（唯讀）

    public private(set) var poweredOn = true
    public private(set) var recording: Recording?
    /// 已結束、尚未被 App 刪除的段（模擬 SD 卡）。
    public private(set) var storedRecordings: [Recording] = []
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
    public var transferring: Bool { transfer != nil }
    public var connected: Bool { subscriberCount > 0 }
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
    private var fileTimer: DispatchSourceTimer?

    public init(config: Config = Config(), queue: DispatchQueue) {
        self.config = config
        self.queue = queue
        nextSession = config.firstSession
        source = config.makeSource()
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

    /// 觸控螢幕任意處：待機 → 資訊頁；錄音中 → 標記。
    public func touch() {
        guard poweredOn else { return }
        if recording != nil {
            if let last = lastMarkerAt,
               DispatchTime.now().uptimeNanoseconds - last.uptimeNanoseconds < UInt64(config.markerMinIntervalMs) * 1_000_000 {
                return
            }
            addMarker(source: .device)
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
        guard recording == nil else { return } // 錄音中短按無作用（防誤觸）
        startRecording(source: .device)
    }

    /// 已判斷好的長按。
    public func longPress() {
        guard poweredOn else { return }
        onFlash?(.ack)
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
        }
        if before == 0, count > 0 { sendStatusSnapshot() }
        if (before == 0) != (count == 0) { render() }
    }

    /// 傳輸層佇列有空位時呼叫，補送背壓佇列。
    public func transportReady() {
        flush()
        pumpFile()
    }

    public func shutdown() {
        cancelTransfer(reason: "關閉")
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
            respond(op, req, .ok, .info(DeviceInfo(capabilities: 0, firmware: config.firmware)))
        case .startRecording:
            guard recording == nil else { return respond(op, req, .invalidState) }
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
        case let .listFiles(start):
            var all = storedRecordings.map(\.entry)
            if let r = recording { all.append(r.entry) }
            let n = DeviceMessage.maxFileEntries(mtu: maxNotify + 3)
            let page = Array(all.dropFirst(Int(start)).prefix(n))
            respond(op, req, .ok, .files(total: UInt16(all.count), startIndex: start, entries: page))
        case let .readFile(session, offset, length):
            if recording?.session == session { return respond(op, req, .invalidState) }
            guard let r = storedRecordings.first(where: { $0.session == session }) else { return respond(op, req, .notFound) }
            guard transfer == nil else { return respond(op, req, .busy) }
            let size = r.fileData.count
            guard Int(offset) <= size else { return respond(op, req, .badParam) }
            let remaining = size - Int(offset)
            let n = length == 0 ? remaining : min(Int(length), remaining)
            respond(op, req, .ok, .readFile(length: UInt32(n)))
            startTransfer(Transfer(session: session, data: r.fileData, next: Int(offset), end: Int(offset) + n,
                                   lastPercent: -1))
        case let .deleteFile(session):
            if recording?.session == session { return respond(op, req, .invalidState) }
            guard let i = storedRecordings.firstIndex(where: { $0.session == session }) else { return respond(op, req, .notFound) }
            if transfer?.session == session { cancelTransfer(reason: "刪除") }
            storedRecordings.remove(at: i)
            onLog?("刪除 session=\(session)（App 已確認）")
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
        case .resend, .setFault:
            // P4 實作（補傳、故障注入）
            respond(op, req, .unsupported)
        }
    }

    // MARK: - 錄音

    private func startRecording(source src: ProtocolV2.Source) {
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

    // MARK: - 檔案傳輸

    private var maxNotify: Int { transport?.maxNotifyLength ?? (AudioProtocol.minimumMTU - 3) }

    private func startTransfer(_ t: Transfer) {
        transfer = t
        onLog?("傳檔 session=\(t.session) bytes \(t.next)..<\(t.end)")
        sendStatusSnapshot()
        render()
        if t.next >= t.end { finishTransfer(); return }
        if config.usesTimer {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(config.filePumpIntervalMs))
            timer.setEventHandler { [weak self] in self?.pumpFile() }
            fileTimer = timer
            timer.resume()
        }
    }

    /// 送出下一批檔案分塊。即時音訊優先：音訊背壓佇列有東西時先不送檔案。測試可直接呼叫。
    public func pumpFile() {
        guard var t = transfer, pending.isEmpty, let transport else { return }
        let chunk = max(1, maxNotify - ProtocolV2.fileChunkHeaderSize)
        for _ in 0 ..< config.fileChunksPerPump {
            guard t.next < t.end else { break }
            let n = min(chunk, t.end - t.next)
            let data = FileChunk(session: t.session, offset: UInt32(t.next), data: t.data.subdata(in: t.next ..< t.next + n)).encode()
            guard transport.sendFile(data) else { backpressureEvents += 1; break }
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
        fileTimer?.cancel()
        fileTimer = nil
        transfer = nil
        onLog?("傳檔完成 session=\(t.session)")
        sendStatusSnapshot()
        render()
    }

    private func cancelTransfer(reason: String) {
        guard let t = transfer else { return }
        fileTimer?.cancel()
        fileTimer = nil
        transfer = nil
        onLog?("傳檔中斷 session=\(t.session) 於 \(t.next)（\(reason)）")
        render()
    }

    // MARK: - 開關機

    private func powerOff() {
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
        guard let transport else { return }
        while let next = pending.first {
            if transport.sendAudio(next) {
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
        let usedFrames = storedRecordings.reduce(0) { $0 + $1.frames.count } + (recording?.frames.count ?? 0)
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
        } else if let t = transfer {
            screen = .syncing(percent: t.data.isEmpty ? 100 : min(100, t.next * 100 / t.data.count) / 10 * 10,
                              unsynced: storedRecordings.count)
            led = .syncPulse
        } else if showingInfo {
            screen = .info(battery: config.batteryPercent, freeMinutes: freeMinutes, firmware: config.firmware,
                           name: config.name)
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
        let refresh = refreshPolicy.next(forceFull: forceFull || !poweredOn)
        onUIChange?(ui, refresh)
    }

    private static func minute(_ d: Date?) -> Int? { d.map { Int($0.timeIntervalSince1970 / 60) } }
}
