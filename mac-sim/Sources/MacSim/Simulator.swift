import BLEAudioKit
import CoreBluetooth
import Foundation

/// 把 `VirtualDevice`（共用套件）接到 CBPeripheralManager：GATT 服務、廣播、訂閱、Control 寫入。
/// 裝置行為本身都在 VirtualDevice，這裡只做轉接。
final class Simulator: NSObject, CBPeripheralManagerDelegate, VirtualDeviceTransport {
    private let queue = DispatchQueue(label: "mac-sim.ble")
    private var manager: CBPeripheralManager!
    private let device: VirtualDevice

    private var audioChar: CBMutableCharacteristic!
    private var controlChar: CBMutableCharacteristic!
    private var statusChar: CBMutableCharacteristic!
    private var fileChar: CBMutableCharacteristic!
    private var subscribers: [UUID: CBCentral] = [:]
    private var servicePublished = false
    private var statsTimer: DispatchSourceTimer?

    private let autostart: Bool
    /// ADR 0012：characteristic 要求加密（與韌體一致）。macOS 由系統處理配對對話框，App 拿不到配對碼。
    private let secure: Bool

    /// - Parameters:
    ///   - autostart: 有人訂閱 Audio 就開始錄音（等同按一下 PWR；用 LightBlue 等工具測時方便）。
    ///   - wav: 音訊來源改用固定音檔（預設合成訊號，ADR 0005）。
    init(autostart: Bool, wav: URL?, secure: Bool = true) {
        self.autostart = autostart
        self.secure = secure
        var cfg = VirtualDevice.Config()
        cfg.name = AudioProtocol.localName
        cfg.firmware = "mac-sim-0.2"
        if let wav {
            do {
                let src = try FileSource(url: wav)
                cfg.makeSource = { src }
            } catch {
                log("⚠️ 讀不到音檔 \(wav.path)：\(error)，改用合成訊號")
            }
        }
        device = VirtualDevice(config: cfg, queue: queue)
        super.init()
        device.transport = self
        device.onLog = { log($0) }
        device.onUIChange = { ui, refresh in log("🖥  \(Self.describe(ui))（\(refresh == .full ? "全刷" : "局刷")）") }
        device.onFlash = { f in log(f == .ack ? "💡 LED 快閃 3 下（收到長按）" : "💡 畫面反相（標記）") }
        // unpair：周邊端刪不了 macOS 的綁定，也無法主動斷線 → 移除 service 讓 App 失去連線（iPhone 端由 App 移除配件）
        device.onUnpair = { [weak self] in
            log("🔓 App 要求解除配對（Mac 上的配對紀錄要在「系統設定 > 藍牙」手動移除）")
            self?.dropConnection(reason: "解除配對")
        }
        log(secure ? "🔒 characteristic 要求加密（第一次連線會跳出配對）" : "⚠️ --no-security：不要求加密（只供測試）")
        log("音訊來源：\(device.sourceName)")
        manager = CBPeripheralManager(delegate: self, queue: queue)
        startStatsPrinter()
    }

    // MARK: - VirtualDeviceTransport

    func sendAudio(_ data: Data) -> Bool {
        guard servicePublished else { return true }
        return manager.updateValue(data, for: audioChar, onSubscribedCentrals: nil)
    }

    func sendFile(_ data: Data) -> Bool {
        guard fileChar != nil, servicePublished else { return true }
        return manager.updateValue(data, for: fileChar, onSubscribedCentrals: nil)
    }

    /// 所有訂閱者中最小的 notify 長度（MTU − 3）。
    var maxNotifyLength: Int {
        subscribers.values.map(\.maximumUpdateValueLength).min() ?? AudioProtocol.minimumMTU - 3
    }

    func sendStatus(_ data: Data) {
        guard statusChar != nil, servicePublished else { return }
        _ = manager.updateValue(data, for: statusChar, onSubscribedCentrals: nil)
    }

    /// 關機：停止廣播並移除 GATT service（周邊端無法主動中斷 central，改由 Service Changed 讓 App 失去服務）。
    func devicePowerChanged(on: Bool) {
        if on { publishServices() } else { unpublish(reason: "關機") }
    }

    /// 故障注入的「斷線」：移除 service 約 0.5 秒後再加回，App 會失去訂閱並重新探索（ADR 0006）。
    func dropConnection(reason: String) {
        unpublish(reason: "故障注入")
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.device.poweredOn, !self.servicePublished else { return }
            self.publishServices()
        }
    }

    private func unpublish(reason: String) {
        guard servicePublished else { return }
        servicePublished = false
        manager.stopAdvertising()
        manager.removeAllServices()
        let had = !subscribers.isEmpty
        subscribers.removeAll()
        if had { device.subscriberCountChanged(0) }
        log("移除 service、停止廣播（\(reason)）")
    }

    // MARK: - Setup

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        log("藍牙狀態：\(peripheral.state.name)")
        guard peripheral.state == .poweredOn else {
            servicePublished = false
            subscribers.removeAll()
            device.subscriberCountChanged(0)
            return
        }
        if device.poweredOn { publishServices() }
    }

    private func publishServices() {
        guard manager.state == .poweredOn else { return }
        let peripheral = manager!
        // ADR 0012：與韌體一樣，所有 characteristic 都要求加密（notify 用 notifyEncryptionRequired）
        let notify: CBCharacteristicProperties = secure ? [.notifyEncryptionRequired] : [.notify]
        let readable: CBAttributePermissions = secure ? [.readEncryptionRequired] : [.readable]
        let writeable: CBAttributePermissions = secure ? [.writeEncryptionRequired] : [.writeable]
        audioChar = CBMutableCharacteristic(
            type: AudioProtocol.audioUUID, properties: notify, value: nil, permissions: [])
        controlChar = CBMutableCharacteristic(
            type: AudioProtocol.controlUUID, properties: [.write, .writeWithoutResponse],
            value: nil, permissions: writeable)
        statusChar = CBMutableCharacteristic(
            type: AudioProtocol.statusUUID, properties: CBCharacteristicProperties.read.union(notify), value: nil, permissions: readable)
        fileChar = CBMutableCharacteristic(
            type: AudioProtocol.fileUUID, properties: notify, value: nil, permissions: [])

        let service = CBMutableService(type: AudioProtocol.serviceUUID, primary: true)
        service.characteristics = [audioChar, controlChar, statusChar, fileChar]
        peripheral.removeAllServices()
        peripheral.add(service)
        servicePublished = true
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error { log("新增 service 失敗：\(error)"); return }
        peripheral.startAdvertising([
            CBAdvertisementDataLocalNameKey: AudioProtocol.localName,
            CBAdvertisementDataServiceUUIDsKey: [AudioProtocol.serviceUUID],
        ])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error { log("廣播失敗：\(error)"); return }
        log("開始廣播「\(AudioProtocol.localName)」service \(AudioProtocol.serviceUUID)")
    }

    // MARK: - Subscribe

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == AudioProtocol.audioUUID else { return }
        subscribers[central.identifier] = central
        let maxLen = central.maximumUpdateValueLength
        log("central \(central.identifier.uuidString.prefix(8)) 訂閱 Audio，maximumUpdateValueLength=\(maxLen)（MTU≈\(maxLen + 3)）")
        if maxLen + 3 < AudioProtocol.minimumMTU {
            log("⚠️ MTU 小於協定 v0.2 要求的 \(AudioProtocol.minimumMTU)，較長的訊息會被截斷")
        }
        device.subscriberCountChanged(subscribers.count)
        if autostart, device.recording == nil { device.shortPress() }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard characteristic.uuid == AudioProtocol.audioUUID else { return }
        guard subscribers[central.identifier] != nil else { return }
        subscribers[central.identifier] = nil
        log("central \(central.identifier.uuidString.prefix(8)) 取消訂閱 Audio")
        device.subscriberCountChanged(subscribers.count)
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        device.transportReady()
    }

    // MARK: - Control / Status

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        for req in requests {
            guard req.characteristic.uuid == AudioProtocol.controlUUID, let value = req.value else {
                peripheral.respond(to: first, withResult: .writeNotPermitted)
                return
            }
            device.handleControl(value)
        }
        peripheral.respond(to: first, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == AudioProtocol.statusUUID else {
            peripheral.respond(to: request, withResult: .readNotPermitted)
            return
        }
        let value = device.statusData
        guard request.offset <= value.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = value.subdata(in: request.offset ..< value.count)
        peripheral.respond(to: request, withResult: .success)
    }

    // MARK: - 鍵盤操作（模擬實體按鍵與觸控，device-ux.md「按鍵對應」）

    /// 一個按鍵 = 一個動作。由 main.swift 從 stdin 讀入（run.sh 把終端機按鍵轉過來）。
    func handleKey(_ key: Character) {
        queue.async { [self] in
            switch key {
            case "p": log("⌨️  PWR 短按"); device.shortPress()
            case "l": log("⌨️  PWR 長按"); device.longPress()
            case "t": log("⌨️  觸控螢幕"); device.touch()
            case "s": printStatus()
            case "h", "?": Self.printHelp()
            default: break
            }
        }
    }

    static func printHelp() {
        log("按鍵：p = PWR 短按（開始錄音 / 開機）、l = PWR 長按（停止錄音 / 關機）、t = 觸控（標記 / 資訊頁）、s = 狀態、h = 說明")
    }

    private func printStatus() {
        let d = device
        let f = d.fault
        log("狀態：\(Self.describe(d.ui))；未同步 \(d.storedRecordings.count) 段；訂閱 \(subscribers.count)；" +
            "傳檔 \(d.fileBytesSent) bytes、補傳 \(d.resendFramesSent) frame；" +
            "故障注入 掉包 \(f.dropPermille)‰ / 斷線 \(f.disconnectAfterMs) ms（移除 service 模擬）/ 降速 \(f.throttlePercent)%（已丟 \(d.faultDrops)）")
    }

    /// 電子紙畫面與 LED 的文字版（同 iOS 模擬器的虛擬電子紙）。
    static func describe(_ ui: DeviceUI) -> String {
        let screen: String
        switch ui.screen {
        case let .idle(unsynced): screen = unsynced > 0 ? "待機・\(unsynced) 段未同步" : "待機"
        case let .info(battery, free, fw, name, canPlay):
            screen = "資訊 \(name) \(fw)・電量 \(battery)%・可錄 \(free / 60)h\(free % 60)m" + (canPlay ? "・再觸控播放" : "")
        case let .recording(minutes, markers, offline):
            screen = "● 錄音中 \(minutes) 分・標記 \(markers)\(offline ? "・離線（照錄）" : "")"
        case let .syncing(percent, unsynced): screen = "同步中 \(percent)%・剩 \(unsynced) 段"
        case let .off(unsynced, _, _): screen = "關機" + (unsynced > 0 ? "・\(unsynced) 段未同步" : "")
        case let .playing(session, index, total, paused):
            screen = "\(paused ? "暫停中" : "▶ 播放中") session=\(session)・第 \(index) / \(total) 段"
        }
        let led: String
        switch ui.led {
        case .off: led = "滅"
        case .on: led = "亮"
        case .slowBlink: led = "慢閃"
        case .syncPulse: led = "每 3 秒閃"
        }
        return "[\(screen)] BLE \(ui.connected ? "✓" : "✗") LED \(led)"
    }

    // MARK: - Console

    private func startStatsPrinter() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        var lastSent: UInt32 = 0
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let d = self.device
            guard let r = d.recording else { lastSent = d.sent; return }
            let rate = d.sent &- lastSent
            lastSent = d.sent
            log("session=\(r.session) frames=\(r.frames.count) markers=\(r.markers.count) sent=\(d.sent) (+\(rate)/s) " +
                "pending=\(d.pendingCount) maxPending=\(d.maxPending) queueFull=\(d.backpressureEvents) " +
                "dropped=\(d.droppedLocal) subs=\(self.subscribers.count)")
        }
        t.resume()
        statsTimer = t
    }

    func shutdown() {
        queue.sync {
            device.shutdown()
            manager.stopAdvertising()
        }
    }
}

func log(_ msg: String) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    print("[\(f.string(from: Date()))] \(msg)")
    fflush(stdout)
}

extension CBManagerState {
    var name: String {
        switch self {
        case .poweredOn: return "poweredOn"
        case .poweredOff: return "poweredOff"
        case .unauthorized: return "unauthorized（請到 系統設定 › 隱私權與安全性 › 藍牙 允許 MacSim）"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        case .unknown: return "unknown"
        @unknown default: return "?"
        }
    }
}
