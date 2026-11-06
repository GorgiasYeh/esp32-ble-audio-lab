import Foundation

/// 記憶體內直連 `VirtualDevice` 的 DeviceLink。給 iOS 模擬器（沒有藍牙）與單元測試用。
/// 模擬 GATT 行為：連線延遲、MTU 截斷、訂閱後才收得到 notify。
public final class LoopbackLink: DeviceLink, VirtualDeviceTransport {
    public struct Config {
        public var mtu = 247
        /// 模擬掃描 + 連線 + 探索所需時間。
        public var connectDelay: TimeInterval = 0.3
        public var device = VirtualDevice.Config()

        public init() {}
    }

    public let kind = LinkKind.virtual
    public weak var delegate: DeviceLinkDelegate?
    public private(set) var state: LinkState = .idle
    public var mtu: Int { state == .ready || state == .discovering ? config.mtu : 0 }
    public let deviceName = "VirtualDevice"
    public let device: VirtualDevice

    private let queue: DispatchQueue
    private let config: Config
    private var connectGeneration = 0

    /// - Parameter queue: VirtualDevice 與 delegate 回呼共用的序列 queue。
    public init(queue: DispatchQueue, config: Config = Config()) {
        self.queue = queue
        self.config = config
        device = VirtualDevice(config: config.device, queue: queue)
        device.transport = self
    }

    public func connect() {
        queue.async {
            guard self.state == .idle || self.state == .waitingReconnect else { return }
            self.connectGeneration += 1
            let gen = self.connectGeneration
            self.setState(.connecting)
            self.queue.asyncAfter(deadline: .now() + self.config.connectDelay) {
                guard gen == self.connectGeneration, self.state == .connecting else { return }
                self.delegate?.link(self, event: "connected", detail: "virtual")
                self.setState(.discovering)
                self.delegate?.link(self, event: "mtu", detail: "\(self.config.mtu)")
                self.setState(.ready)
                self.delegate?.link(self, event: "subscribed", detail: "true")
                self.device.subscriberCountChanged(1)
            }
        }
    }

    public func disconnect() {
        queue.async {
            self.connectGeneration += 1
            guard self.state != .idle else { return }
            let wasReady = self.state == .ready
            self.device.subscriberCountChanged(0)
            self.setState(.idle)
            if wasReady { self.delegate?.link(self, event: "disconnected", detail: "user") }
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

    private func setState(_ s: LinkState) {
        guard s != state else { return }
        state = s
        delegate?.link(self, didChangeState: s)
    }
}
