import Foundation

/// 記憶體內直連 `VirtualDevice` 的 DeviceLink。給 iOS 模擬器（沒有藍牙）與單元測試用。
/// 模擬 GATT 行為：連線延遲、MTU 截斷、訂閱後才收得到 notify、裝置關機或超出範圍時斷線並自動重連。
public final class LoopbackLink: DeviceLink, VirtualDeviceTransport {
    public struct Config {
        public var mtu = 247
        /// 模擬掃描 + 連線 + 探索所需時間。
        public var connectDelay: TimeInterval = 0.3
        /// 故障注入斷線後多久開始重連（模擬 iOS 重新掃描、連線）。
        public var faultReconnectDelay: TimeInterval = 0.5
        public var device = VirtualDevice.Config()

        public init() {}
    }

    public let kind = LinkKind.virtual
    public weak var delegate: DeviceLinkDelegate?
    public private(set) var state: LinkState = .idle
    public var mtu: Int { state == .ready || state == .discovering ? config.mtu : 0 }
    public var deviceName: String { config.device.name }
    public let device: VirtualDevice
    /// 模擬走出藍牙範圍（裝置照常錄音，App 斷線）。
    public private(set) var outOfRange = false

    private let queue: DispatchQueue
    private let config: Config
    private var connectGeneration = 0
    private var wantConnected = false

    /// - Parameter queue: VirtualDevice 與 delegate 回呼共用的序列 queue。
    public init(queue: DispatchQueue, config: Config = Config()) {
        self.queue = queue
        self.config = config
        device = VirtualDevice(config: config.device, queue: queue)
        device.transport = self
    }

    public func connect() {
        queue.async {
            self.wantConnected = true
            self.attemptConnect()
        }
    }

    public func disconnect() {
        queue.async {
            self.wantConnected = false
            self.connectGeneration += 1
            self.drop(reason: "user", next: .idle)
        }
    }

    public func sendControl(_ data: Data) {
        queue.async {
            guard self.state == .ready else { return }
            self.delegate?.link(self, event: "control_write",
                                detail: data.first.map { String(format: "0x%02X", $0) } ?? "")
            self.device.handleControl(data)
        }
    }

    /// 模擬走出 / 回到藍牙範圍。在 queue 外呼叫即可。
    public func setOutOfRange(_ out: Bool) {
        queue.async {
            guard out != self.outOfRange else { return }
            self.outOfRange = out
            if out { self.drop(reason: "out_of_range", next: self.wantConnected ? .waitingReconnect : .idle) }
            else { self.attemptConnect() }
        }
    }

    // MARK: - 連線模擬

    private func attemptConnect() {
        guard wantConnected, state == .idle || state == .waitingReconnect else { return }
        guard device.poweredOn, !outOfRange else {
            setState(.waitingReconnect)
            return
        }
        connectGeneration += 1
        let gen = connectGeneration
        setState(.connecting)
        queue.asyncAfter(deadline: .now() + config.connectDelay) {
            guard gen == self.connectGeneration, self.state == .connecting else { return }
            self.delegate?.link(self, event: "connected", detail: "virtual")
            self.setState(.discovering)
            self.delegate?.link(self, event: "mtu", detail: "\(self.config.mtu)")
            self.setState(.ready)
            self.delegate?.link(self, event: "subscribed", detail: "true")
            self.device.subscriberCountChanged(1)
        }
    }

    private func drop(reason: String, next: LinkState) {
        connectGeneration += 1
        let wasConnected = state == .ready || state == .discovering
        if device.subscriberCount > 0 { device.subscriberCountChanged(0) }
        setState(next)
        if wasConnected { delegate?.link(self, event: "disconnected", detail: reason) }
    }

    // MARK: - VirtualDeviceTransport（在 queue 上被呼叫）

    public func sendAudio(_ data: Data) -> Bool {
        guard state == .ready else { return true } // 沒人訂閱：等同送出即丟
        delegate?.link(self, didReceiveAudio: data.prefix(config.mtu - 3))
        return true
    }

    public func sendStatus(_ data: Data) {
        guard state == .ready else { return }
        delegate?.link(self, didReceiveStatus: data.prefix(config.mtu - 3))
    }

    public func sendFile(_ data: Data) -> Bool {
        guard state == .ready else { return true }
        delegate?.link(self, didReceiveFile: data.prefix(config.mtu - 3))
        return true
    }

    public var maxNotifyLength: Int { config.mtu - 3 }

    public func dropConnection(reason: String) {
        drop(reason: reason, next: wantConnected ? .waitingReconnect : .idle)
        queue.asyncAfter(deadline: .now() + config.faultReconnectDelay) { [weak self] in self?.attemptConnect() }
    }

    public func devicePowerChanged(on: Bool) {
        if on { attemptConnect() }
        else { drop(reason: "device_off", next: wantConnected ? .waitingReconnect : .idle) }
    }

    private func setState(_ s: LinkState) {
        guard s != state else { return }
        state = s
        delegate?.link(self, didChangeState: s)
    }
}
