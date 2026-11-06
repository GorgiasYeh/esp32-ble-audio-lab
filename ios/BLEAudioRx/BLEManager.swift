import CallKit
import CoreBluetooth
import Foundation
import UIKit

/// 畫面顯示用的快照（主執行緒）。
struct RxSnapshot {
    var connection = "未連線"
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

/// CoreBluetooth central：掃描 → 連線 → 訂閱 Audio Notify → 寫 Control 開始。
/// 所有 BLE 事件與統計都在 `queue` 上處理；畫面每秒更新一次。
final class BLEManager: NSObject, ObservableObject {
    @Published private(set) var snapshot = RxSnapshot()

    private let queue = DispatchQueue(label: "ble-audio-rx.central")
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var audioChar: CBCharacteristic?
    private var controlChar: CBCharacteristic?
    private var statusChar: CBCharacteristic?

    private var wantConnected = false   // 使用者按了「連線」，斷線要自動重連
    private var wantStreaming = true    // 連上後自動送「開始」
    private var stats = StatsTracker()
    private var logger = StatsLogger()
    private var context = LogContext()
    private var connectionText = "未連線"
    private var disconnects = 0
    private var deviceStreaming: Bool?

    private var windowBytes: UInt64 = 0
    private var windowStart = Date()
    private var kBps1s: Double = 0
    private var statsStart = Date()
    private var lastLogRow = Date.distantPast
    private var tickTimer: DispatchSourceTimer?
    private let callObserver = CXCallObserver()

    static let restoreID = "ble-audio-rx.central"

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: queue, options: [
            CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID,
            CBCentralManagerOptionShowPowerAlertKey: true,
        ])
        callObserver.setDelegate(self, queue: queue)
        observeAppState()
        startTicker()
        queue.async { self.logEvent("app_launch") }
    }

    // MARK: - 使用者操作

    func connect() {
        queue.async {
            self.wantConnected = true
            self.startScanIfNeeded()
        }
    }

    func disconnect() {
        queue.async {
            self.wantConnected = false
            self.central.stopScan()
            if let p = self.peripheral { self.central.cancelPeripheralConnection(p) }
            self.setConnection("未連線")
        }
    }

    func sendStart() { queue.async { self.wantStreaming = true; self.writeControl(.start) } }
    func sendStop() { queue.async { self.wantStreaming = false; self.writeControl(.stop) } }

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
            self.logEvent("new_log")
            self.publish()
        }
    }

    // MARK: - 內部

    private func startScanIfNeeded() {
        guard central.state == .poweredOn, wantConnected else { return }
        if let p = peripheral, p.state == .connected {
            // 已經連著（例如狀態還原接手的連線）：補做探索並更新畫面狀態，不重新掃描。
            refreshConnectionText()
            if audioChar == nil { p.discoverServices([AudioProtocol.serviceUUID]) }
            return
        }
        if let p = peripheral, p.state == .connecting { return }
        // 先找系統已連線的同 service 裝置（例如另一個 App 連著），再掃描。
        if let p = central.retrieveConnectedPeripherals(withServices: [AudioProtocol.serviceUUID]).first {
            attach(p)
            central.connect(p)
            return
        }
        setConnection("掃描中")
        central.scanForPeripherals(withServices: [AudioProtocol.serviceUUID])
    }

    private func attach(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
    }

    private func writeControl(_ op: AudioProtocol.Opcode) {
        guard let p = peripheral, let c = controlChar, p.state == .connected else { return }
        let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        p.writeValue(Data([op.rawValue]), for: c, type: type)
        logEvent("control_write", detail: String(format: "0x%02X", op.rawValue))
    }

    private var mtu: Int {
        guard let p = peripheral, p.state == .connected else { return 0 }
        return p.maximumWriteValueLength(for: .withoutResponse) + 3
    }

    /// 依目前 peripheral / characteristic 實際狀態決定畫面文字。
    private func refreshConnectionText() {
        guard let p = peripheral else { setConnection("未連線"); return }
        switch p.state {
        case .connected:
            setConnection(audioChar?.isNotifying == true ? "已訂閱" : "已連線，探索服務")
        case .connecting: setConnection("連線中")
        default: setConnection(wantConnected ? "斷線，等待重連" : "未連線")
        }
    }

    private func setConnection(_ text: String) {
        if text != connectionText { logEvent("conn_state", detail: text) }
        connectionText = text
        publish()
    }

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
                         kBpsAvg: averageKBps, mtu: mtu)
            publish()
        }
    }

    private var averageKBps: Double {
        let t = Date().timeIntervalSince(statsStart)
        return t > 0 ? Double(stats.bytes) / 1000 / t : 0
    }

    private func logEvent(_ event: String, detail: String = "") {
        logger.write(event: event, context: context, stats: stats, kBps1s: kBps1s,
                     kBpsAvg: averageKBps, mtu: mtu, detail: detail)
    }

    private func publish() {
        var s = RxSnapshot()
        s.connection = connectionText
        s.peripheralName = peripheral?.name ?? ""
        s.received = stats.received
        s.lost = stats.lost
        s.duplicates = stats.duplicates
        s.outOfOrder = stats.outOfOrder
        s.maxGap = stats.maxGap
        s.segments = stats.segments
        s.lastSeq = stats.lastSeq
        s.kBps1s = kBps1s
        s.kBpsAvg = averageKBps
        s.mtu = mtu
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

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        logEvent("bt_state", detail: "\(central.state.rawValue)")
        switch central.state {
        case .poweredOn: startScanIfNeeded()
        case .unauthorized: setConnection("未授權藍牙")
        case .poweredOff: setConnection("藍牙關閉")
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        // 系統在背景終止 App 後因 BLE 事件重新喚醒時呼叫。
        if let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first {
            attach(restored)
            wantConnected = true
            logEvent("state_restored", detail: "peripheral state=\(restored.state.rawValue)")
            // 還原的 characteristic 不一定齊全，重新探索一次以取得 audio/control/status 參照。
            if restored.state == .connected { restored.discoverServices([AudioProtocol.serviceUUID]) }
            else { central.connect(restored) }
            refreshConnectionText()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        central.stopScan()
        attach(peripheral)
        setConnection("連線中")
        logEvent("discovered", detail: "\(peripheral.name ?? "?") rssi=\(RSSI)")
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        setConnection("已連線，探索服務")
        logEvent("connected")
        peripheral.discoverServices([AudioProtocol.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        logEvent("connect_failed", detail: error?.localizedDescription ?? "")
        if wantConnected { central.connect(peripheral) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        audioChar = nil
        controlChar = nil
        statusChar = nil
        deviceStreaming = nil
        disconnects += 1
        logEvent("disconnected", detail: error?.localizedDescription ?? "")
        if wantConnected {
            // 不會逾時的連線請求：裝置回來（含 App 在背景）時系統自動連上。
            setConnection("斷線，等待重連")
            central.connect(peripheral)
        } else {
            setConnection("未連線")
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == AudioProtocol.serviceUUID }) else {
            logEvent("service_missing", detail: error?.localizedDescription ?? "")
            return
        }
        peripheral.discoverCharacteristics(
            [AudioProtocol.audioUUID, AudioProtocol.controlUUID, AudioProtocol.statusUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            switch c.uuid {
            case AudioProtocol.audioUUID: audioChar = c; peripheral.setNotifyValue(true, for: c)
            case AudioProtocol.controlUUID: controlChar = c
            case AudioProtocol.statusUUID:
                statusChar = c
                peripheral.setNotifyValue(true, for: c)
                peripheral.readValue(for: c)
            default: break
            }
        }
        logEvent("mtu", detail: "\(mtu)")
        // 已經在 notify（狀態還原）時 setNotifyValue 不一定會回呼，直接更新狀態。
        refreshConnectionText()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard characteristic.uuid == AudioProtocol.audioUUID else { return }
        if let error {
            logEvent("subscribe_failed", detail: error.localizedDescription)
            return
        }
        setConnection(characteristic.isNotifying ? "已訂閱" : "已連線（未訂閱）")
        logEvent("subscribed", detail: "\(characteristic.isNotifying)")
        if characteristic.isNotifying && wantStreaming { writeControl(.start) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        switch characteristic.uuid {
        case AudioProtocol.audioUUID:
            handleAudio(data)
        case AudioProtocol.statusUUID:
            if let st = DeviceStatus.decode(data) {
                deviceStreaming = st.streaming
                logEvent("device_status", detail: "streaming=\(st.streaming) sent=\(st.sent)")
                publish()
            }
        default: break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { logEvent("control_write_failed", detail: error.localizedDescription) }
    }
}

// MARK: - CXCallObserverDelegate（只觀察通話狀態，不使用 AVAudioSession）

extension BLEManager: CXCallObserverDelegate {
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
