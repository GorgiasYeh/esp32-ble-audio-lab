import Foundation

/// 依 (session, seq) 統計收到的 frame、遺失、重複、亂序。純資料邏輯，不碰 CoreBluetooth。
/// v0.2：seq 以 frame 計，一個封包可帶多個 frame；換 session 時重新計算期望值。
public struct StatsTracker {
    /// 收到的封包數。
    public private(set) var received: UInt64 = 0
    public private(set) var receivedFrames: UInt64 = 0
    public private(set) var bytes: UInt64 = 0
    public private(set) var lost: UInt64 = 0          // 目前仍缺的 frame 數（亂序補到會扣回）
    public private(set) var duplicates: UInt64 = 0
    public private(set) var outOfOrder: UInt64 = 0    // 晚到但補上缺口的 frame
    public private(set) var recovered: UInt64 = 0     // 由補傳（flags bit0）補上的 frame
    public private(set) var resentPackets: UInt64 = 0
    public private(set) var gapEvents: UInt64 = 0     // 發生缺口的次數
    public private(set) var maxGap: UInt32 = 0        // 單次最大缺口（frame 數）
    public private(set) var segments: UInt64 = 0      // 看過的 session 數
    public private(set) var lastSeq: UInt32?
    public private(set) var session: UInt32?
    private var expected: UInt32?
    private var missing = Set<UInt32>()
    private let missingLimit = 20_000

    public init() {}

    public mutating func reset() { self = StatsTracker() }

    /// 補傳封包（flags bit0）：補上缺口就扣回 lost；不影響即時串流的期望 seq。
    public mutating func recordResent(_ p: StreamPacket, byteCount: Int) {
        resentPackets += 1
        bytes += UInt64(byteCount)
        guard p.session == session else { return }
        for s in p.seq ..< p.nextSeq where missing.remove(s) != nil {
            lost -= 1
            recovered += 1
        }
    }

    public mutating func record(_ p: StreamPacket, byteCount: Int) {
        received += 1
        bytes += UInt64(byteCount)
        if p.session != session {
            // 新的一段（或中途加入）：從這裡開始算，之前的不算遺失。
            session = p.session
            segments += 1
            missing.removeAll()
            expected = nil
        }
        let count = UInt32(p.frames.count)
        guard count > 0 else { return }
        receivedFrames += UInt64(count)

        if let exp = expected {
            if p.seq == exp {
                // 正常
            } else if p.seq > exp {
                let gap = p.seq - exp
                lost += UInt64(gap)
                gapEvents += 1
                maxGap = max(maxGap, gap)
                if missing.count + Int(gap) <= missingLimit {
                    for s in exp ..< p.seq { missing.insert(s) }
                }
            } else {
                for s in p.seq ..< min(p.nextSeq, exp) {
                    if missing.remove(s) != nil { lost -= 1; outOfOrder += 1 } else { duplicates += 1 }
                }
                lastSeq = p.nextSeq - 1
                return
            }
        }
        expected = p.nextSeq
        lastSeq = p.nextSeq - 1
    }
}
