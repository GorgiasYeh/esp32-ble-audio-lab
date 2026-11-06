import Foundation

/// 虛擬裝置對外送資料的出口（GATT notify）。由 LoopbackLink 或 mac-sim 的 CBPeripheralManager 轉接實作。
public protocol VirtualDeviceTransport: AnyObject {
    /// 送出 Audio notify。回傳 false 代表傳送佇列滿，稍後會收到 `transportReady()`。
    func sendAudio(_ data: Data) -> Bool
    func sendStatus(_ data: Data)
}

/// 與傳輸無關的裝置邏輯：Control 指令、串流狀態機、背壓佇列。
/// 之後 ESP32 韌體要實作相同行為（規格：docs/research/ble-gatt.md）。
/// 所有方法都必須在建立時傳入的 queue 上呼叫。
public final class VirtualDevice {
    public struct Config {
        public var frameIntervalMs = AudioProtocol.frameIntervalMs
        public var payloadSize = AudioProtocol.fakePayloadSize
        /// 背壓佇列上限（超過就丟最舊的，計入 droppedLocal）。預設 60 秒。
        public var pendingLimit = 3000
        /// 有人訂閱 Audio 就自動開始（不等 Control 0x01）。
        public var autostartOnSubscribe = false
        /// false 時不啟動計時器，由測試呼叫 `emitFrame()`。
        public var usesTimer = true

        public init() {}
    }

    public weak var transport: VirtualDeviceTransport?
    public var onLog: ((String) -> Void)?

    public private(set) var streaming = false
    public private(set) var seq: UInt32 = 0
    public private(set) var sent: UInt32 = 0
    public private(set) var maxPending = 0
    public private(set) var backpressureEvents = 0
    public private(set) var droppedLocal = 0
    public private(set) var subscriberCount = 0
    public var pendingCount: Int { pending.count }

    private let config: Config
    private let queue: DispatchQueue
    private var timer: DispatchSourceTimer?
    private var pending: [Data] = []
    private var startUptimeNs: UInt64 = 0

    public init(config: Config = Config(), queue: DispatchQueue) {
        self.config = config
        self.queue = queue
    }

    public var statusData: Data { DeviceStatus(streaming: streaming, sent: sent).encode() }

    // MARK: - 輸入

    public func handleControl(_ data: Data) {
        guard let op = data.first else { return }
        switch AudioProtocol.Opcode(rawValue: op) {
        case .start: onLog?("Control：開始"); startStreaming()
        case .stop: onLog?("Control：停止"); stopStreaming(reason: "Control 0x02")
        case .resend: onLog?("Control：補傳（E5 才實作，忽略）")
        case nil: onLog?(String(format: "Control：未知 opcode 0x%02X", op))
        }
    }

    public func subscriberCountChanged(_ count: Int) {
        let before = subscriberCount
        subscriberCount = count
        if count == 0 {
            stopStreaming(reason: "沒有訂閱者")
        } else if before == 0, config.autostartOnSubscribe, !streaming {
            startStreaming()
        }
    }

    /// 傳輸層佇列有空位時呼叫，補送背壓佇列。
    public func transportReady() { flush() }

    public func shutdown() { stopStreaming(reason: "關閉") }

    // MARK: - 串流

    private func startStreaming() {
        stopTimer()
        streaming = true
        seq = 0
        sent = 0
        pending.removeAll()
        startUptimeNs = DispatchTime.now().uptimeNanoseconds
        if config.usesTimer {
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(config.frameIntervalMs), leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in self?.emitFrame() }
            timer = t
            t.resume()
        }
        transport?.sendStatus(statusData)
    }

    private func stopStreaming(reason: String) {
        guard streaming else { return }
        stopTimer()
        streaming = false
        onLog?("停止串流（\(reason)），共送出 \(sent)，佇列丟棄 \(pending.count)")
        pending.removeAll()
        transport?.sendStatus(statusData)
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    /// 產生一個 frame 並嘗試送出（計時器每 20ms 呼叫；測試可直接呼叫）。
    public func emitFrame() {
        guard streaming else { return }
        let elapsedMs = UInt32(truncatingIfNeeded: (DispatchTime.now().uptimeNanoseconds - startUptimeNs) / 1_000_000)
        let packet = AudioPacket(
            seq: seq,
            timestamp: elapsedMs,
            flags: seq == 0 ? AudioProtocol.Flags.segmentStart : 0,
            payload: Self.fakePayload(seq: seq, size: config.payloadSize)
        )
        seq &+= 1
        if pending.count >= config.pendingLimit {
            pending.removeFirst()
            droppedLocal += 1
        }
        pending.append(packet.encode())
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

    /// 假 payload：內容由 seq 決定，方便檢查資料是否錯位。
    public static func fakePayload(seq: UInt32, size: Int) -> Data {
        Data((0 ..< size).map { UInt8(truncatingIfNeeded: Int(seq) &+ $0) })
    }
}
