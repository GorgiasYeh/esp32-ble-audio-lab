@testable import BLEAudioKit
import XCTest

/// 對 C 版韌體裝置邏輯（firmware/components/bap_device）執行協定自我測試。
/// 透過 host 模擬器 `bap_devsim`（firmware/host_sim）以 stdin / stdout 代替 BLE。
/// 先編譯：`cmake -S firmware/host_sim -B firmware/host_sim/build -G Ninja && cmake --build firmware/host_sim/build`
/// （或 `firmware/host_sim/run-tests.sh`）。找不到執行檔時略過。
final class DevSim {
    static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static var binary: URL {
        if let p = ProcessInfo.processInfo.environment["BAP_DEVSIM"] { return URL(fileURLWithPath: p) }
        return repo.appendingPathComponent("firmware/host_sim/build/bap_devsim")
    }

    let process = Process()
    private let stdin = Pipe(), stdout = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var reqID: UInt8 = 100
    private(set) var messages: [DeviceMessage] = []
    private(set) var audio: [StreamPacket] = []
    private(set) var chunks: [FileChunk] = []
    private(set) var logs: [String] = []
    /// 'U'：畫面模型（screen 對應 bap_screen_t：0 關機、1 待機、2 錄音、3 同步、4 資訊、5 播放、6 配對、7 連線設定、8 重置確認）。
    struct Screen: Equatable {
        var screen: UInt8; var canPlay: Bool; var playSession: UInt32
        var paused = false; var index: UInt16 = 0; var count: UInt16 = 0
        /// 配對（ADR 0012）：phase 對應 bap_pair_phase_t（0 無、1 比對、2 等手機、3 成功、4 失敗）。
        var pairPhase: UInt8 = 0; var pairCode: UInt32 = 0; var pairSeconds: UInt8 = 0
        var pairable = false; var pairModeMinutes: UInt8 = 0; var bonds: UInt8 = 0
    }
    private(set) var screens: [Screen] = []
    /// 'Y'：試聽開始（frames、路徑）或停止（nil）。
    struct Play: Equatable { var frames: UInt32; var path: String }
    private(set) var plays: [Play?] = []
    /// 'Y' 2：暫停（true）/ 繼續（false）。
    private(set) var pauses: [Bool] = []
    /// 'W'：待機狀態變化（ADR 0011）。
    private(set) var standby: [Bool] = []
    /// 'R'：配對回覆（ADR 0012）。
    private(set) var pairReplies: [Bool] = []
    /// 'K'：可配對狀態（pairable, has_bonds）；'X' 清除全部綁定、'Z' 解除這支手機的次數。
    private(set) var pairable: [(pairable: Bool, hasBonds: Bool)] = []
    private(set) var clearedBonds = 0, unpaired = 0
    /// 有設定時 notify 轉給自我測試（App 的 RxController 做的事）。
    var selfTest: ProtocolSelfTest?

    init(dir: URL, mtu: Int = 247, autoOffMs: Int? = nil, pairConfirmMs: Int? = nil) throws {
        process.executableURL = Self.binary
        var args = [dir.path, String(mtu)]
        if autoOffMs != nil || pairConfirmMs != nil { args.append(String(autoOffMs ?? 0)) }
        if let pairConfirmMs { args.append(String(pairConfirmMs)) }
        process.arguments = args
        process.standardInput = stdin
        process.standardOutput = stdout
        stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { h.readabilityHandler = nil; return }  // EOF：不解除會一直被呼叫
            guard let self else { return }
            self.consume(d)
        }
        try process.run()
    }

    deinit { kill() }

    func kill() {
        stdout.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL); waitExit() }
    }

    func quit() {
        send("Q")
        waitExit()
        stdout.fileHandleForReading.readabilityHandler = nil
    }

    /// 不用 waitUntilExit：它靠目前執行緒的 RunLoop 收結束通知，在 async 測試（協作執行緒、沒有 RunLoop）裡偶爾永遠等不到。
    private func waitExit(timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { usleep(10_000) }
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
    }

    func send(_ type: Character, _ payload: Data = Data()) {
        var f = Data([type.asciiValue!, UInt8(payload.count & 0xFF), UInt8(payload.count >> 8)])
        f.append(payload)
        lock.locked { try? stdin.fileHandleForWriting.write(contentsOf: f) }
    }

    func subscribe(_ on: Bool = true) { send("S", Data([on ? 1 : 0])) }
    func control(_ data: Data) { send("C", data) }

    private func consume(_ d: Data) {
        lock.lock()
        buffer.append(d)
        var frames: [(UInt8, Data)] = []
        while buffer.count >= 3 {
            let b = [UInt8](buffer.prefix(3))
            let n = Int(b[1]) | Int(b[2]) << 8
            guard buffer.count >= 3 + n else { break }
            frames.append((b[0], Data(buffer.dropFirst(3).prefix(n))))
            buffer = Data(buffer.dropFirst(3 + n))
        }
        let test = selfTest
        for (type, payload) in frames {
            switch type {
            case UInt8(ascii: "T"): if let m = DeviceMessage.decode(payload) { messages.append(m) }
            case UInt8(ascii: "A"): if let p = StreamPacket.decode(payload) { audio.append(p) }
            case UInt8(ascii: "F"): if let c = FileChunk.decode(payload) { chunks.append(c) }
            case UInt8(ascii: "G"): logs.append(String(decoding: payload, as: UTF8.self))
            case UInt8(ascii: "U") where payload.count >= 8:
                let b = [UInt8](payload)
                var sc = Screen(screen: b[0], canPlay: b[3] != 0,
                                playSession: UInt32(b[4]) | UInt32(b[5]) << 8 | UInt32(b[6]) << 16 | UInt32(b[7]) << 24)
                if b.count >= 13 {
                    sc.paused = b[8] != 0
                    sc.index = UInt16(b[9]) | UInt16(b[10]) << 8
                    sc.count = UInt16(b[11]) | UInt16(b[12]) << 8
                }
                if b.count >= 19 {
                    sc.pairPhase = b[13]
                    sc.pairCode = UInt32(b[14]) | UInt32(b[15]) << 8 | UInt32(b[16]) << 16 | UInt32(b[17]) << 24
                    sc.pairSeconds = b[18]
                }
                if b.count >= 22 {
                    sc.pairable = b[19] != 0
                    sc.pairModeMinutes = b[20]
                    sc.bonds = b[21]
                }
                screens.append(sc)
            case UInt8(ascii: "W"): standby.append(payload.first == 1)
            case UInt8(ascii: "R"): pairReplies.append(payload.first == 1)
            case UInt8(ascii: "K") where payload.count >= 2:
                let b = [UInt8](payload)
                pairable.append((b[0] != 0, b[1] != 0))
            case UInt8(ascii: "X"): clearedBonds += 1
            case UInt8(ascii: "Z"): unpaired += 1
            case UInt8(ascii: "Y"):
                let b = [UInt8](payload)
                if b.first == 2, b.count >= 2 {
                    pauses.append(b[1] != 0)
                } else if b.first == 1, b.count >= 5 {
                    let frames = UInt32(b[1]) | UInt32(b[2]) << 8 | UInt32(b[3]) << 16 | UInt32(b[4]) << 24
                    plays.append(Play(frames: frames, path: String(decoding: b[5...], as: UTF8.self)))
                } else {
                    plays.append(nil)
                }
            default: break
            }
        }
        lock.unlock()
        for (type, payload) in frames {
            switch type {
            case UInt8(ascii: "T"): test?.receiveStatus(payload)
            case UInt8(ascii: "A"): test?.receiveAudio(payload)
            case UInt8(ascii: "F"): test?.receiveFile(payload)
            default: break
            }
        }
    }

    func snapshot<T>(_ f: (DevSim) -> T) -> T { lock.locked { f(self) } }

    /// 等到條件成立（逾時回 false）。
    func waitFor(_ timeout: TimeInterval = 2, _ cond: (DevSim) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if snapshot(cond) { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    var lastScreen: Screen? { snapshot { $0.screens.last } }

    func setFreeBytes(_ n: UInt64) { send("B", Data((0 ..< 8).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) })) }

    /// 送指令並等回應（不經自我測試，給恢復測試用）。
    func request(_ cmd: Command, timeout: TimeInterval = 3) async throws -> DeviceMessage.Response {
        let id: UInt8 = lock.locked { reqID &+= 1; return reqID }
        control(cmd.encode(reqID: id))
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let r: DeviceMessage.Response? = snapshot { s in
                s.messages.lazy.compactMap { if case let .response(r) = $0, r.reqID == id { r } else { nil } }.first
            }
            if let r { return r }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "DevSim", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(cmd) 逾時；log：\(logs.suffix(5))"])
    }

    func readWhole(session: UInt32, size: Int) async throws -> Data {
        let start = snapshot { $0.chunks.count }
        let r = try await request(.readFile(session: session, offset: 0, length: 0))
        XCTAssertEqual(r.result, .ok)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let got = snapshot { $0.chunks.dropFirst(start).filter { $0.session == session } }
            if got.reduce(0, { $0 + $1.data.count }) >= size {
                return got.sorted { $0.offset < $1.offset }.reduce(into: Data()) { $0.append($1.data) }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "DevSim", code: 2, userInfo: [NSLocalizedDescriptionKey: "讀檔逾時"])
    }

    /// 與 host_sim/main.c 的 fake_frame 相同。
    static func fakeFrame(_ seq: UInt32) -> Data {
        let n = 30 + Int((seq &* 7) % 65)
        return Data((0 ..< n).map { UInt8(truncatingIfNeeded: seq &* 31 &+ UInt32($0) &* 17 &+ 1) })
    }
}

final class CFirmwareSelfTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        guard FileManager.default.isExecutableFile(atPath: DevSim.binary.path) else {
            throw XCTSkip("找不到 \(DevSim.binary.path)；先執行 firmware/host_sim/run-tests.sh 或用 cmake 編譯")
        }
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("bap-devsim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func describe(_ r: ProtocolSelfTest.Report) -> String {
        r.checks.filter { $0.outcome != .pass }.map { "\($0.id) \($0.title)：\($0.detail)" }.joined(separator: "\n")
    }

    /// 22 項自我測試全過；測試前用 PWR 錄的一段（使用者的錄音）不受影響。
    func testCDeviceLogicPassesProtocolSelfTest() async throws {
        let sim = try DevSim(dir: dir)
        sim.subscribe()
        sim.send("P")
        try await Task.sleep(nanoseconds: 300_000_000)
        sim.send("L")
        try await Task.sleep(nanoseconds: 100_000_000)
        let before = try await sim.request(.listFiles(startIndex: 0))
        guard case let .files(total, _, entries) = before.body else { return XCTFail("listFiles 沒有內容") }
        XCTAssertEqual(total, 1)

        let test = ProtocolSelfTest(send: { [weak sim] in sim?.control($0) }, mtu: { 247 })
        test.recordSeconds = 1.5
        sim.selfTest = test
        let report = await test.run()
        sim.selfTest = nil
        print(report.markdown)
        XCTAssertTrue(report.allPassed, describe(report) + "\nC log：\n" + sim.snapshot { $0.logs.joined(separator: "\n") })
        XCTAssertEqual(report.checks.count, 22)
        XCTAssertEqual(report.firmware, "host-sim-0.1")

        let after = try await sim.request(.listFiles(startIndex: 0))
        guard case let .files(_, _, left) = after.body else { return XCTFail("listFiles 沒有內容") }
        XCTAssertEqual(left, entries, "只刪測試自己錄的那一段")
        sim.quit()
    }

    /// 錄音中斷電（SIGKILL，緩衝區沒寫出）：重開後恢復成可讀的檔案，CRC 對得上，編號不重複。
    func testPowerLossDuringRecordingIsRecovered() async throws {
        var sim = try DevSim(dir: dir)
        sim.subscribe()
        let start = try await sim.request(.startRecording)
        guard case let .session(s) = start.body else { return XCTFail("沒有 session") }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        sim.kill()

        sim = try DevSim(dir: dir)
        sim.subscribe()
        let list = try await sim.request(.listFiles(startIndex: 0))
        guard case let .files(total, _, entries) = list.body, let e = entries.first else { return XCTFail("沒有檔案") }
        XCTAssertEqual(total, 1)
        XCTAssertEqual(e.session, s)
        XCTAssertFalse(e.recording)
        XCTAssertGreaterThan(e.frames, 0, "至少留下已寫出的 frame")
        XCTAssertTrue(sim.snapshot { $0.logs.contains { $0.contains("恢復") } })

        let data = try await sim.readWhole(session: e.session, size: Int(e.size))
        XCTAssertEqual(data.count, Int(e.size))
        XCTAssertEqual(CRC32.checksum(data), e.crc32)
        let baf = try XCTUnwrap(BAF.decode(data))
        XCTAssertEqual(baf.frames.count, Int(e.frames))
        for (i, f) in baf.frames.enumerated() { XCTAssertEqual(f, DevSim.fakeFrame(UInt32(i)), "frame \(i)") }

        let next = try await sim.request(.startRecording)
        guard case let .session(s2) = next.body else { return XCTFail("沒有 session") }
        XCTAssertGreaterThan(s2, s, "斷電後編號不重複")
        sim.quit()
    }

    /// 背壓與補傳：已結束的段也能補傳（從檔案掃描到指定 seq），內容與檔案相同。
    func testResendFromFinishedSession() async throws {
        let sim = try DevSim(dir: dir, mtu: 185)
        sim.subscribe()
        let start = try await sim.request(.startRecording)
        guard case let .session(s) = start.body else { return XCTFail("沒有 session") }
        try await Task.sleep(nanoseconds: 600_000_000)
        _ = try await sim.request(.stopRecording)
        let mark = sim.snapshot { $0.audio.count }
        _ = try await sim.request(.resend(session: s, fromSeq: 5, toSeq: 20))
        try await Task.sleep(nanoseconds: 300_000_000)
        let resent = sim.snapshot { $0.audio.dropFirst(mark).filter { $0.flags == ProtocolV2.StreamFlags.resend } }
        var got: [UInt32: Data] = [:]
        for p in resent {
            XCTAssertLessThanOrEqual(p.encode().count, 182, "封包不超過 MTU − 3")
            for (i, f) in p.frames.enumerated() { got[p.seq + UInt32(i)] = f }
        }
        XCTAssertEqual(Set(got.keys), Set(5 ... 20))
        for seq in UInt32(5) ... 20 { XCTAssertEqual(got[seq], DevSim.fakeFrame(seq)) }
        let bad = try await sim.request(.resend(session: s, fromSeq: 0, toSeq: 100_000), timeout: 1)
        XCTAssertEqual(bad.result, .badParam)
        sim.quit()
    }
}
