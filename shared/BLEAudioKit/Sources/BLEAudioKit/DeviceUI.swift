import Foundation

/// 裝置畫面與 LED 的模型（不含像素）。虛擬裝置輸出這個，模擬器畫成虛擬電子紙；
/// 韌體之後用同樣的欄位畫到真的電子紙（docs/research/device-ux.md）。
public struct DeviceUI: Equatable {
    public enum Screen: Equatable {
        case idle(unsynced: Int)
        /// canPlay：裝置上有錄音可試聽，資訊頁再觸控一次就播放（ADR 0010）。
        case info(battery: Int, freeMinutes: Int, firmware: String, name: String, canPlay: Bool)
        case recording(minutes: Int, markers: Int, offline: Bool)
        /// 傳檔中（待機時）：目前這個檔案的進度（每 10% 更新）與尚未同步的段數。
        case syncing(percent: Int, unsynced: Int)
        case off(unsynced: Int, lastRecording: Date?, battery: Int)
        /// 本機試聽（ADR 0010）：第 index / total 段（1 = 最新），下方三顆按鈕對應觸控左中右三區。
        case playing(session: UInt32, index: Int, total: Int, paused: Bool)
    }

    public enum LED: Equatable {
        case off
        case on
        /// 離線錄音：1 s 亮 / 1 s 滅。
        case slowBlink
        /// 傳檔中：每 3 s 閃一下。
        case syncPulse
    }

    /// 短暫的 LED 提示，疊在 `led` 之上。
    public enum Flash: Equatable {
        /// 收到長按：快閃 3 下。
        case ack
        /// 標記：短暫反相 100 ms。
        case marker
    }

    public var screen: Screen
    public var connected: Bool
    /// 狀態列時間（未對時為 nil，顯示 --:--）。
    public var clock: Date?
    public var battery: Int
    public var led: LED

    public init(screen: Screen, connected: Bool, clock: Date?, battery: Int, led: LED) {
        self.screen = screen; self.connected = connected; self.clock = clock; self.battery = battery; self.led = led
    }
}

/// 電子紙刷新方式：局刷約 0.3 s、全刷約 2 s。
public enum EPaperRefresh: Equatable {
    case partial
    case full

    public var duration: TimeInterval { self == .partial ? 0.3 : 2.0 }
}

/// 局刷累計一定次數後全刷一次清殘影（device-ux.md：暫定 10 次）。
public struct EPaperRefreshPolicy {
    public var partialsBeforeFull: Int
    public private(set) var partialCount = 0

    public init(partialsBeforeFull: Int = 10) { self.partialsBeforeFull = partialsBeforeFull }

    /// deferFull：播放器裡連續操作時不插入 2 秒的全刷，殘影最多累積到 3 倍（與韌體 display.c 相同）。
    public mutating func next(forceFull: Bool, deferFull: Bool = false) -> EPaperRefresh {
        if forceFull || partialCount >= partialsBeforeFull * (deferFull ? 3 : 1) {
            partialCount = 0
            return .full
        }
        partialCount += 1
        return .partial
    }
}
