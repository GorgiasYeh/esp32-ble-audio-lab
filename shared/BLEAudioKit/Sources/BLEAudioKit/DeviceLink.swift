import Foundation

/// App 對裝置的唯一介面。實作：`LoopbackLink`（記憶體內虛擬裝置）、`BLELink`（CoreBluetooth）。
/// 傳的都是 GATT 層的原始 bytes，讓兩種實作的行為對 App 完全一樣。
/// 所有 delegate 回呼都在建立 link 時傳入的 queue 上。
public protocol DeviceLink: AnyObject {
    var kind: LinkKind { get }
    var delegate: DeviceLinkDelegate? { get set }
    var state: LinkState { get }
    /// ATT MTU（未連線為 0）。
    var mtu: Int { get }
    var deviceName: String { get }

    /// 開始連線；斷線後會自動重連，直到呼叫 `disconnect()`。
    func connect()
    func disconnect()
    /// 寫入 Control characteristic。
    func sendControl(_ data: Data)
}

public protocol DeviceLinkDelegate: AnyObject {
    func link(_ link: DeviceLink, didChangeState state: LinkState)
    func link(_ link: DeviceLink, didReceiveAudio data: Data)
    func link(_ link: DeviceLink, didReceiveStatus data: Data)
    /// File characteristic 的 notify（檔案分塊，v0.2）。
    func link(_ link: DeviceLink, didReceiveFile data: Data)
    /// 給 log 用的事件（例如 connected、disconnected、mtu、state_restored）。
    func link(_ link: DeviceLink, event: String, detail: String)
}

public extension DeviceLinkDelegate {
    func link(_ link: DeviceLink, didReceiveFile data: Data) {}
}

public enum LinkKind: String, CaseIterable {
    case virtual
    case ble
}

public enum LinkState: Equatable {
    case idle
    case scanning
    case connecting
    case discovering
    /// Audio / Status（與 File，若裝置有）Notify 已訂閱、Control 可寫。
    case ready
    case waitingReconnect
    case unavailable(String)

    public var label: String {
        switch self {
        case .idle: return "未連線"
        case .scanning: return "掃描中"
        case .connecting: return "連線中"
        case .discovering: return "已連線，探索服務"
        case .ready: return "已訂閱"
        case .waitingReconnect: return "斷線，等待重連"
        case .unavailable(let why): return why
        }
    }
}
