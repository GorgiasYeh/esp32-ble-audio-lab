import Foundation

/// 依 seq 統計收包、遺失、重複、亂序。純資料邏輯，不碰 CoreBluetooth。
public struct StatsTracker {
    public private(set) var received: UInt64 = 0
    public private(set) var bytes: UInt64 = 0
    public private(set) var lost: UInt64 = 0          // 目前仍缺的封包數（亂序補到會扣回）
    public private(set) var duplicates: UInt64 = 0
    public private(set) var outOfOrder: UInt64 = 0    // 晚到但補上缺口的封包
    public private(set) var gapEvents: UInt64 = 0     // 發生缺口的次數
    public private(set) var maxGap: UInt32 = 0        // 單次最大缺口（封包數）
    public private(set) var segments: UInt64 = 0      // 收到 segmentStart（seq 歸零）的次數
    public private(set) var lastSeq: UInt32?
    private var expected: UInt32?
    private var missing = Set<UInt32>()
    private let missingLimit = 20_000

    public init() {}

    public mutating func reset() { self = StatsTracker() }

    public mutating func record(_ packet: AudioPacket, byteCount: Int) {
        received += 1
        bytes += UInt64(byteCount)
        let seq = packet.seq

        if packet.flags & AudioProtocol.Flags.segmentStart != 0 || expected == nil {
            // 新的一段（裝置重新開始）：從這裡重新計算期望值，舊段缺的不再補。
            if packet.flags & AudioProtocol.Flags.segmentStart != 0 { segments += 1 }
            missing.removeAll()
            expected = seq &+ 1
            lastSeq = seq
            return
        }
        guard let exp = expected else { return }

        if seq == exp {
            expected = seq &+ 1
        } else if seq > exp {
            let gap = seq - exp
            lost += UInt64(gap)
            gapEvents += 1
            maxGap = max(maxGap, gap)
            if missing.count + Int(gap) <= missingLimit {
                for s in exp ..< seq { missing.insert(s) }
            }
            expected = seq &+ 1
        } else if missing.remove(seq) != nil {
            lost -= 1
            outOfOrder += 1
        } else {
            duplicates += 1
        }
        lastSeq = seq
    }
}
