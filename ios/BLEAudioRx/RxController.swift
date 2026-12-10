@preconcurrency import BLEAudioKit
import CallKit
import Foundation
import UIKit

/// 畫面顯示用的快照（主執行緒）。
struct RxSnapshot {
    var linkKind = LinkKind.virtual
    var connection = LinkState.idle.label
    var linkReady = false
    var peripheralName = ""
    var mtu = 0
    var disconnects = 0
    // 配對（ADR 0012）
    var setupDevice: String?        // AccessorySetupKit 設定好的裝置名稱；nil = 尚未設定（開發模式掃描）
    var pairingLost = false         // 裝置那邊已清掉這支手機（例如裝置重置）
    var pairingFailed = false       // 加密 / 認證失敗（裝置不在可配對狀態、或使用者拒絕）
    var unpairing = false
    // 裝置（以裝置為準，ADR 0003）
    var device: StatusSnapshot?
    var deviceInfo: DeviceInfo?
    var lastError: String?
    var lastWarning: String?
    // 本次接收
    var liveFile: RecordingMeta?
    // 檔案同步（P3）
    var syncPhase = "閒置"
    var syncFraction: Double?
    var syncFiles = ""
    var syncCompleted = 0
    var syncResumed = 0
    var syncCRCFailures = 0
    var syncLast: String?
    var syncRereads = 0
    // 補傳（P4）
    var resendRequests = 0
    var resendInFlight: String?
    var recoveredFrames: UInt64 = 0
    // 故障注入（P4，只有虛擬裝置）
    var faultSupported = false
    var fault = VirtualDevice.Fault()
    // 協定自我測試（F8）
    var selfTestRunning = false
    var selfTestChecks: [ProtocolSelfTest.Check] = []
    var selfTestSummary: String?
    var selfTestReport: URL?
    // 統計
    var received: UInt64 = 0
    var receivedFrames: UInt64 = 0
    var lost: UInt64 = 0
    var duplicates: UInt64 = 0
    var outOfOrder: UInt64 = 0
    var maxGap: UInt32 = 0
    var segments: UInt64 = 0
    var lastSeq: UInt32?
    var kBps1s: Double = 0
    var kBpsAvg: Double = 0
    // 系統
    var appState = "active"
    var callState = "none"
    var logFile = ""
}

/// App 端邏輯（協定 v0.2）：透過 `DeviceLink` 送指令、收狀態與事件、把即時串流存成 `.baf`、統計並寫 log。
/// 不知道底下是哪種傳輸；所有事件都在 `queue` 上處理。
/// 狀態只在 `queue` 上讀寫（序列化），所以標為 @unchecked Sendable。
final class RxController: NSObject, ObservableObject, @unchecked Sendable {
    @Published private(set) var snapshot = RxSnapshot()
    /// 虛擬裝置的電子紙 / LED / 按鍵（只有虛擬裝置時有內容）。
    let panel: VirtualPanelModel
    /// 虛擬裝置的喇叭（本機試聽，ADR 0010）。
    private let virtualSpeaker: VirtualSpeaker
    let store: RecordingStore
    /// 逐字稿與摘要（ADR 0016）。
    let notes: NotesStore

    private let queue = DispatchQueue(label: "ble-audio-rx.controller")
    private var link: DeviceLink!
    private var virtualLink: LoopbackLink?
    private var bleLink: BLELink?

    private var stats = StatsTracker()
    private var logger = StatsLogger()
    private var context = LogContext()
    private let recorder = LiveRecorder()
    /// 裝置 → App 讀檔同步；收到一半的檔案放在 incoming/，可續傳。
    private let sync = FileSyncClient(partialDirectory: RecordingStore.directory.appendingPathComponent("incoming"))
    private var syncProgress: FileSyncClient.Progress?
    private var syncLast: String?
    /// 即時串流的缺口補傳（F4）。
    private let resend = ResendClient()
    private var fault = VirtualDevice.Fault()
    /// 執行中的自我測試：期間所有 notify 都交給它，App 平常的存檔 / 同步 / 補傳暫停（避免把測試錄音存下來或同步刪掉）。
    private var selfTest: ProtocolSelfTest?
    private var selfTestChecks: [ProtocolSelfTest.Check] = []
    private var selfTestSummary: String?
    private var selfTestReport: URL?
    private var lastAutoSync = Date.distantPast
    private var disconnects = 0
    private var device: StatusSnapshot?
    private var deviceInfo: DeviceInfo?
    private var lastError: String?
    private var lastWarning: String?
    private var initialSource = VirtualSourceKind.speech
    // 配對（ADR 0012），queue 上讀寫
    private var setupID: UUID?
    private var setupName: String?
    private var pairingLost = false
    private var pairingFailed = false
    private var unpairReq: UInt8?
    private var unpairFinishing = false
    /// 首次設定 / 移除裝置（主執行緒）。
    @MainActor let setup = AccessorySetup()

    private var nextReqID: UInt8 = 1
    private var pendingRequests: [UInt8: (op: ProtocolV2.Opcode, sent: Date)] = [:]

    private var windowBytes: UInt64 = 0
    private var windowStart = Date()
    private var kBps1s: Double = 0
    private var statsStart = Date()
    private var lastLogRow = Date.distantPast
    private var tickTimer: DispatchSourceTimer?
    private let callObserver = CXCallObserver()

    private static let linkKindKey = "linkKind"
    private static let sourceKey = "virtualSource"

    /// 模擬器沒有藍牙，預設用虛擬裝置；實機預設 BLE。
    static var defaultLinkKind: LinkKind {
        #if targetEnvironment(simulator)
        return .virtual
        #else
        return .ble
        #endif
    }

    @MainActor
    override init() {
        let saved = UserDefaults.standard.string(forKey: Self.linkKindKey).flatMap(LinkKind.init(rawValue:))
        let kind = saved ?? Self.defaultLinkKind
        store = RecordingStore()
        notes = NotesStore()
        panel = VirtualPanelModel()
        virtualSpeaker = VirtualSpeaker()
        panel.sourceKind = VirtualSourceKind(rawValue: UserDefaults.standard.string(forKey: Self.sourceKey) ?? "") ?? .speech
        initialSource = panel.sourceKind
        super.init()
        recorder.onFinish = { [weak self] m in
            self?.logEvent("file_closed", detail: "\(m.fileName) frames=\(m.frames) lost=\(m.lostFrames) complete=\(m.complete)")
            // 錄完自動轉文字（裝置上、免費）；摘要要使用者按按鈕。
            Task { @MainActor in
                self?.store.reload()
                guard m.frames > 0 else { return }
                self?.notes.transcribe(m)
            }
        }
        setUpSync()
        resend.send = { [weak self] cmd in self?.send(cmd) }
        resend.onLog = { [weak self] msg in self?.logEvent("resend", detail: msg) }
        // 在 queue 上建立並設好 delegate，避免 BLELink 的狀態還原回呼早於 delegate 設定。
        // BLELink 必須在 App 啟動時建立才能接手狀態還原。
        queue.sync {
            link = makeLink(kind)
            link.delegate = self
        }
        recorder.deviceName = { [weak self] in self?.link.deviceName ?? "" }  // recorder 只在 queue 上用
        callObserver.setDelegate(self, queue: queue)
        setUpAccessorySetup()
        observeAppState()
        startTicker()
        queue.async {
            self.logEvent("app_launch", detail: "link=\(kind.rawValue)")
            self.publish()
        }
        link.connect()
    }

    private func makeLink(_ kind: LinkKind) -> DeviceLink {
        switch kind {
        case .virtual:
            if virtualLink == nil { virtualLink = makeVirtualLink() }
            return virtualLink!
        case .ble:
            if bleLink == nil {
                bleLink = BLELink(queue: queue)
                bleLink!.scanWithoutTarget = !Self.accessoryOnly
                bleLink!.setTargetIdentifier(setupID)
            }
            return bleLink!
        }
    }

    /// 虛擬裝置：把畫面 / LED 事件接到 panel，panel 的按鍵接回裝置（都經過 queue）。
    private func makeVirtualLink() -> LoopbackLink {
        let l = LoopbackLink(queue: queue)
        let d = l.device
        let panel = self.panel
        let q = queue
        d.setSource(Self.makeSource(initialSource))
        // DispatchQueue.main（而非 Task）保證畫面事件依序抵達。
        d.onUIChange = { ui, refresh in
            DispatchQueue.main.async { MainActor.assumeIsolated { panel.receive(ui, refresh) } }
        }
        d.onFlash = { f in DispatchQueue.main.async { MainActor.assumeIsolated { panel.flash(f) } } }
        d.onLog = { [weak self] msg in self?.logEvent("device_log", detail: msg) }
        let speaker = virtualSpeaker
        d.onPlayback = { cmd in DispatchQueue.main.async { MainActor.assumeIsolated { speaker.handle(cmd) } } }
        let ui = d.ui
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated {
            panel.receive(ui, .full)
            panel.onPower = { pressed in q.async { d.setPowerButton(pressed: pressed) } }
            panel.onTouch = { zone in q.async { d.touch(zone: zone) } }
            speaker.onFinished = { token in q.async { d.playFinished(token: token) } }
            panel.onOutOfRange = { out in l.setOutOfRange(out) }
            panel.onSource = { [weak self] kind in
                UserDefaults.standard.set(kind.rawValue, forKey: Self.sourceKey)
                q.async {
                    d.setSource(Self.makeSource(kind))
                    self?.logEvent("virtual_source", detail: kind.rawValue)
                }
            }
        } }
        return l
    }

    private static func makeSource(_ kind: VirtualSourceKind) -> AudioSource {
        if kind == .speech, let url = Bundle.main.url(forResource: "demo-zh", withExtension: "wav"),
           let s = try? FileSource(url: url) {
            return s
        }
        return ToneSource()
    }

    // MARK: - 使用者操作

    func connect() { link.connect() }
    func disconnect() { link.disconnect() }

    func switchLink(to kind: LinkKind) {
        queue.async {
            guard kind != self.link.kind else { return }
            self.link.disconnect()
            self.link.delegate = nil
            self.link = self.makeLink(kind)
            self.link.delegate = self
            self.device = nil
            self.deviceInfo = nil
            UserDefaults.standard.set(kind.rawValue, forKey: Self.linkKindKey)
            self.logEvent("link_switch", detail: kind.rawValue)
            self.publish()
            self.link.connect()
        }
    }

    // MARK: - 配對（ADR 0012）

    /// Info.plist 沒有 `NSBluetoothAlwaysUsageDescription` = 只用 AccessorySetupKit（Apple 建議的做法）：
    /// App 只看得到使用者在選擇器選過的裝置，掃描不到其他裝置（mac-sim 也要從選擇器新增）。
    static let accessoryOnly = Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") == nil

    @MainActor
    private func setUpAccessorySetup() {
        guard AccessorySetup.isAvailable else { return }
        let setup = self.setup
        setup.onLog = { [weak self] e, d in self?.queue.async { self?.logEvent(e, detail: d) } }
        setup.onChange = { [weak self] id in
            let name = setup.accessory?.displayName
            self?.queue.async {
                guard let self else { return }
                self.setupID = id
                self.setupName = name
                if id != nil { self.pairingLost = false; self.pairingFailed = false }
                self.bleLink?.setTargetIdentifier(id)
                self.publish()
                if id != nil, self.link.kind == .ble { self.link.connect() }
            }
        }
        setup.onPickerClosed = { [weak self] in
            self?.queue.async {
                guard let self, let b = self.bleLink else { return }
                b.resume()
                if self.link === b { b.connect() }
            }
        }
        setup.activate()
    }

    /// AccessorySetupKit 的選擇器要求 App 沒有 CBManager 在運作（App 有藍牙權限時）：
    /// 先暫停 BLELink（釋放 CBCentralManager），再打開選擇器；選擇器關掉後 `onPickerClosed` 恢復。
    @MainActor
    private func showPickerPausingBLE() {
        let setup = self.setup
        queue.async {
            self.bleLink?.suspend()
            self.queue.async {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    MainActor.assumeIsolated { setup.showPicker() }
                }
            }
        }
    }

    /// 首次設定：打開系統的配件選擇器（裝置要在可配對狀態：出廠、或在裝置上選「配對新手機」）。
    @MainActor
    func addDevice() {
        showPickerPausingBLE()
    }

    /// 解除配對：請裝置刪掉這支手機（unpair），再移除 iPhone 這邊的配件與綁定。
    /// 裝置沒連上也照樣清掉 iPhone 這邊（裝置那邊之後用重置清）。
    func unpairDevice() {
        queue.async {
            guard self.unpairReq == nil else { return }
            if self.link.state == .ready {
                let req = self.nextReqID
                self.unpairReq = req
                self.send(.unpair)
                self.publish()
                // 等回應最多 2 秒；裝置刪綁定後會斷線，回應可能來不及送到。
                self.queue.asyncAfter(deadline: .now() + 2) {
                    if self.unpairReq == req { self.finishUnpair(reason: "timeout") }
                }
            } else {
                self.unpairReq = 0
                self.finishUnpair(reason: "offline")
            }
        }
    }

    /// 在 queue 上：停止重連並移除配件。
    private func finishUnpair(reason: String) {
        // 回應與 2 秒逾時都會走到這裡：只做一次（第二次 removeAccessory 會失敗，2026-11-16 實機）
        guard unpairReq != nil, !unpairFinishing else { return }
        unpairFinishing = true
        logEvent("unpair_done", detail: reason)
        link.disconnect()
        device = nil
        deviceInfo = nil
        publish()
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated {
            guard let self else { return }
            let usesASK = AccessorySetup.isAvailable && self.setup.accessory != nil
            self.setup.remove {
                self.queue.async {
                    self.unpairReq = nil
                    self.unpairFinishing = false
                    if !usesASK && self.link.kind == .ble {
                        self.lastWarning = "請到 iPhone「設定 > 藍牙」忘記這台裝置"
                    }
                    self.publish()
                }
            }
        } }
    }

    /// 兩邊配對不一致時的恢復：移除 iPhone 這邊的配件，再打開選擇器重新設定。
    /// 裝置那邊要在可配對狀態（出廠、或在裝置上選「配對新手機」）。
    @MainActor
    func resetSetup() {
        let setup = self.setup
        queue.async {
            self.link.disconnect()
            self.pairingLost = false
            self.pairingFailed = false
            self.logEvent("setup_reset")
            self.publish()
        }
        guard AccessorySetup.isAvailable else { return }
        setup.remove { [weak self] in self?.showPickerPausingBLE() }
    }

    func syncNow() { queue.async { self.startSync(reason: "manual") } }

    /// 協定自我測試（F8）：裝置要在待機、沒有在同步。會錄約 3 秒的測試段，驗完只刪除那一段。
    func runSelfTest() {
        queue.async {
            guard self.selfTest == nil else { return }
            guard self.link.state == .ready else { return self.blockSelfTest("未連線") }
            guard self.device?.state != .recording else { return self.blockSelfTest("裝置錄音中，請先停止") }
            guard self.sync.phase == .idle else { return self.blockSelfTest("正在同步，等同步完成再測") }
            let link = self.link!
            let q = self.queue
            let t = ProtocolSelfTest(send: { data in link.sendControl(data) }, mtu: { q.sync { link.mtu } })
            t.deviceName = link.deviceName
            t.onCheck = { [weak self] c in
                q.async {
                    self?.selfTestChecks.append(c)
                    self?.logEvent("selftest", detail: "\(c.id) \(c.outcome.rawValue) \(c.title)：\(c.detail)")
                    self?.publish()
                }
            }
            self.selfTest = t
            self.selfTestChecks = []
            self.selfTestSummary = nil
            self.selfTestReport = nil
            self.resend.linkDown()
            self.logEvent("selftest_start", detail: "link=\(link.kind.rawValue)")
            self.publish()
            Task {
                let report = await t.run()
                q.async { self.finishSelfTest(report) }
            }
        }
    }

    private func blockSelfTest(_ why: String) {
        selfTestSummary = "無法開始：\(why)"
        publish()
    }

    private func finishSelfTest(_ r: ProtocolSelfTest.Report) {
        selfTest = nil
        selfTestSummary = r.allPassed ? "全數通過（\(r.passed) 項）" : "通過 \(r.passed)、失敗 \(r.failed)、略過 \(r.skipped)"
        let dir = StatsLogger.directory.deletingLastPathComponent().appendingPathComponent("selftest")
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let url = dir.appendingPathComponent("selftest-\(f.string(from: r.startedAt)).md")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try r.markdown.write(to: url, atomically: true, encoding: .utf8)
            selfTestReport = url
        } catch {
            logEvent("selftest_save_failed", detail: "\(error)")
        }
        logEvent("selftest_done", detail: selfTestSummary ?? "")
        // 測試期間沒處理的狀態：重新讀一次，讓畫面與自動同步回到正軌。
        if link.state == .ready { send(.getStatus) }
        publish()
    }

    /// 故障注入（setFault，只有虛擬裝置支援）。裝置記住設定；重連後仍有效。
    func setFault(_ f: VirtualDevice.Fault) {
        queue.async {
            self.fault = f
            self.publish()
        }
        send(.setFault(dropPermille: f.dropPermille, disconnectAfterMs: f.disconnectAfterMs, throttlePercent: f.throttlePercent))
    }

    func startRecording() { send(.startRecording) }
    func stopRecording() { send(.stopRecording) }
    func addMarker() { send(.addMarker) }

    func resetStats() {
        queue.async {
            self.stats.reset()
            self.statsStart = Date()
            self.windowBytes = 0
            self.disconnects = 0
            self.logEvent("reset_stats")
            self.publish()
        }
    }

    func newLogFile() {
        queue.async {
            self.logger = StatsLogger()
            self.logEvent("new_log", detail: "link=\(self.link.kind.rawValue)")
            self.publish()
        }
    }

    // MARK: - Control

    private func send(_ cmd: Command) {
        queue.async {
            guard self.link.state == .ready else {
                self.lastError = "未連線，無法送出指令"
                self.publish()
                return
            }
            let req = self.nextReqID
            self.nextReqID &+= 1
            self.pendingRequests[req] = (cmd.opcode, Date())
            self.lastError = nil
            self.link.sendControl(cmd.encode(reqID: req))
            self.logEvent("cmd", detail: "\(cmd) req=\(req)")
        }
    }

    /// 連上後：確認協定版本 → 對時 → 讀狀態（ble-gatt.md「App 連線後」）。
    private func handshake() {
        pendingRequests.removeAll()
        send(.getInfo)
        let tz = Int16(TimeZone.current.secondsFromGMT() / 60)
        send(.setTime(unix: UInt32(Date().timeIntervalSince1970), tzOffsetMin: tz))
        send(.getStatus)
    }

    private func handleMessage(_ m: DeviceMessage) {
        switch m {
        case let .status(s):
            applyStatus(s)
        case let .response(r):
            let req = pendingRequests.removeValue(forKey: r.reqID)
            let name = r.opcode.map { "\($0)" } ?? String(format: "0x%02X", r.rawOpcode)
            logEvent("response", detail: "\(name) req=\(r.reqID) result=\(r.result)")
            if let op = r.opcode, Self.fileOps.contains(op) {
                sync.handleResponse(r) // 錯誤由同步流程自己處理（重試／略過），不顯示成指令失敗
                break
            }
            if r.opcode == .resend {
                resend.handleResponse(r) // 同上：失敗就等結束後由讀檔補齊
                break
            }
            if r.opcode == .unpair, unpairReq == r.reqID {
                finishUnpair(reason: "\(r.result)")
                break
            }
            if r.result != .ok {
                lastError = "\(Self.label(r.opcode))失敗：\(Self.label(r.result))"
            }
            switch r.body {
            case let .info(i):
                deviceInfo = i
                if i.protoMajor != ProtocolV2.versionMajor || i.protoMinor != ProtocolV2.versionMinor {
                    lastWarning = "裝置協定 v\(i.protoMajor).\(i.protoMinor)，App 是 v\(ProtocolV2.versionMajor).\(ProtocolV2.versionMinor)"
                }
            case let .status(s): applyStatus(s)
            default: break
            }
            _ = req
        case let .sessionStarted(session, startUnix, source):
            logEvent("session_started", detail: "session=\(session) source=\(source)")
            recorder.sessionStarted(session: session, startUnix: startUnix)
        case let .sessionStopped(session, frames, reason, source):
            logEvent("session_stopped", detail: "session=\(session) frames=\(frames) reason=\(reason) source=\(source)")
            recorder.sessionStopped(session: session, frames: frames)
            startSync(reason: "session_stopped")
        case let .marker(session, frame, index, source):
            logEvent("marker", detail: "session=\(session) frame=\(frame) #\(index) source=\(source)")
            recorder.marker(session: session, frame: frame)
        case let .warning(w):
            lastWarning = Self.label(w)
            logEvent("warning", detail: "\(w)")
        }
        publish()
    }

    private func applyStatus(_ s: StatusSnapshot) {
        device = s
        recorder.status(s)
        if !s.syncing { sync.deviceTransferIdle() } // 裝置傳完了但還沒收滿：最後幾塊遺失，立刻重讀
        autoSyncIfNeeded()
    }

    // MARK: - 檔案同步（F5）

    private static let fileOps: Set<ProtocolV2.Opcode> = [.listFiles, .readFile, .deleteFile, .getMarkers]

    private func setUpSync() {
        sync.send = { [weak self] cmd in self?.send(cmd) }
        sync.onLog = { [weak self] msg in
            self?.syncLast = msg
            self?.logEvent("sync", detail: msg)
        }
        sync.onProgress = { [weak self] p in
            guard let self else { return }
            // 讀檔時每個分塊都會回報；只在百分比或階段改變時更新畫面。
            let changed = Self.percent(p) != syncProgress.map(Self.percent) || !Self.samePhase(p.phase, syncProgress?.phase)
            syncProgress = p
            if changed { publish() }
        }
        sync.onPulled = { [weak self] pulled in
            guard let self else { return false }
            do {
                let m = try RecordingMerge.save(pulled, deviceName: link.deviceName)
                logEvent("sync_saved", detail: "\(m.fileName) frames=\(m.frames) markers=\(m.markers.count) crc=\(String(format: "%08X", m.crc32))")
                // 同步回來的是完整檔（補了斷線缺口），逐字稿重轉。
                Task { @MainActor in
                    self.store.reload()
                    self.notes.transcribe(m)
                }
                return true
            } catch {
                logEvent("sync_save_failed", detail: "\(error)")
                return false
            }
        }
    }

    /// 連上後收到狀態、或狀態顯示還有未同步檔案時自動同步（device-ux.md：連上就同步，錄音中也可以）。
    /// 失敗時不要每個狀態封包都重來：至少隔 15 秒。
    private func autoSyncIfNeeded() {
        guard selfTest == nil, let d = device, d.unsyncedFiles > 0, link.state == .ready, sync.phase == .idle,
              Date().timeIntervalSince(lastAutoSync) >= 15 else { return }
        startSync(reason: "unsynced=\(d.unsyncedFiles)")
    }

    private func startSync(reason: String) {
        guard link.state == .ready else { return }
        lastAutoSync = Date()
        logEvent("sync_start", detail: reason)
        sync.start() // 已在同步中：這輪結束後再跑一輪（例如同步中又錄完一段）
    }

    private static func percent(_ p: FileSyncClient.Progress) -> Int {
        if case let .reading(_, r, t) = p.phase, t > 0 { return r * 100 / t }
        return -1
    }

    private static func samePhase(_ a: FileSyncClient.Phase, _ b: FileSyncClient.Phase?) -> Bool {
        switch (a, b) {
        case (.idle, .idle?), (.listing, .listing?): true
        case let (.reading(s1, _, _), .reading(s2, _, _)?): s1 == s2
        case let (.markers(s1), .markers(s2)?), let (.deleting(s1), .deleting(s2)?): s1 == s2
        default: false
        }
    }

    // MARK: - 音訊

    private func handleAudio(_ data: Data) {
        guard let packet = StreamPacket.decode(data) else {
            logEvent("bad_packet", detail: "len=\(data.count)")
            return
        }
        windowBytes += UInt64(data.count)
        if packet.flags & ProtocolV2.StreamFlags.resend != 0 {
            stats.recordResent(packet, byteCount: data.count)
            recorder.handleResent(packet)
            resend.handleResent(packet, assembler: recorder.assembler)
            tick()
            return
        }
        let lostBefore = stats.lost
        stats.record(packet, byteCount: data.count)
        if stats.lost > lostBefore {
            logEvent("gap", detail: "session=\(packet.session) seq=\(packet.seq) missing=\(stats.lost - lostBefore)")
        }
        if recorder.handle(packet) { resend.poll(recorder.assembler) }
        // 背景時計時器可能不跑，靠收包順便寫每秒統計。
        tick()
    }

    /// 每秒更新吞吐量、寫一行 stat、檢查逾時、更新畫面。由計時器與收包觸發（取先到者）。
    private func tick() {
        let now = Date()
        let dt = now.timeIntervalSince(windowStart)
        if dt >= 1 {
            kBps1s = Double(windowBytes) / 1000 / dt
            windowBytes = 0
            windowStart = now
        }
        if now.timeIntervalSince(lastLogRow) >= 1 {
            lastLogRow = now
            for (req, p) in pendingRequests where now.timeIntervalSince(p.sent) > 3 {
                pendingRequests[req] = nil
                lastError = "\(Self.label(p.op))逾時（3 秒沒有回應）"
                logEvent("cmd_timeout", detail: "\(p.op) req=\(req)")
            }
            recorder.periodicSave()
            sync.tick(now: now)
            if selfTest == nil { resend.poll(recorder.assembler, now: now) }
            autoSyncIfNeeded()
            logger.write(event: "stat", context: context, stats: stats, kBps1s: kBps1s,
                         kBpsAvg: averageKBps, mtu: link.mtu)
            publish()
        }
    }

    private var averageKBps: Double {
        let t = Date().timeIntervalSince(statsStart)
        return t > 0 ? Double(stats.bytes) / 1000 / t : 0
    }

    private func logEvent(_ event: String, detail: String = "") {
        logger.write(event: event, context: context, stats: stats, kBps1s: kBps1s,
                     kBpsAvg: averageKBps, mtu: link?.mtu ?? 0, detail: detail)
    }

    private func publish() {
        var s = RxSnapshot()
        s.linkKind = link.kind
        s.connection = link.state.label
        // 只用 AccessorySetupKit（ADR 0012）：還沒新增裝置時 CoreBluetooth 回報「藍牙關閉」，改成看得懂的說法
        if link.kind == .ble, Self.accessoryOnly, setupID == nil { s.connection = "尚未新增裝置" }
        s.linkReady = link.state == .ready
        s.peripheralName = link.deviceName
        s.mtu = link.mtu
        s.disconnects = disconnects
        s.setupDevice = setupID == nil ? nil : (setupName ?? "已設定的裝置")
        s.pairingLost = pairingLost
        s.pairingFailed = pairingFailed
        s.unpairing = unpairReq != nil
        s.device = device
        s.deviceInfo = deviceInfo
        s.lastError = lastError
        s.lastWarning = lastWarning
        s.liveFile = recorder.meta
        if let p = syncProgress {
            switch p.phase {
            case .idle: s.syncPhase = "閒置"
            case .listing: s.syncPhase = "列出裝置檔案"
            case let .reading(session, r, t):
                s.syncPhase = "讀取第 \(session) 段"
                s.syncFraction = t > 0 ? Double(r) / Double(t) : 0
            case let .markers(session): s.syncPhase = "讀取第 \(session) 段的標記"
            case let .deleting(session): s.syncPhase = "已存好，刪除裝置上的第 \(session) 段"
            }
            if p.phase != .idle, p.fileCount > 0 { s.syncFiles = "\(p.fileIndex) / \(p.fileCount)" }
        }
        s.syncCompleted = sync.completedCount
        s.syncResumed = sync.resumedCount
        s.syncCRCFailures = sync.crcFailures
        s.syncLast = syncLast
        s.syncRereads = sync.rereadCount
        s.resendRequests = resend.requests
        s.resendInFlight = resend.inFlight.map { "seq \($0.range.lowerBound)…\($0.range.upperBound)" }
        s.recoveredFrames = stats.recovered
        s.faultSupported = (deviceInfo?.capabilities ?? 0) & ProtocolV2.Capabilities.faultInjection != 0
        s.fault = fault
        s.selfTestRunning = selfTest != nil
        s.selfTestChecks = selfTestChecks
        s.selfTestSummary = selfTestSummary
        s.selfTestReport = selfTestReport
        s.received = stats.received
        s.receivedFrames = stats.receivedFrames
        s.lost = stats.lost
        s.duplicates = stats.duplicates
        s.outOfOrder = stats.outOfOrder
        s.maxGap = stats.maxGap
        s.segments = stats.segments
        s.lastSeq = stats.lastSeq
        s.kBps1s = kBps1s
        s.kBpsAvg = averageKBps
        s.appState = context.appState
        s.callState = context.callState
        s.logFile = logger.fileName
        DispatchQueue.main.async { self.snapshot = s }
    }

    private func startTicker() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        tickTimer = t
    }

    private func observeAppState() {
        let nc = NotificationCenter.default
        let map: [(Notification.Name, (inout LogContext) -> Void, String)] = [
            (UIApplication.didBecomeActiveNotification, { $0.appState = "active" }, "app_active"),
            (UIApplication.willResignActiveNotification, { $0.appState = "inactive" }, "app_inactive"),
            (UIApplication.didEnterBackgroundNotification, { $0.appState = "background" }, "app_background"),
            (UIApplication.protectedDataWillBecomeUnavailableNotification,
             { $0.protectedDataAvailable = false }, "screen_locked"),
            (UIApplication.protectedDataDidBecomeAvailableNotification,
             { $0.protectedDataAvailable = true }, "screen_unlocked"),
        ]
        for (name, apply, event) in map {
            nc.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async {
                    guard let self else { return }
                    apply(&self.context)
                    self.logEvent(event)
                    self.publish()
                }
            }
        }
    }

    // MARK: - 顯示文字

    static func label(_ op: ProtocolV2.Opcode?) -> String {
        switch op {
        case .startRecording: "開始錄音"
        case .stopRecording: "停止錄音"
        case .addMarker: "加標記"
        case .unpair: "解除配對"
        case .setTime: "對時"
        case .getInfo: "讀取裝置資訊"
        case .getStatus: "讀取狀態"
        case .listFiles: "列出檔案"
        case .readFile: "讀檔"
        case .deleteFile: "刪除裝置檔案"
        case .getMarkers: "讀取標記"
        case .resend: "補傳"
        case .setFault: "故障注入"
        case .none: "未知指令"
        }
    }

    static func label(_ r: ProtocolV2.Result) -> String {
        switch r {
        case .ok: "成功"
        case .invalidState: "裝置目前狀態不允許"
        case .noSpace: "裝置空間不足"
        case .storageError: "裝置儲存錯誤"
        case .unsupported: "裝置不支援"
        case .busy: "裝置忙碌中"
        case .notFound: "找不到"
        case .badParam: "參數錯誤"
        case .unknownOpcode: "裝置不認得此指令"
        }
    }

    static func label(_ w: ProtocolV2.Warning) -> String {
        switch w {
        case .batteryLow: "裝置電量低"
        case .storageNearlyFull: "裝置空間快滿"
        case .storageError: "裝置儲存錯誤"
        case .storageFull: "裝置空間已滿"
        }
    }

    static func label(_ s: ProtocolV2.Source) -> String {
        switch s {
        case .device: "裝置按鍵"
        case .app: "App"
        case .auto: "裝置自動"
        }
    }
}

// MARK: - DeviceLinkDelegate（在 queue 上）

extension RxController: DeviceLinkDelegate {
    func link(_ link: DeviceLink, didChangeState state: LinkState) {
        guard link === self.link else { return }
        logEvent("conn_state", detail: state.label)
        if state == .ready { handshake() } else { sync.linkDown(); resend.linkDown() }
        publish()
    }

    func link(_ link: DeviceLink, didReceiveAudio data: Data) {
        guard link === self.link else { return }
        if let t = selfTest { t.receiveAudio(data); return }
        handleAudio(data)
    }

    func link(_ link: DeviceLink, didReceiveStatus data: Data) {
        guard link === self.link else { return }
        if let t = selfTest {
            t.receiveStatus(data)
            if case let .status(s)? = DeviceMessage.decode(data) { device = s; publish() } // 只更新畫面
            return
        }
        guard let m = DeviceMessage.decode(data) else {
            logEvent("bad_status", detail: data.map { String(format: "%02X", $0) }.joined(separator: " "))
            return
        }
        handleMessage(m)
    }

    func link(_ link: DeviceLink, didReceiveFile data: Data) {
        guard link === self.link else { return }
        if let t = selfTest { t.receiveFile(data); return }
        guard let c = FileChunk.decode(data) else {
            logEvent("bad_file_chunk", detail: "len=\(data.count)")
            return
        }
        sync.handleChunk(c)
    }

    func link(_ link: DeviceLink, event: String, detail: String) {
        guard link === self.link else { return }
        if event == "disconnected" { disconnects += 1 }
        switch event {
        case "pairing_lost": pairingLost = true; publish()
        case "pairing_failed": pairingFailed = true; publish()
        case "subscribed": if pairingFailed || pairingLost { pairingFailed = false; pairingLost = false; publish() }
        default: break
        }
        logEvent(event, detail: detail)
    }
}

// MARK: - CXCallObserverDelegate（只觀察通話狀態，不使用 AVAudioSession）

extension RxController: CXCallObserverDelegate {
    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let state: String
        if call.hasEnded { state = "none" }
        else if call.hasConnected { state = "connected" }
        else if call.isOutgoing { state = "dialing" }
        else { state = "incoming" }
        context.callState = state
        logEvent("call_\(state)", detail: call.isOutgoing ? "outgoing" : "incoming")
        publish()
    }
}
