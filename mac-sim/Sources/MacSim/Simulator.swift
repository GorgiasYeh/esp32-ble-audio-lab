import CoreBluetooth
import Foundation

/// 用 CBPeripheralManager 假裝成 ESP32 裝置。
/// 收到 Control 0x01 後每 20ms 透過 Audio Notify 推一個假封包；0x02 停止。
final class Simulator: NSObject, CBPeripheralManagerDelegate {
    private let queue = DispatchQueue(label: "mac-sim.ble")
    private var manager: CBPeripheralManager!
    private let autostart: Bool

    private var audioChar: CBMutableCharacteristic!
    private var controlChar: CBMutableCharacteristic!
    private var statusChar: CBMutableCharacteristic!

    private var subscribers: [UUID: CBCentral] = [:]
    private var timer: DispatchSourceTimer?
    private var streaming = false
    private var seq: UInt32 = 0
    private var startUptimeNs: UInt64 = 0

    /// updateValue 回傳 false（傳送佇列滿）時暫存，等 peripheralManagerIsReady 再補送，不跳 seq。
    private var pending: [Data] = []
    private let pendingLimit = 3000 // 60 秒
    private var sent: UInt32 = 0
    private var queuedEvents = 0
    private var droppedLocal = 0
    private var maxPending = 0

    init(autostart: Bool) {
        self.autostart = autostart
        super.init()
        manager = CBPeripheralManager(delegate: self, queue: queue)
        startStatsPrinter()
    }

    // MARK: - Setup

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        log("藍牙狀態：\(peripheral.state.name)")
        guard peripheral.state == .poweredOn else {
            stopStreaming(reason: "藍牙不可用")
            return
        }
        audioChar = CBMutableCharacteristic(
            type: AudioProtocol.audioUUID, properties: [.notify], value: nil, permissions: [])
        controlChar = CBMutableCharacteristic(
            type: AudioProtocol.controlUUID, properties: [.write, .writeWithoutResponse],
            value: nil, permissions: [.writeable])
        statusChar = CBMutableCharacteristic(
            type: AudioProtocol.statusUUID, properties: [.read, .notify], value: nil, permissions: [.readable])

        let service = CBMutableService(type: AudioProtocol.serviceUUID, primary: true)
        service.characteristics = [audioChar, controlChar, statusChar]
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
        if autostart { log("--autostart：有人訂閱 Audio 就自動開始") }
    }

    // MARK: - Subscribe

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == AudioProtocol.audioUUID else { return }
        subscribers[central.identifier] = central
        let maxLen = central.maximumUpdateValueLength
        log("central \(central.identifier.uuidString.prefix(8)) 訂閱 Audio，maximumUpdateValueLength=\(maxLen)（MTU≈\(maxLen + 3)）")
        if maxLen < AudioProtocol.headerSize + AudioProtocol.fakePayloadSize {
            log("⚠️ MTU 太小，\(AudioProtocol.headerSize + AudioProtocol.fakePayloadSize) bytes 的封包會被截斷")
        }
        if autostart && !streaming { startStreaming() }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard characteristic.uuid == AudioProtocol.audioUUID else { return }
        subscribers[central.identifier] = nil
        log("central \(central.identifier.uuidString.prefix(8)) 取消訂閱 Audio")
        if subscribers.isEmpty { stopStreaming(reason: "沒有訂閱者") }
    }

    // MARK: - Control / Status

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        for req in requests {
            guard req.characteristic.uuid == AudioProtocol.controlUUID,
                  let value = req.value, let op = value.first else {
                peripheral.respond(to: first, withResult: .writeNotPermitted)
                return
            }
            switch AudioProtocol.Opcode(rawValue: op) {
            case .start: log("Control：開始"); startStreaming()
            case .stop: log("Control：停止"); stopStreaming(reason: "Control 0x02")
            case .resend: log("Control：補傳（E5 才實作，忽略）")
            case nil: log(String(format: "Control：未知 opcode 0x%02X", op))
            }
        }
        peripheral.respond(to: first, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == AudioProtocol.statusUUID else {
            peripheral.respond(to: request, withResult: .readNotPermitted)
            return
        }
        let value = statusData()
        guard request.offset <= value.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = value.subdata(in: request.offset ..< value.count)
        peripheral.respond(to: request, withResult: .success)
    }

    private func statusData() -> Data { DeviceStatus(streaming: streaming, sent: sent).encode() }

    private func notifyStatus() {
        guard statusChar != nil else { return }
        _ = manager.updateValue(statusData(), for: statusChar, onSubscribedCentrals: nil)
    }

    // MARK: - Streaming

    private func startStreaming() {
        stopTimer()
        streaming = true
        seq = 0
        sent = 0
        pending.removeAll()
        startUptimeNs = DispatchTime.now().uptimeNanoseconds
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(AudioProtocol.frameIntervalMs),
                   leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
        notifyStatus()
    }

    private func stopStreaming(reason: String) {
        guard streaming else { return }
        stopTimer()
        streaming = false
        log("停止串流（\(reason)），共送出 \(sent)，佇列丟棄 \(pending.count)")
        pending.removeAll()
        notifyStatus()
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        let elapsedMs = UInt32(truncatingIfNeeded: (DispatchTime.now().uptimeNanoseconds - startUptimeNs) / 1_000_000)
        let packet = AudioPacket(
            seq: seq,
            timestamp: elapsedMs,
            flags: seq == 0 ? AudioProtocol.Flags.segmentStart : 0,
            payload: fakePayload(seq: seq)
        )
        seq &+= 1
        if pending.count >= pendingLimit {
            pending.removeFirst()
            droppedLocal += 1
        }
        pending.append(packet.encode())
        maxPending = max(maxPending, pending.count)
        flush()
    }

    private func flush() {
        while let next = pending.first {
            if manager.updateValue(next, for: audioChar, onSubscribedCentrals: nil) {
                pending.removeFirst()
                sent &+= 1
            } else {
                queuedEvents += 1
                return // 等 peripheralManagerIsReady
            }
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        flush()
    }

    /// 假 payload：內容由 seq 決定，方便必要時檢查資料是否錯位。
    private func fakePayload(seq: UInt32) -> Data {
        Data((0 ..< AudioProtocol.fakePayloadSize).map { UInt8(truncatingIfNeeded: Int(seq) &+ $0) })
    }

    // MARK: - Console

    private func startStatsPrinter() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        var lastSent: UInt32 = 0
        t.setEventHandler { [weak self] in
            guard let self, self.streaming else { return }
            let rate = self.sent &- lastSent
            lastSent = self.sent
            log("seq=\(self.seq) sent=\(self.sent) (+\(rate)/s) pending=\(self.pending.count) " +
                     "maxPending=\(self.maxPending) queueFull=\(self.queuedEvents) dropped=\(self.droppedLocal) " +
                     "subs=\(self.subscribers.count)")
        }
        t.resume()
        statsTimer = t
    }
    private var statsTimer: DispatchSourceTimer?

    func shutdown() {
        queue.sync {
            stopStreaming(reason: "程式結束")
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
        case .unauthorized: return "unauthorized（請到 系統設定 › 隱私權與安全性 › 藍牙 允許終端機）"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        case .unknown: return "unknown"
        @unknown default: return "?"
        }
    }
}
