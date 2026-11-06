import Foundation

/// App 端把一段錄音的 frame 依 seq 放回原位（F4）：即時串流照順序到、補傳的晚到也放得回去。
/// 缺的位置是 nil；寫檔時變成 len = 0（`.baf` 的遺失 frame）。
public final class FrameAssembler {
    public enum InsertResult: Equatable {
        /// 新的位置（可能在前面留下缺口）。
        case new
        /// 補上原本缺的 frame。
        case recovered
        case duplicate
    }

    public let session: UInt32
    public private(set) var frames: [Data?] = []
    public private(set) var missingCount = 0
    public private(set) var recoveredCount = 0
    public private(set) var duplicateCount = 0
    /// 這個位置之前都已收齊（找缺口時從這裡開始掃）。
    private var scanFrom = 0

    public init(session: UInt32) { self.session = session }

    public var count: Int { frames.count }

    @discardableResult
    public func insert(seq: UInt32, frame: Data) -> InsertResult {
        let i = Int(seq)
        if i >= frames.count {
            extend(to: i)
            frames.append(frame)
            return .new
        }
        guard frames[i] == nil else { duplicateCount += 1; return .duplicate }
        frames[i] = frame
        missingCount -= 1
        recoveredCount += 1
        return .recovered
    }

    /// 知道總長度時（sessionStopped 的 frames）把尾巴也算成缺。
    public func extend(to total: Int) {
        guard total > frames.count else { return }
        missingCount += total - frames.count
        frames.append(contentsOf: repeatElement(nil, count: total - frames.count))
    }

    /// 由前往後的缺口（含頭尾）。兩個缺口之間只隔 `mergeGap` 個已收到的 frame 就合併成一段要，
    /// 少送幾個請求；每段最多 `maxLength` 個 frame。
    public func missingRanges(maxLength: Int = 200, mergeGap: Int = 8, limit: Int = 1) -> [ClosedRange<UInt32>] {
        guard missingCount > 0 else { return [] }
        var result: [ClosedRange<UInt32>] = []
        var i = scanFrom
        while i < frames.count, frames[i] != nil { i += 1 }
        scanFrom = i
        while i < frames.count, result.count < limit {
            guard frames[i] == nil else { i += 1; continue }
            let start = i
            var end = i
            var j = i + 1
            while j < frames.count, j - start < maxLength {
                if frames[j] == nil { end = j; j += 1; continue }
                // 往後看 mergeGap 內有沒有下一個缺口
                var k = j
                while k < frames.count, k - j < mergeGap, frames[k] != nil { k += 1 }
                guard k < frames.count, k - j < mergeGap, k - start < maxLength else { break }
                j = k
            }
            result.append(UInt32(start) ... UInt32(end))
            i = end + 1
        }
        return result
    }

    /// 寫成 `.baf`（缺的 frame 寫 len = 0）。
    public func encodeBAF(startUnix: UInt32) -> Data {
        BAF.encode(header: RecordingFileHeader(session: session, startUnix: startUnix), frames: frames.map { $0 ?? Data() })
    }
}

/// App 端的補傳請求（F4，ble-gatt.md「斷線後重連」）：看 `FrameAssembler` 的缺口，一次要一個範圍。
/// 收到範圍最後一個 frame（或閒置逾時）就算這輪結束，再看還缺什麼。補傳封包本身也可能遺失，
/// 下一輪自然會再要。只能在單一序列 queue 上使用。
public final class ResendClient {
    public struct InFlight: Equatable {
        public var session: UInt32
        public var range: ClosedRange<UInt32>
        public var lastActivity: Date
    }

    public var send: ((Command) -> Void)?
    public var onLog: ((String) -> Void)?
    public var maxFramesPerRequest = 200
    /// 送出後這麼久沒收到任何補傳 frame，就當這輪結束（最後一包可能掉了）。
    public var idleTimeout: TimeInterval = 1.5
    public var busyBackoff: TimeInterval = 1

    public private(set) var inFlight: InFlight?
    public private(set) var requests = 0
    public private(set) var framesReceived = 0
    private var blockedUntil = Date.distantPast
    /// 裝置說找不到的段：不再要。
    private var givenUp = Set<UInt32>()

    public init() {}

    /// 有缺口且沒有進行中的請求就送一個。收包發現新缺口、計時器、上一輪結束時呼叫。
    public func poll(_ a: FrameAssembler?, now: Date = Date()) {
        guard let a, !givenUp.contains(a.session) else { return }
        if let f = inFlight {
            if f.session != a.session {
                inFlight = nil
            } else if now.timeIntervalSince(f.lastActivity) > idleTimeout {
                onLog?("補傳 seq \(f.range.lowerBound)...\(f.range.upperBound) 逾時，重新檢查缺口")
                inFlight = nil
            } else {
                return
            }
        }
        guard now >= blockedUntil, let r = a.missingRanges(maxLength: maxFramesPerRequest).first else { return }
        inFlight = InFlight(session: a.session, range: r, lastActivity: now)
        requests += 1
        send?(.resend(session: a.session, fromSeq: r.lowerBound, toSeq: r.upperBound))
    }

    /// 收到補傳封包（已放進 assembler 之後呼叫）。
    public func handleResent(_ p: StreamPacket, assembler: FrameAssembler?, now: Date = Date()) {
        framesReceived += p.frames.count
        guard var f = inFlight, f.session == p.session, !p.frames.isEmpty else { return }
        f.lastActivity = now
        if p.nextSeq - 1 >= f.range.upperBound {
            inFlight = nil
            poll(assembler, now: now)
        } else {
            inFlight = f
        }
    }

    public func handleResponse(_ r: DeviceMessage.Response, now: Date = Date()) {
        guard r.opcode == .resend, let f = inFlight else { return }
        switch r.result {
        case .ok:
            inFlight?.lastActivity = now
        case .busy:
            inFlight = nil
            blockedUntil = now.addingTimeInterval(busyBackoff)
        default:
            onLog?("補傳 session=\(f.session) 失敗：\(r.result)，這段不再補傳（結束後由讀檔補齊）")
            givenUp.insert(f.session)
            inFlight = nil
        }
    }

    public func linkDown() { inFlight = nil }
}
