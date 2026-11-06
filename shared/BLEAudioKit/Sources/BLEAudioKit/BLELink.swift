import CoreBluetooth
import Foundation

/// CoreBluetooth central 版的 DeviceLink：掃描 → 連線 → 訂閱 Audio/Status → 可寫 Control。
/// 斷線自動重連（不會逾時的 connect）；支援狀態還原（App 在背景被系統終止後由 BLE 事件喚醒）。
/// 注意：每個 App 只能建立一個（restore identifier 必須唯一），且 App 啟動時就要建立才能接手還原。
public final class BLELink: NSObject, DeviceLink {
    public let kind = LinkKind.ble
    public weak var delegate: DeviceLinkDelegate?
    public private(set) var state: LinkState = .idle

    public var mtu: Int {
        guard let p = peripheral, p.state == .connected else { return 0 }
        return p.maximumWriteValueLength(for: .withoutResponse) + 3
    }

    public var deviceName: String { peripheral?.name ?? "" }

    private let queue: DispatchQueue
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var audioChar: CBCharacteristic?
    private var controlChar: CBCharacteristic?
    private var statusChar: CBCharacteristic?
    private var fileChar: CBCharacteristic?
    private var wantConnected = false

    /// - Parameters:
    ///   - queue: CoreBluetooth 事件與 delegate 回呼的序列 queue。
    ///   - restoreIdentifier: nil 則不啟用狀態還原（例如 macOS 測試）。
    public init(queue: DispatchQueue, restoreIdentifier: String? = "ble-audio-rx.central") {
        self.queue = queue
        super.init()
        var options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: true]
        if let restoreIdentifier { options[CBCentralManagerOptionRestoreIdentifierKey] = restoreIdentifier }
        central = CBCentralManager(delegate: self, queue: queue, options: options)
    }

    public func connect() {
        queue.async {
            self.wantConnected = true
            self.startScanIfNeeded()
        }
    }

    public func disconnect() {
        queue.async {
            self.wantConnected = false
            self.central.stopScan()
            if let p = self.peripheral { self.central.cancelPeripheralConnection(p) }
            self.refreshState()
        }
    }

    public func sendControl(_ data: Data) {
        queue.async {
            guard let p = self.peripheral, let c = self.controlChar, p.state == .connected else { return }
            let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
            p.writeValue(data, for: c, type: type)
            self.emit("control_write", data.first.map { String(format: "0x%02X", $0) } ?? "")
        }
    }

    // MARK: - 內部

    private func startScanIfNeeded() {
        guard central.state == .poweredOn, wantConnected else { return }
        if let p = peripheral, p.state == .connected {
            // 已經連著（例如狀態還原接手的連線）：補做探索並更新狀態，不重新掃描。
            refreshState()
            if audioChar == nil { p.discoverServices([AudioProtocol.serviceUUID]) }
            return
        }
        if let p = peripheral, p.state == .connecting { return }
        // 先找系統已連線的同 service 裝置（例如另一個 App 連著），再掃描。
        if let p = central.retrieveConnectedPeripherals(withServices: [AudioProtocol.serviceUUID]).first {
            attach(p)
            central.connect(p)
            setState(.connecting)
            return
        }
        setState(.scanning)
        central.scanForPeripherals(withServices: [AudioProtocol.serviceUUID])
    }

    private func attach(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
    }

    /// 依 peripheral / characteristic 實際狀態決定 LinkState。
    private func refreshState() {
        guard let p = peripheral else { setState(.idle); return }
        switch p.state {
        case .connected: setState(audioChar?.isNotifying == true ? .ready : .discovering)
        case .connecting: setState(.connecting)
        default: setState(wantConnected ? .waitingReconnect : .idle)
        }
    }

    private func setState(_ s: LinkState) {
        guard s != state else { return }
        state = s
        delegate?.link(self, didChangeState: s)
    }

    private func emit(_ event: String, _ detail: String = "") {
        delegate?.link(self, event: event, detail: detail)
    }
}

// MARK: - CBCentralManagerDelegate

extension BLELink: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        emit("bt_state", "\(central.state.rawValue)")
        switch central.state {
        case .poweredOn: startScanIfNeeded()
        case .unauthorized: setState(.unavailable("未授權藍牙"))
        case .poweredOff: setState(.unavailable("藍牙關閉"))
        case .unsupported: setState(.unavailable("不支援藍牙"))
        default: break
        }
    }

    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first else {
            return
        }
        attach(restored)
        wantConnected = true
        emit("state_restored", "peripheral state=\(restored.state.rawValue)")
        // 還原的 characteristic 不一定齊全，重新探索一次以取得 audio/control/status 參照。
        if restored.state == .connected { restored.discoverServices([AudioProtocol.serviceUUID]) }
        else { central.connect(restored) }
        refreshState()
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        central.stopScan()
        attach(peripheral)
        setState(.connecting)
        emit("discovered", "\(peripheral.name ?? "?") rssi=\(RSSI)")
        central.connect(peripheral)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        setState(.discovering)
        emit("connected")
        peripheral.discoverServices([AudioProtocol.serviceUUID])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                               error: Error?) {
        emit("connect_failed", error?.localizedDescription ?? "")
        if wantConnected { central.connect(peripheral) }
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                               error: Error?) {
        audioChar = nil
        controlChar = nil
        statusChar = nil
        fileChar = nil
        emit("disconnected", error?.localizedDescription ?? "")
        // 不會逾時的連線請求：裝置回來（含 App 在背景）時系統自動連上。
        if wantConnected { central.connect(peripheral) }
        refreshState()
    }
}

// MARK: - CBPeripheralDelegate

extension BLELink: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == AudioProtocol.serviceUUID }) else {
            emit("service_missing", error?.localizedDescription ?? "")
            return
        }
        peripheral.discoverCharacteristics(
            [AudioProtocol.audioUUID, AudioProtocol.controlUUID, AudioProtocol.statusUUID, AudioProtocol.fileUUID],
            for: service)
    }

    /// 裝置移除或改了 GATT service（Service Changed）：例如 mac-sim 關機／故障注入斷線時移除 service。
    /// 失去 characteristic 就回到 discovering，並重新探索；service 加回來時系統會再通知一次。
    public func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        if invalidatedServices.contains(where: { $0.uuid == AudioProtocol.serviceUUID }) {
            audioChar = nil
            controlChar = nil
            statusChar = nil
            fileChar = nil
            emit("service_invalidated")
            refreshState()
        }
        if audioChar == nil { peripheral.discoverServices([AudioProtocol.serviceUUID]) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                           error: Error?) {
        for c in service.characteristics ?? [] {
            switch c.uuid {
            case AudioProtocol.audioUUID: audioChar = c; peripheral.setNotifyValue(true, for: c)
            case AudioProtocol.controlUUID: controlChar = c
            case AudioProtocol.statusUUID:
                statusChar = c
                peripheral.setNotifyValue(true, for: c)
                peripheral.readValue(for: c)
            case AudioProtocol.fileUUID: fileChar = c; peripheral.setNotifyValue(true, for: c)
            default: break
            }
        }
        emit("mtu", "\(mtu)")
        // 已經在 notify（狀態還原）時 setNotifyValue 不一定會回呼，直接更新狀態。
        refreshState()
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                           error: Error?) {
        guard characteristic.uuid == AudioProtocol.audioUUID else { return }
        if let error {
            emit("subscribe_failed", error.localizedDescription)
            return
        }
        emit("subscribed", "\(characteristic.isNotifying)")
        refreshState()
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                           error: Error?) {
        guard let data = characteristic.value else { return }
        switch characteristic.uuid {
        case AudioProtocol.audioUUID: delegate?.link(self, didReceiveAudio: data)
        case AudioProtocol.statusUUID: delegate?.link(self, didReceiveStatus: data)
        case AudioProtocol.fileUUID: delegate?.link(self, didReceiveFile: data)
        default: break
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                           error: Error?) {
        if let error { emit("control_write_failed", error.localizedDescription) }
    }
}
