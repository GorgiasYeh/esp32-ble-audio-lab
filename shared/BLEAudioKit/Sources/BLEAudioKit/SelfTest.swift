import Foundation

/// 協定 v0.2 自我測試（F8）：照 `docs/research/ble-gatt.md` 逐條驗收一台裝置（虛擬裝置、mac-sim 或 ESP32 韌體）。
/// 板子到貨後先跑這個：全數通過代表韌體與 App 對協定的理解一致。
///
/// 會錄一段約 `recordSeconds` 秒的測試錄音，驗完後**只刪除這一段**；裝置上原有的檔案不動。
/// 執行前裝置必須在待機（沒在錄音）。不碰傳輸層：外部把 Status / Audio / File 的 notify 轉進來，
/// 並提供送出 Control bytes 的方法。可以從任何執行緒餵資料（內部加鎖）。
public final class ProtocolSelfTest: @unchecked Sendable {
    public enum Outcome: String, Equatable, Sendable {
        case pass, fail, skip
    }

    public struct Check: Equatable, Identifiable, Sendable {
        public var id: String
        public var title: String
        public var outcome: Outcome
        public var detail: String
    }

    public struct Report: Equatable, Sendable {
        public var startedAt: Date
        public var finishedAt: Date
        public var deviceName: String
        public var firmware: String
        public var mtu: Int
        public var checks: [Check]

        public var passed: Int { checks.filter { $0.outcome == .pass }.count }
        public var failed: Int { checks.filter { $0.outcome == .fail }.count }
        public var skipped: Int { checks.filter { $0.outcome == .skip }.count }
        public var allPassed: Bool { failed == 0 && skipped == 0 && !checks.isEmpty }

        /// 可分享的文字報告。
        public var markdown: String {
            let f = ISO8601DateFormatter()
            f.timeZone = .current
            var s = "# 協定 v\(ProtocolV2.versionMajor).\(ProtocolV2.versionMinor) 自我測試\n\n"
            s += "- 時間：\(f.string(from: startedAt))（\(String(format: "%.1f", finishedAt.timeIntervalSince(startedAt))) 秒）\n"
            s += "- 裝置：\(deviceName)・韌體 \(firmware)・MTU \(mtu)\n"
            s += "- 結果：通過 \(passed)、失敗 \(failed)、略過 \(skipped)\n\n"
            s += "| # | 項目 | 結果 | 說明 |\n|---|---|---|---|\n"
            for c in checks {
                let mark = c.outcome == .pass ? "✅" : c.outcome == .fail ? "❌" : "⏭"
                s += "| \(c.id) | \(c.title) | \(mark) | \(c.detail.replacingOccurrences(of: "|", with: "\\|")) |\n"
            }
            return s
        }
    }

    /// 送出 Control 的原始 bytes（含故意格式錯誤的指令）。
    public var send: (Data) -> Void
    /// 目前 MTU（0 = 未知）。
    public var mtu: () -> Int
    public var deviceName = ""
    /// 每完成一項就回報（任何執行緒）。
    public var onCheck: ((Check) -> Void)?
    public var recordSeconds: Double = 3
    /// 等一則回應 / 事件最多幾秒（ble-gatt.md：3 s 視為逾時）。
    public var timeout: Double = 3

    private let lock = NSLock()
    private var messages: [DeviceMessage] = []
    private var packets: [StreamPacket] = []
    private var chunks: [FileChunk] = []
    private var badNotifies = 0
    private var nextReq: UInt8 = 0xA0
    private var checks: [Check] = []

    public init(send: @escaping (Data) -> Void, mtu: @escaping () -> Int) {
        self.send = send
        self.mtu = mtu
    }

    // MARK: - 外部餵入的 notify

    public func receiveStatus(_ data: Data) {
        let m = DeviceMessage.decode(data)
        lock.locked { if let m { messages.append(m) } else { badNotifies += 1 } }
    }

    public func receiveAudio(_ data: Data) {
        let p = StreamPacket.decode(data)
        lock.locked { if let p { packets.append(p) } else { badNotifies += 1 } }
    }

    public func receiveFile(_ data: Data) {
        let c = FileChunk.decode(data)
        lock.locked { if let c { chunks.append(c) } else { badNotifies += 1 } }
    }

    // MARK: - 執行

    private struct Context {
        var info: DeviceInfo?
        var session: UInt32?
        var startUnix: UInt32 = 0
        var markerFrame: UInt32?
        var liveFrames: [UInt32: Data] = [:]
        var stoppedFrames: UInt32?
        var entry: FileEntry?
        var file: Data?
        var unsyncedBefore: UInt16 = 0
        var recordStart: Date?
        var recordStop: Date?
    }

    public func run() async -> Report {
        let started = Date()
        lock.locked { checks = [] }
        var ctx = Context()

        // 1. 連線與基本資訊
        await check("1", "getInfo：協定主版本相同") {
            let r = try await self.request(.getInfo)
            guard case let .info(i) = r.body else { throw Fail("回應沒有裝置資訊") }
            ctx.info = i
            try expect(i.protoMajor == ProtocolV2.versionMajor,
                       "裝置 v\(i.protoMajor).\(i.protoMinor)，App v\(ProtocolV2.versionMajor).\(ProtocolV2.versionMinor)")
            return "v\(i.protoMajor).\(i.protoMinor)・\(i.firmware)・capabilities 0x\(String(i.capabilities, radix: 16))"
        }
        await check("2", "MTU ≥ \(AudioProtocol.minimumMTU)") {
            let m = self.mtu()
            try expect(m >= AudioProtocol.minimumMTU, "MTU \(m)")
            return "MTU \(m)"
        }
        var idle = false
        await check("3", "getStatus：回狀態快照、裝置待機") {
            let r = try await self.request(.getStatus)
            guard case let .status(s) = r.body else { throw Fail("回應沒有狀態") }
            ctx.unsyncedBefore = s.unsyncedFiles
            try expect(s.state == .idle, "裝置錄音中（第 \(s.session) 段）：請先停止再測")
            idle = true
            return "待機・未同步 \(s.unsyncedFiles) 段・電量 \(s.batteryPercent)%・剩 \(s.freeMinutes) 分"
        }
        await check("4", "setTime：對時後 time_valid = 1") {
            let now = UInt32(Date().timeIntervalSince1970)
            _ = try await self.request(.setTime(unix: now, tzOffsetMin: Int16(TimeZone.current.secondsFromGMT() / 60)))
            let r = try await self.request(.getStatus)
            guard case let .status(s) = r.body else { throw Fail("回應沒有狀態") }
            try expect(s.timeValid, "time_valid = 0")
            return "已對時"
        }

        // 2. 錯誤處理（ble-gatt.md「錯誤處理」）
        await check("5", "未知 opcode → unknown_opcode，帶回 req_id") {
            let req = self.takeReq()
            let r = try await self.requestRaw(Data([0x7F, req]), op: 0x7F, req: req)
            try expect(r.result == .unknownOpcode, "回 \(r.result)")
            return "0x7F → unknown_opcode"
        }
        await check("6", "指令不到 2 bytes → bad_param、req_id = 0") {
            let r = try await self.requestRaw(Data([0x03]), op: 0x03, req: 0)
            try expect(r.result == .badParam, "回 \(r.result)")
            return "[0x03] → bad_param"
        }
        await check("7", "參數不足 → bad_param") {
            let req = self.takeReq()
            let r = try await self.requestRaw(Data([ProtocolV2.Opcode.setTime.rawValue, req, 0x01]), op: 0x04, req: req)
            try expect(r.result == .badParam, "回 \(r.result)")
            return "setTime 只給 1 byte → bad_param"
        }
        await check("8", "待機時 stop / addMarker → invalid_state") {
            guard idle else { throw Skip("裝置不在待機") }
            let a = try await self.request(.stopRecording, allowError: true)
            let b = try await self.request(.addMarker, allowError: true)
            try expect(a.result == .invalidState && b.result == .invalidState, "stop 回 \(a.result)、addMarker 回 \(b.result)")
            return "兩者皆 invalid_state"
        }
        await check("9", "setFault：虛擬裝置可設定、韌體回 unsupported") {
            let supports = (ctx.info?.capabilities ?? 0) & ProtocolV2.Capabilities.faultInjection != 0
            let r = try await self.request(.setFault(dropPermille: 0, disconnectAfterMs: 0, throttlePercent: 0), allowError: true)
            if supports {
                try expect(r.result == .ok, "capabilities 說支援，但回 \(r.result)")
                return "支援；已清除所有故障"
            }
            try expect(r.result == .unsupported, "capabilities 說不支援，應回 unsupported，實際 \(r.result)")
            return "不支援（unsupported）"
        }

        // 3. 錄音與即時串流（F1、F2）
        let markA = mark()
        await check("10", "startRecording：回 session、發出 sessionStarted(app)") {
            guard idle else { throw Skip("裝置不在待機") }
            let r = try await self.request(.startRecording)
            guard case let .session(s) = r.body, s != 0 else { throw Fail("回應沒有 session") }
            ctx.session = s
            let ev = try await self.waitMessage(since: markA) {
                if case let .sessionStarted(es, unix, src) = $0, es == s { return (unix, src) } else { return nil }
            }
            ctx.startUnix = ev.0
            ctx.recordStart = Date()
            try expect(ev.1 == .app, "sessionStarted source = \(ev.1)")
            return "session \(s)・start_unix \(ev.0)"
        }
        await check("11", "addMarker：回 ok、發出 marker 事件") {
            guard let s = ctx.session else { throw Skip("沒有開始錄音") }
            try await Task.sleep(nanoseconds: UInt64(min(1, self.recordSeconds / 2) * 1e9))
            let m = self.mark()
            _ = try await self.request(.addMarker)
            let ev = try await self.waitMessage(since: m) {
                if case let .marker(es, frame, index, src) = $0, es == s { return (frame, index, src) } else { return nil }
            }
            ctx.markerFrame = ev.0
            try expect(ev.1 == 1 && ev.2 == .app, "index \(ev.1)、source \(ev.2)")
            return "frame \(ev.0)（\(String(format: "%.2f", Double(ev.0) * 0.02)) s）"
        }
        await check("12", "錄音中的段：readFile → invalid_state、listFiles 標為錄音中") {
            guard let s = ctx.session else { throw Skip("沒有開始錄音") }
            let r = try await self.request(.readFile(session: s, offset: 0, length: 0), allowError: true)
            try expect(r.result == .invalidState, "readFile 回 \(r.result)")
            let entries = try await self.listAll()
            guard let e = entries.first(where: { $0.session == s }) else { throw Fail("listFiles 沒有這一段") }
            try expect(e.recording, "recording 旗標 = 0")
            return "invalid_state；列表中 recording = 1"
        }
        try? await Task.sleep(nanoseconds: UInt64(max(0, recordSeconds - 1) * 1e9))
        await check("13", "resend：補傳 seq 0–9，flags bit0、內容與即時相同") {
            guard let s = ctx.session else { throw Skip("沒有開始錄音") }
            let m = self.markPackets()
            _ = try await self.request(.resend(session: s, fromSeq: 0, toSeq: 9))
            let resent = try await self.waitPackets(since: m, session: s, resend: true) { frames in (0 ... 9).allSatisfy { frames[$0] != nil } }
            let live = self.frames(session: s, resend: false)
            for seq in UInt32(0) ... 9 {
                try expect(resent[seq] == live[seq], "seq \(seq) 內容不同")
            }
            let bad = self.packetsSnapshot(since: m).filter { $0.session == s && $0.flags & ProtocolV2.StreamFlags.resend != 0 && $0.flags != ProtocolV2.StreamFlags.resend }
            try expect(bad.isEmpty, "補傳封包 flags 不只 bit0")
            return "10 個 frame 相同"
        }
        let markStop = mark()
        await check("14", "stopRecording：回 session、最後一包 bit2、sessionStopped") {
            guard let s = ctx.session else { throw Skip("沒有開始錄音") }
            let r = try await self.request(.stopRecording)
            try expect(r.body == .session(s), "回應的 session 不同")
            let frames = try await self.waitMessage(since: markStop) {
                if case let .sessionStopped(es, f, _, src) = $0, es == s { return (f, src) } else { return nil }
            }
            ctx.stoppedFrames = frames.0
            ctx.recordStop = Date()
            try expect(frames.1 == .app, "sessionStopped source = \(frames.1)")
            let last = try await self.waitPacket { $0.session == s && $0.flags & ProtocolV2.StreamFlags.sessionEnd != 0 }
            try expect(last.nextSeq == frames.0, "最後一包到 seq \(last.nextSeq)，sessionStopped 說 \(frames.0) frames")
            return "\(frames.0) frames（\(String(format: "%.1f", Double(frames.0) * 0.02)) s）"
        }
        await check("15", "即時串流：seq 從 0 連續、bit1 開頭、frame 數正確") {
            guard let s = ctx.session, let total = ctx.stoppedFrames else { throw Skip("沒有完成錄音") }
            let live = self.packetsSnapshot(since: 0).filter { $0.session == s && $0.flags & ProtocolV2.StreamFlags.resend == 0 }
            guard let first = live.first else { throw Fail("沒有收到任何即時封包") }
            try expect(first.seq == 0 && first.flags & ProtocolV2.StreamFlags.sessionStart != 0, "第一包 seq \(first.seq)、flags \(first.flags)")
            var expected: UInt32 = 0
            var gaps = 0
            for p in live {
                if p.seq != expected { gaps += 1 }
                expected = p.nextSeq
                try expect(p.frames.allSatisfy { !$0.isEmpty && $0.count <= 255 }, "seq \(p.seq) 有空的或過長的 frame")
            }
            try expect(gaps == 0, "seq 有 \(gaps) 個缺口")
            try expect(expected == total, "收到 \(expected) frames，裝置說 \(total)")
            ctx.liveFrames = self.frames(session: s, resend: false)
            let seconds = (ctx.recordStop ?? Date()).timeIntervalSince(ctx.recordStart ?? Date())
            let rate = Double(total) / max(0.001, seconds)
            try expect(abs(rate - 50) < 10, String(format: "每秒 %.1f frames（應約 50）", rate))
            return String(format: "%d 包、%u frames、約 %.1f frames/s", live.count, total, rate)
        }

        // 4. 檔案（F3、F5）
        await check("16", "listFiles：新的一段已結束、frames / 標記數正確") {
            guard let s = ctx.session, let total = ctx.stoppedFrames else { throw Skip("沒有完成錄音") }
            let entries = try await self.listAll()
            guard let e = entries.first(where: { $0.session == s }) else { throw Fail("列表沒有第 \(s) 段") }
            ctx.entry = e
            try expect(!e.recording, "recording 仍為 1")
            try expect(e.frames == total, "frames \(e.frames)，應為 \(total)")
            try expect(Int(e.markers) == (ctx.markerFrame == nil ? 0 : 1), "標記 \(e.markers) 個")
            try expect(e.startUnix == ctx.startUnix, "start_unix \(e.startUnix) ≠ \(ctx.startUnix)")
            return "\(entries.count) 個檔案；本段 \(e.size) bytes、CRC \(String(format: "%08X", e.crc32))"
        }
        await check("17", "readFile 整檔：分塊連續、CRC32 相符、.baf 內容與即時相同") {
            guard let e = ctx.entry else { throw Skip("沒有檔案") }
            let data = try await self.readFile(e.session, offset: 0, length: 0, expect: Int(e.size))
            ctx.file = data
            try expect(CRC32.checksum(data) == e.crc32, String(format: "CRC %08X ≠ %08X", CRC32.checksum(data), e.crc32))
            guard let baf = BAF.decode(data) else { throw Fail(".baf 格式錯誤") }
            try expect(baf.header.session == e.session && baf.header.startUnix == e.startUnix, "header session / start_unix 不符")
            try expect(baf.frames.count == Int(e.frames), "檔案有 \(baf.frames.count) frames")
            try expect(baf.frames.allSatisfy { !$0.isEmpty }, "裝置檔案不應有 len = 0 的 frame")
            if !ctx.liveFrames.isEmpty {
                let diff = baf.frames.indices.filter { ctx.liveFrames[UInt32($0)] != baf.frames[$0] }.count
                try expect(diff == 0, "\(diff) 個 frame 與即時串流不同")
            }
            return "\(data.count) bytes、\(baf.frames.count) frames 與即時串流相同"
        }
        await check("18", "readFile offset / length：回傳指定範圍") {
            guard let e = ctx.entry, let full = ctx.file, full.count > 40 else { throw Skip("沒有檔案") }
            let off = 16, len = min(100, full.count - 16)
            let part = try await self.readFile(e.session, offset: off, length: len, expect: len)
            try expect(part == full.subdata(in: off ..< off + len), "內容不同")
            return "offset \(off)、length \(len) 正確"
        }
        await check("19", "readFile 錯誤：offset 超過檔尾 → bad_param、不存在 → not_found") {
            guard let e = ctx.entry else { throw Skip("沒有檔案") }
            let a = try await self.request(.readFile(session: e.session, offset: e.size + 1, length: 0), allowError: true)
            let b = try await self.request(.readFile(session: e.session &+ 100_000, offset: 0, length: 0), allowError: true)
            try expect(a.result == .badParam && b.result == .notFound, "offset 超過回 \(a.result)、不存在回 \(b.result)")
            return "bad_param / not_found"
        }
        await check("20", "getMarkers：與 marker 事件相同") {
            guard let e = ctx.entry else { throw Skip("沒有檔案") }
            let r = try await self.request(.getMarkers(session: e.session, startIndex: 0))
            guard case let .markers(total, _, frames) = r.body else { throw Fail("回應沒有標記") }
            try expect(frames == (ctx.markerFrame.map { [$0] } ?? []) && Int(total) == frames.count, "標記 \(frames)，事件為 \(ctx.markerFrame.map(String.init) ?? "無")")
            return "\(frames)"
        }
        await check("21", "deleteFile：只刪測試的這一段，再刪 → not_found") {
            guard let e = ctx.entry else { throw Skip("沒有檔案") }
            _ = try await self.request(.deleteFile(session: e.session))
            let again = try await self.request(.deleteFile(session: e.session), allowError: true)
            try expect(again.result == .notFound, "第二次回 \(again.result)")
            let entries = try await self.listAll()
            try expect(!entries.contains { $0.session == e.session }, "刪除後仍在列表")
            let r = try await self.request(.getStatus)
            if case let .status(s) = r.body {
                try expect(s.unsyncedFiles == ctx.unsyncedBefore, "未同步 \(s.unsyncedFiles) 段，測試前 \(ctx.unsyncedBefore) 段")
            }
            return "已刪除；未同步段數回到 \(ctx.unsyncedBefore)"
        }
        await check("22", "所有 notify 都解得開") {
            let bad = lock.locked { badNotifies }
            try expect(bad == 0, "\(bad) 則 notify 格式錯誤（可能被 MTU 截斷）")
            return "格式皆正確"
        }

        let list = lock.locked { checks }
        return Report(startedAt: started, finishedAt: Date(), deviceName: deviceName,
                      firmware: ctx.info?.firmware ?? "?", mtu: mtu(), checks: list)
    }

    // MARK: - 檢查框架

    private struct Fail: Error { let message: String; init(_ m: String) { message = m } }
    private struct Skip: Error { let message: String; init(_ m: String) { message = m } }

    private func expect(_ cond: Bool, _ message: @autoclosure () -> String) throws {
        if !cond { throw Fail(message()) }
    }

    private func check(_ id: String, _ title: String, _ body: () async throws -> String) async {
        let c: Check
        do {
            c = Check(id: id, title: title, outcome: .pass, detail: try await body())
        } catch let f as Fail {
            c = Check(id: id, title: title, outcome: .fail, detail: f.message)
        } catch let s as Skip {
            c = Check(id: id, title: title, outcome: .skip, detail: s.message)
        } catch {
            c = Check(id: id, title: title, outcome: .fail, detail: "\(error)")
        }
        lock.locked { checks.append(c) }
        onCheck?(c)
    }

    // MARK: - 收送

    private func takeReq() -> UInt8 {
        lock.locked {
            nextReq = nextReq == 0xFF ? 0xA0 : nextReq + 1
            return nextReq
        }
    }

    private func mark() -> Int { lock.locked { messages.count } }
    private func markPackets() -> Int { lock.locked { packets.count } }
    private func packetsSnapshot(since i: Int) -> [StreamPacket] { lock.locked { Array(packets.dropFirst(i)) } }

    /// 送出並等回應；`allowError` = false 時結果不是 ok 就算失敗。
    private func request(_ cmd: Command, allowError: Bool = false) async throws -> DeviceMessage.Response {
        let req = takeReq()
        let r = try await requestRaw(cmd.encode(reqID: req), op: cmd.opcode.rawValue, req: req)
        if !allowError, r.result != .ok { throw Fail("\(cmd.opcode) 回 \(r.result)") }
        return r
    }

    private func requestRaw(_ data: Data, op: UInt8, req: UInt8) async throws -> DeviceMessage.Response {
        let m = mark()
        send(data)
        let r = try await waitMessage(since: m) {
            if case let .response(r) = $0, r.reqID == req, r.rawOpcode == op { return r } else { return nil }
        }
        return r
    }

    private func waitMessage<T>(since start: Int, _ pick: @escaping (DeviceMessage) -> T?) async throws -> T {
        try await wait("等不到裝置的回應或事件（\(Int(timeout)) s）") {
            self.messages.dropFirst(start).lazy.compactMap(pick).first
        }
    }

    private func waitPacket(_ pick: @escaping (StreamPacket) -> Bool) async throws -> StreamPacket {
        try await wait("等不到對應的 Audio 封包") { self.packets.last(where: pick) }
    }

    /// 收集某段的 frame（依 seq），直到 `done` 成立。
    private func waitPackets(since start: Int, session: UInt32, resend: Bool,
                             until done: @escaping ([UInt32: Data]) -> Bool) async throws -> [UInt32: Data] {
        try await wait("補傳的 frame 沒有到齊") {
            let f = Self.collect(self.packets.dropFirst(start), session: session, resend: resend)
            return done(f) ? f : nil
        }
    }

    private func frames(session: UInt32, resend: Bool) -> [UInt32: Data] {
        lock.locked { Self.collect(packets[...], session: session, resend: resend) }
    }

    private static func collect(_ ps: ArraySlice<StreamPacket>, session: UInt32, resend: Bool) -> [UInt32: Data] {
        var out: [UInt32: Data] = [:]
        for p in ps where p.session == session && (p.flags & ProtocolV2.StreamFlags.resend != 0) == resend {
            for (i, f) in p.frames.enumerated() { out[p.seq + UInt32(i)] = f }
        }
        return out
    }

    private func listAll() async throws -> [FileEntry] {
        var all: [FileEntry] = []
        var start: UInt16 = 0
        while true {
            let r = try await request(.listFiles(startIndex: start))
            guard case let .files(total, s, entries) = r.body else { throw Fail("listFiles 回應格式錯誤") }
            try expect(s == start, "start_index \(s) ≠ \(start)")
            all += entries
            start = s + UInt16(entries.count)
            if entries.isEmpty || start >= total { return all }
        }
    }

    /// readFile 後收集分塊，要求從 offset 起連續。
    private func readFile(_ session: UInt32, offset: Int, length: Int, expect size: Int) async throws -> Data {
        let mc = lock.locked { chunks.count }
        let r = try await request(.readFile(session: session, offset: UInt32(offset), length: UInt32(length)))
        guard case let .readFile(n) = r.body else { throw Fail("readFile 回應沒有長度") }
        try expect(Int(n) == size, "回應長度 \(n)，應為 \(size)")
        return try await wait("檔案分塊沒有收齊") {
            var data = Data()
            for c in self.chunks.dropFirst(mc) where c.session == session {
                guard Int(c.offset) == offset + data.count else { return nil }
                data.append(c.data)
            }
            return data.count >= size ? data : nil
        }
    }

    private func wait<T>(_ failure: String, _ poll: @escaping () -> T?) async throws -> T {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let v = lock.locked(poll) { return v }
            if Date() > deadline { throw Fail(failure) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

extension NSLock {
    /// `withLock` 要 macOS 14 / iOS 17；套件支援 macOS 13，自己寫一個。
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
