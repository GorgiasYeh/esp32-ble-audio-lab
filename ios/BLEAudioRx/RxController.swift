import BLEAudioKit
import CallKit
import Foundation
import UIKit

/// 畫面顯示用的快照（主執行緒）。
struct RxSnapshot {
    var linkKind = LinkKind.virtual
    var connection = LinkState.idle.label
    var peripheralName = ""
    var received: UInt64 = 0
    var lost: UInt64 = 0
    var duplicates: UInt64 = 0
    var outOfOrder: UInt64 = 0
    var maxGap: UInt32 = 0
    var segments: UInt64 = 0
    var lastSeq: UInt32?
    var kBps1s: Double = 0
    var kBpsAvg: Double = 0
    var mtu = 0
    var disconnects = 0
    var appState = "active"
    var callState = "none"
    var logFile = ""
    var deviceStreaming: Bool?
}

/// App 端邏輯：透過 `DeviceLink` 與裝置溝通（虛擬裝置或 BLE），統計收包並寫 log。
/// 不知道底下是哪種傳輸；所有事件都在 `queue` 上處理，畫面每秒更新一次。
final class RxController: NSObject, ObservableObject {
    @Published private(set) var snapshot = RxSnapshot()

    private let queue = DispatchQueue(label: "ble-audio-rx.controller")
    private var link: DeviceLink!
    private var virtualLink: LoopbackLink?
    private var bleLink: BLELink?

    private var wantStreaming = true // 連上後自動送「開始」
    private var stats = StatsTracker()
    private var logger = StatsLogger()
    private var context = LogContext()
    private var disconnects = 0
    private var deviceStreaming: Bool?

    private var windowBytes: UInt64 = 0
    private var windowStart = Date()
    private var kBps1s: Double = 0
    private var statsStart = Date()
    private var lastLogRow = Date.distantPast
    private var tickTimer: DispatchSourceTimer?
    private let callObserver = CXCallObserver()

    private static let linkKindKey = "linkKind"

    /// 模擬器沒有藍牙，預設用虛擬裝置；實機預設 BLE。
    static var defaultLinkKind: LinkKind {
        #if targetEnvironment(simulator)
        return .virtual
        #else
        return .ble
        #endif
    }

    override init() {
        let saved = UserDefaults.standard.string(forKey: Self.linkKindKey).flatMap(LinkKind.init(rawValue:))
        let kind = saved ?? Self.defaultLinkKind
        super.init()
        // 在 queue 上建立並設好 delegate，避免 BLELink 的狀態還原回呼早於 delegate 設定。
        // BLELink 必須在 App 啟動時建立才能接手狀態還原。
        queue.sync {
            link = makeLink(kind)
            link.delegate = self
        }
        callObserver.setDelegate(self, queue: queue)
        observeAppState()
        startTicker()
        queue.async {
            self.logEvent("app_launch", detail: "link=\(kind.rawValue)")
            self.publish()
        }
    }

    private func makeLink(_ kind: LinkKind) -> DeviceLink {
        switch kind {
        case .virtual:
            if virtualLink == nil { virtualLink = LoopbackLink(queue: queue) }
            return virtualLink!
        case .ble:
            if bleLink == nil { bleLink = BLELink(queue: queue) }
            return bleLink!
        }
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
            self.deviceStreaming = nil
            UserDefaults.standard.set(kind.rawValue, forKey: Self.linkKindKey)
            self.logEvent("link_switch", detail: kind.rawValue)
            self.publish()
        }
    }

    func sendStart() { queue.async { self.wantStreaming = true; self.link.sendControl(Data([AudioProtocol.Opcode.start.rawValue])) } }
    func sendStop() { queue.async { self.wantStreaming = false; self.link.sendControl(Data([AudioProtocol.Opcode.stop.rawValue])) } }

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

    // MARK: - 統計與 log

    private func handleAudio(_ data: Data) {
        guard let packet = AudioPacket.decode(data) else {
            logEvent("bad_packet", detail: "len=\(data.count)")
            return
        }
        let lostBefore = stats.lost
        stats.record(packet, byteCount: data.count)
        windowBytes += UInt64(data.count)
        if stats.lost > lostBefore {
            logEvent("gap", detail: "seq=\(packet.seq) missing=\(stats.lost - lostBefore)")
        }
        // 背景時計時器可能不跑，靠收包順便寫每秒統計。
        tick()
    }

    /// 每秒更新吞吐量、寫一行 stat、更新畫面。由計時器與收包觸發（取先到者）。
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
                     kBpsAvg: averageKBps, mtu: link.mtu, detail: detail)
    }

    private func publish() {
        var s = RxSnapshot()
        s.linkKind = link.kind
        s.connection = link.state.label
        s.peripheralName = link.deviceName
        s.received = stats.received
        s.lost = stats.lost
        s.duplicates = stats.duplicates
        s.outOfOrder = stats.outOfOrder
        s.maxGap = stats.maxGap
        s.segments = stats.segments
        s.lastSeq = stats.lastSeq
        s.kBps1s = kBps1s
        s.kBpsAvg = averageKBps
        s.mtu = link.mtu
        s.disconnects = disconnects
        s.appState = context.appState
        s.callState = context.callState
        s.logFile = logger.fileName
        s.deviceStreaming = deviceStreaming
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
}

// MARK: - DeviceLinkDelegate（在 queue 上）

extension RxController: DeviceLinkDelegate {
    func link(_ link: DeviceLink, didChangeState state: LinkState) {
        guard link === self.link else { return }
        logEvent("conn_state", detail: state.label)
        if state != .ready { deviceStreaming = nil }
        if state == .ready && wantStreaming {
            link.sendControl(Data([AudioProtocol.Opcode.start.rawValue]))
        }
        publish()
    }

    func link(_ link: DeviceLink, didReceiveAudio data: Data) {
        guard link === self.link else { return }
        handleAudio(data)
    }

    func link(_ link: DeviceLink, didReceiveStatus data: Data) {
        guard link === self.link, let st = DeviceStatus.decode(data) else { return }
        deviceStreaming = st.streaming
        logEvent("device_status", detail: "streaming=\(st.streaming) sent=\(st.sent)")
        publish()
    }

    func link(_ link: DeviceLink, event: String, detail: String) {
        guard link === self.link else { return }
        if event == "disconnected" { disconnects += 1 }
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
