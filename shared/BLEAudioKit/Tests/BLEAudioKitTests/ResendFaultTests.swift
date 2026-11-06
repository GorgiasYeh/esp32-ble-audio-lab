@testable import BLEAudioKit
import XCTest

private func frame(_ i: Int) -> Data { FakeEncoder.payload(index: UInt32(i), size: 60) }

// MARK: - FrameAssembler

final class FrameAssemblerTests: XCTestCase {
    func testInsertGapRecoverDuplicate() {
        let a = FrameAssembler(session: 1)
        XCTAssertEqual(a.insert(seq: 0, frame: frame(0)), .new)
        XCTAssertEqual(a.insert(seq: 3, frame: frame(3)), .new)
        XCTAssertEqual(a.missingCount, 2)
        XCTAssertEqual(a.insert(seq: 1, frame: frame(1)), .recovered)
        XCTAssertEqual(a.insert(seq: 1, frame: frame(1)), .duplicate)
        XCTAssertEqual(a.missingCount, 1)
        a.extend(to: 6)
        XCTAssertEqual(a.missingCount, 3)
        XCTAssertEqual(a.missingRanges(mergeGap: 0, limit: 5), [2 ... 2, 4 ... 5])
        XCTAssertEqual(a.missingRanges(limit: 5), [2 ... 5], "只隔 1 個就合併成一個請求")

        let decoded = BAF.decode(a.encodeBAF(startUnix: 7))!
        XCTAssertEqual(decoded.header.startUnix, 7)
        XCTAssertEqual(decoded.frames.map(\.isEmpty), [false, false, true, false, true, true], "缺的寫 len = 0")
    }

    func testMissingRangesMergeNearbyAndCapLength() {
        let a = FrameAssembler(session: 1)
        // 缺 2、5（中間只隔 2 個 → 合併）、30（隔太遠 → 另一段）
        for i in 0 ..< 40 where ![2, 5, 30].contains(i) { a.insert(seq: UInt32(i), frame: frame(i)) }
        XCTAssertEqual(a.missingRanges(mergeGap: 8, limit: 5), [2 ... 5, 30 ... 30])
        XCTAssertEqual(a.missingRanges(mergeGap: 1, limit: 5), [2 ... 2, 5 ... 5, 30 ... 30])

        let b = FrameAssembler(session: 1)
        b.insert(seq: 500, frame: frame(500)) // 中途才連上：開頭 500 個都缺
        XCTAssertEqual(b.missingRanges(maxLength: 200, limit: 3), [0 ... 199, 200 ... 399, 400 ... 499])
    }
}

// MARK: - 裝置端 resend / setFault

final class DeviceResendFaultTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.resend.device")

    private func makeDevice(_ edit: (inout VirtualDevice.Config) -> Void = { _ in }) -> (VirtualDevice, FakeTransport) {
        var cfg = VirtualDevice.Config()
        cfg.usesTimer = false
        cfg.makeEncoder = { FakeEncoder() }
        cfg.faultSeed = 1
        edit(&cfg)
        let d = VirtualDevice(config: cfg, queue: queue)
        let t = FakeTransport()
        d.transport = t
        return (d, t)
    }

    private func control(_ d: VirtualDevice, _ c: Command, req: UInt8 = 1) { d.handleControl(c.encode(reqID: req)) }

    func testResendPacksFramesWithFlag() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            d.shortPress()
            for _ in 0 ..< 9 { d.tick() } // frames 0...8
            t.audio.removeAll()
            control(d, .resend(session: 1, fromSeq: 2, toSeq: 8), req: 5)
            while d.resending { d.pumpFile() }
        }
        let packets = t.packets
        XCTAssertTrue(packets.allSatisfy { $0.flags == ProtocolV2.StreamFlags.resend })
        XCTAssertEqual(packets.map(\.seq), [2, 5, 8], "MTU 247：每包 3 個 60 bytes 的 frame")
        XCTAssertEqual(packets.flatMap(\.frames), (2 ... 8).map(frame))
        XCTAssertEqual(t.responses.last?.result, .ok)
        XCTAssertEqual(d.resendFramesSent, 7)
    }

    func testResendErrorsAndStoredSession() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            d.shortPress()
            for _ in 0 ..< 4 { d.tick() }
            control(d, .resend(session: 9, fromSeq: 0, toSeq: 1), req: 1)
            control(d, .resend(session: 1, fromSeq: 0, toSeq: 4), req: 2) // 目前只有 4 個 frame
            d.longPress()
            t.audio.removeAll()
            control(d, .resend(session: 1, fromSeq: 0, toSeq: 4), req: 3) // 已結束的段也能補
            while d.resending { d.pumpFile() }
        }
        XCTAssertEqual(t.responses.map(\.result), [.notFound, .badParam, .ok])
        XCTAssertEqual(t.packets.flatMap(\.frames).count, 5)
    }

    func testLiveHasPriorityOverResend() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            d.shortPress()
            for _ in 0 ..< 6 { d.tick() }
            t.accepting = false
            d.tick() // 即時 frame 卡在背壓佇列
            control(d, .resend(session: 1, fromSeq: 0, toSeq: 5))
            XCTAssertTrue(t.audio.count == 6)
            t.accepting = true
            d.pumpFile()
        }
        let p = t.packets
        XCTAssertEqual(p[6].seq, 6, "先補送即時 frame")
        XCTAssertEqual(p[6].flags & ProtocolV2.StreamFlags.resend, 0)
        XCTAssertEqual(p[7].flags, ProtocolV2.StreamFlags.resend)
    }

    func testSetFaultDropAndThrottle() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            control(d, .getInfo, req: 1)
            control(d, .setFault(dropPermille: 1000, disconnectAfterMs: 0, throttlePercent: 0), req: 2)
            d.shortPress()
            for _ in 0 ..< 10 { d.tick() }
            XCTAssertTrue(t.audio.isEmpty, "全部丟掉")
            XCTAssertEqual(d.faultDrops, 10)
            XCTAssertEqual(d.pendingCount, 0, "丟掉 ≠ 背壓，seq 照走")

            control(d, .setFault(dropPermille: 0, disconnectAfterMs: 0, throttlePercent: 100), req: 3)
            for _ in 0 ..< 5 { d.tick() }
            XCTAssertTrue(t.audio.isEmpty)
            XCTAssertEqual(d.pendingCount, 5, "降速 100%：全部卡在背壓佇列")

            control(d, .setFault(dropPermille: 0, disconnectAfterMs: 0, throttlePercent: 0), req: 4)
            d.tick()
        }
        XCTAssertEqual(t.packets.map(\.seq), Array(10 ... 15), "解除後補送背壓佇列，不跳號")
        XCTAssertEqual(t.responses.map(\.result), [.ok, .ok, .ok, .ok])
        if case let .info(i) = t.responses[0].body {
            XCTAssertEqual(i.capabilities & ProtocolV2.Capabilities.faultInjection, 1)
        } else { XCTFail("getInfo") }
    }

    func testDropRateIsRoughlyAsConfigured() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            control(d, .setFault(dropPermille: 100, disconnectAfterMs: 0, throttlePercent: 0))
            d.shortPress()
            for _ in 0 ..< 2000 { d.tick() }
        }
        let rate = Double(d.faultDrops) / 2000
        XCTAssertEqual(rate, 0.1, accuracy: 0.03)
        XCTAssertEqual(t.audio.count + d.faultDrops, 2000)
    }
}

// MARK: - ResendClient

final class ResendClientTests: XCTestCase {
    func testRequestsOneRangeAtATimeUntilComplete() {
        let a = FrameAssembler(session: 3)
        for i in [0, 1, 300] + Array(5 ... 20) { a.insert(seq: UInt32(i), frame: frame(i)) }
        let c = ResendClient()
        var sent: [Command] = []
        c.send = { sent.append($0) }
        let t0 = Date()
        c.poll(a, now: t0)
        c.poll(a, now: t0) // 進行中，不重複
        XCTAssertEqual(sent, [.resend(session: 3, fromSeq: 2, toSeq: 4)])

        // 補傳到範圍最後一個 → 立刻要下一段
        for i in 2 ... 4 { a.insert(seq: UInt32(i), frame: frame(i)) }
        c.handleResent(StreamPacket(session: 3, seq: 2, flags: 1, frames: (2 ... 4).map(frame)), assembler: a, now: t0)
        XCTAssertEqual(sent.last, .resend(session: 3, fromSeq: 21, toSeq: 220), "每次最多 200 個 frame")

        // 最後一包遺失：閒置逾時後重新檢查
        for i in 21 ... 100 { a.insert(seq: UInt32(i), frame: frame(i)) }
        c.handleResent(StreamPacket(session: 3, seq: 21, flags: 1, frames: [frame(21)]), assembler: a, now: t0)
        c.poll(a, now: t0.addingTimeInterval(1))
        XCTAssertEqual(sent.count, 2)
        c.poll(a, now: t0.addingTimeInterval(3))
        XCTAssertEqual(sent.last, .resend(session: 3, fromSeq: 101, toSeq: 299))
        XCTAssertEqual(c.requests, 3)
    }

    func testErrorsBusyAndLinkDown() {
        let a = FrameAssembler(session: 3)
        a.insert(seq: 5, frame: frame(5))
        let c = ResendClient()
        var sent: [Command] = []
        c.send = { sent.append($0) }
        let t0 = Date()
        c.poll(a, now: t0)
        c.handleResponse(.init(opcode: .resend, reqID: 1, result: .busy), now: t0)
        c.poll(a, now: t0.addingTimeInterval(0.5))
        XCTAssertEqual(sent.count, 1, "busy：等一下再試")
        c.poll(a, now: t0.addingTimeInterval(1.1))
        XCTAssertEqual(sent.count, 2)

        c.linkDown()
        XCTAssertNil(c.inFlight)
        c.poll(a, now: t0.addingTimeInterval(2))
        c.handleResponse(.init(opcode: .resend, reqID: 3, result: .notFound), now: t0)
        c.poll(a, now: t0.addingTimeInterval(10))
        XCTAssertEqual(sent.count, 3, "裝置找不到這段：不再要（結束後由讀檔補齊）")
    }
}

// MARK: - FileSyncClient：缺塊立刻重讀

final class FileSyncRereadTests: XCTestCase {
    func testGapTriggersSingleImmediateReread() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reread-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = Data((0 ..< 100).map { UInt8($0) })
        let entry = FileEntry(session: 1, startUnix: 0, frames: 1, size: 100, crc32: CRC32.checksum(data), markers: 0,
                              recording: false)
        let c = FileSyncClient(partialDirectory: dir)
        var sent: [Command] = []
        c.send = { sent.append($0) }
        c.start()
        c.handleResponse(.init(opcode: .listFiles, reqID: 1, result: .ok, body: .files(total: 1, startIndex: 0, entries: [entry])))
        c.handleResponse(.init(opcode: .readFile, reqID: 2, result: .ok, body: .readFile(length: 100)))
        let chunk = { (o: Int) in FileChunk(session: 1, offset: UInt32(o), data: data.subdata(in: o ..< min(100, o + 10))) }
        c.handleChunk(chunk(0))
        c.handleChunk(chunk(20)) // 10 遺失
        c.handleChunk(chunk(30)) // 舊傳輸還在送：已要求重讀，不重複送
        XCTAssertEqual(sent.last, .readFile(session: 1, offset: 10, length: 0))
        XCTAssertEqual(sent.filter { if case .readFile = $0 { true } else { false } }.count, 2)
        XCTAssertEqual(c.rereadCount, 1)

        c.handleResponse(.init(opcode: .readFile, reqID: 3, result: .ok, body: .readFile(length: 90)))
        for o in stride(from: 10, to: 90, by: 10) { c.handleChunk(chunk(o)) } // 最後一塊遺失
        c.deviceTransferIdle()
        XCTAssertEqual(sent.last, .readFile(session: 1, offset: 90, length: 0), "裝置傳完但沒收滿：立刻重讀")
        c.handleResponse(.init(opcode: .readFile, reqID: 4, result: .ok, body: .readFile(length: 10)))
        c.handleChunk(chunk(90))
        XCTAssertEqual(c.phase, .markers(session: 1))
    }
}

// MARK: - 端到端：10% 掉包 + 隨機斷線（P4 驗收）

/// 精簡版 App：即時串流 + 補傳放進 FrameAssembler，錄完由 FileSyncClient 拉回正本。
private final class FaultHarness: DeviceLinkDelegate {
    weak var link: LoopbackLink?
    var req: UInt8 = 0
    var assembler: FrameAssembler?
    let resend = ResendClient()
    let sync: FileSyncClient
    var stats = StatsTracker()
    var pulled: [FileSyncClient.Pulled] = []
    var lastStatus: StatusSnapshot?
    var drops = 0

    init(dir: URL) {
        sync = FileSyncClient(partialDirectory: dir)
        sync.stallTimeout = 0.5
        resend.idleTimeout = 0.2
        sync.send = { [weak self] in self?.send($0) }
        resend.send = { [weak self] in self?.send($0) }
        sync.onPulled = { [weak self] p in self?.pulled.append(p); return true }
    }

    func send(_ c: Command) {
        guard let link else { return }
        req &+= 1
        link.sendControl(c.encode(reqID: req))
    }

    func tick(now: Date = Date()) {
        resend.poll(assembler, now: now)
        sync.tick(now: now)
        if link?.state == .ready, sync.phase == .idle, lastStatus?.state == .idle, (lastStatus?.unsyncedFiles ?? 0) > 0 {
            sync.start()
        }
    }

    func link(_ link: DeviceLink, didChangeState state: LinkState) {
        guard state != .ready else { return }
        if state == .waitingReconnect { drops += 1 }
        resend.linkDown()
        sync.linkDown()
    }

    func link(_ link: DeviceLink, didReceiveAudio data: Data) {
        guard let p = StreamPacket.decode(data) else { return }
        if p.flags & ProtocolV2.StreamFlags.resend != 0 {
            guard let a = assembler, a.session == p.session else { return }
            for (i, f) in p.frames.enumerated() { a.insert(seq: p.seq + UInt32(i), frame: f) }
            stats.recordResent(p, byteCount: data.count)
            resend.handleResent(p, assembler: a)
            return
        }
        if assembler?.session != p.session { assembler = FrameAssembler(session: p.session) }
        for (i, f) in p.frames.enumerated() { assembler!.insert(seq: p.seq + UInt32(i), frame: f) }
        let lost = stats.lost
        stats.record(p, byteCount: data.count)
        if stats.lost > lost { resend.poll(assembler) }
    }

    func link(_ link: DeviceLink, didReceiveStatus data: Data) {
        switch DeviceMessage.decode(data) {
        case let .response(r)?:
            if r.opcode == .resend { resend.handleResponse(r) } else { sync.handleResponse(r) }
        case let .status(s)?:
            lastStatus = s
            if !s.syncing { sync.deviceTransferIdle() }
        case let .sessionStopped(session, frames, _, _)?:
            if assembler?.session == session { assembler?.extend(to: Int(frames)) }
        default: break
        }
    }

    func link(_ link: DeviceLink, didReceiveFile data: Data) {
        if let c = FileChunk.decode(data) { sync.handleChunk(c) }
    }

    func link(_ link: DeviceLink, event: String, detail: String) {}
}

final class FaultEndToEndTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.fault.e2e")

    /// 每 5 ms 在 queue 上跑一次 harness.tick，直到條件成立。
    private func run(_ h: FaultHarness, for seconds: TimeInterval? = nil, timeout: TimeInterval = 20,
                     until cond: @escaping () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(seconds ?? timeout)
        while Date() < deadline {
            if queue.sync(execute: { h.tick(); return cond() }) { return }
            Thread.sleep(forTimeInterval: 0.005)
        }
        if seconds == nil { XCTFail("等待逾時") }
    }

    func testTenPercentDropAndRandomDisconnectsEndWithCompleteFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fault-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = LoopbackLink.Config()
        cfg.connectDelay = 0.02
        cfg.faultReconnectDelay = 0.05
        cfg.device.makeEncoder = { FakeEncoder() }
        cfg.device.faultSeed = 42
        let link = LoopbackLink(queue: queue, config: cfg)
        let h = FaultHarness(dir: dir)
        h.link = link
        link.delegate = h
        link.connect()
        run(h) { link.state == .ready }

        queue.sync { h.send(.setFault(dropPermille: 100, disconnectAfterMs: 400, throttlePercent: 0)) }
        run(h) { link.device.fault.isActive }
        queue.sync { link.device.shortPress() }
        run(h, for: 3)
        let original: VirtualDevice.Recording = try queue.sync {
            link.device.longPress()
            return try XCTUnwrap(link.device.storedRecordings.first)
        }
        // App 從 sessionStopped 得知總長；若剛好在斷線中錯過事件，這裡直接用裝置的值。
        queue.sync { h.assembler?.extend(to: original.frames.count) }

        run(h) { (h.assembler?.missingCount ?? 1) == 0 && h.sync.completedCount == 1 && h.sync.phase == .idle }

        queue.sync {
            let d = link.device
            // 即時串流 + 補傳 → 與裝置上的每個 frame 相同
            XCTAssertEqual(h.assembler?.frames.map { $0 ?? Data() }, original.frames)
            // 讀檔拉回的正本 → byte 完全相同
            XCTAssertEqual(h.pulled.first?.data, original.fileData)
            XCTAssertTrue(d.storedRecordings.isEmpty)
            // 真的有故障發生、也真的靠補傳救回
            XCTAssertGreaterThan(d.faultDrops, 10)
            XCTAssertGreaterThanOrEqual(d.faultDisconnects, 3)
            XCTAssertGreaterThan(h.resend.requests, 0)
            XCTAssertGreaterThan(h.assembler?.recoveredCount ?? 0, 10)
            print("P4 e2e：frames \(original.frames.count)、丟 \(d.faultDrops) 個 notify、斷線 \(d.faultDisconnects) 次、"
                + "補傳請求 \(h.resend.requests) 次 / \(h.assembler!.recoveredCount) frame、讀檔重讀 \(h.sync.rereadCount) 次")
        }
    }
}
