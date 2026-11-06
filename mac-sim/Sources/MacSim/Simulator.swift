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
    private var statsTimer: DispatchSourceTimer?

    private let autostart: Bool

    /// - Parameters:
    ///   - autostart: 有人訂閱 Audio 就開始錄音（等同按一下 PWR；用 LightBlue 等工具測時方便）。
    ///   - wav: 音訊來源改用固定音檔（預設合成訊號，ADR 0005）。
    init(autostart: Bool, wav: URL?) {
        self.autostart = autostart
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
        log("音訊來源：\(device.sourceName)")
        manager = CBPeripheralManager(delegate: self, queue: queue)
        startStatsPrinter()
    }

    // MARK: - VirtualDeviceTransport

    func sendAudio(_ data: Data) -> Bool {
        manager.updateValue(data, for: audioChar, onSubscribedCentrals: nil)
    }

    func sendFile(_ data: Data) -> Bool {
        guard fileChar != nil else { return true }
        return manager.updateValue(data, for: fileChar, onSubscribedCentrals: nil)
    }

    /// 所有訂閱者中最小的 notify 長度（MTU − 3）。
    var maxNotifyLength: Int {
        subscribers.values.map(\.maximumUpdateValueLength).min() ?? AudioProtocol.minimumMTU - 3
    }

    func sendStatus(_ data: Data) {
        guard statusChar != nil else { return }
        _ = manager.updateValue(data, for: statusChar, onSubscribedCentrals: nil)
    }

    // MARK: - Setup

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        log("藍牙狀態：\(peripheral.state.name)")
        guard peripheral.state == .poweredOn else {
            subscribers.removeAll()
            device.subscriberCountChanged(0)
            return
        }
        audioChar = CBMutableCharacteristic(
            type: AudioProtocol.audioUUID, properties: [.notify], value: nil, permissions: [])
        controlChar = CBMutableCharacteristic(
            type: AudioProtocol.controlUUID, properties: [.write, .writeWithoutResponse],
            value: nil, permissions: [.writeable])
        statusChar = CBMutableCharacteristic(
            type: AudioProtocol.statusUUID, properties: [.read, .notify], value: nil, permissions: [.readable])
        // v0.2：檔案傳輸（P3 才會送資料）
        fileChar = CBMutableCharacteristic(
            type: AudioProtocol.fileUUID, properties: [.notify], value: nil, permissions: [])

        let service = CBMutableService(type: AudioProtocol.serviceUUID, primary: true)
        service.characteristics = [audioChar, controlChar, statusChar, fileChar]
        peripheral.removeAllServices()
        peripheral.add(service)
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
