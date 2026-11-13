@testable import BLEAudioKit
import XCTest

/// 本機試聽與同步後保留（ADR 0010），對 C 版裝置邏輯（bap_devsim）測試。
final class CPlaybackTests: XCTestCase {
    private var dir: URL!

    // bap_screen_t
    private let idle: UInt8 = 1, info: UInt8 = 4, playing: UInt8 = 5

    override func setUpWithError() throws {
        guard FileManager.default.isExecutableFile(atPath: DevSim.binary.path) else {
            throw XCTSkip("找不到 \(DevSim.binary.path)；先執行 firmware/host_sim/run-tests.sh 或用 cmake 編譯")
        }
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("bap-play-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    /// 錄一小段；回傳 session 與 frame 數。
    private func record(_ sim: DevSim, seconds: Double = 0.4) async throws -> (UInt32, UInt32) {
        let r = try await sim.request(.startRecording)
        guard case let .session(s) = r.body else { throw XCTSkip("沒有 session") }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        _ = try await sim.request(.stopRecording)
        let list = try await sim.request(.listFiles(startIndex: 0))
        guard case let .files(_, _, entries) = list.body, let e = entries.first(where: { $0.session == s }) else {
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "清單沒有 session \(s)"])
        }
        return (s, e.frames)
    }

    private func bafFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".BAF") }.sorted()
    }

    /// 觸控兩下（待機 → 資訊頁 → 播放）。
    private func touchToPlay(_ sim: DevSim) async {
        sim.send("T")
        _ = await sim.waitFor { $0.screens.last?.screen == self.info }
        sim.send("T")
    }

    /// deleteFile 後：App 看不到（清單、未同步數、readFile、再刪皆 not_found），檔案仍留著，重開機後仍可播。
    func testDeleteKeepsSyncedFileForPlayback() async throws {
        var sim = try DevSim(dir: dir)
        sim.subscribe()
        let (s, frames) = try await record(sim)
        let v1 = try await sim.request(.deleteFile(session: s)).result
        XCTAssertEqual(v1, .ok)

        let list = try await sim.request(.listFiles(startIndex: 0))
        guard case let .files(total, _, _) = list.body else { return XCTFail("listFiles 格式") }
        XCTAssertEqual(total, 0, "已同步的段 App 看不到")
        let v2 = try await sim.request(.deleteFile(session: s)).result
        XCTAssertEqual(v2, .notFound)
        let v3 = try await sim.request(.readFile(session: s, offset: 0, length: 0)).result
        XCTAssertEqual(v3, .notFound)
        let v4 = try await sim.request(.getMarkers(session: s, startIndex: 0)).result
        XCTAssertEqual(v4, .notFound)
        XCTAssertEqual(bafFiles().count, 1, "檔案保留在裝置上")
        sim.quit()

        sim = try DevSim(dir: dir)  // 重開機：.INF 的已同步旗標要讀得回來
        sim.subscribe()
        let again = try await sim.request(.listFiles(startIndex: 0))
        guard case let .files(total2, _, _) = again.body else { return XCTFail("listFiles 格式") }
        XCTAssertEqual(total2, 0)
        XCTAssertTrue(sim.snapshot { $0.logs.contains { $0.contains("1 段已同步保留") } })

        await touchToPlay(sim)
        let v5 = await sim.waitFor { $0.plays.last != nil && $0.plays.last! != nil }
        XCTAssertTrue(v5)
        let play = try XCTUnwrap(sim.snapshot { $0.plays.last } ?? nil)
        XCTAssertEqual(play.frames, frames)
        XCTAssertTrue(play.path.hasSuffix(String(format: "%08X.BAF", s)), play.path)
        XCTAssertEqual(sim.lastScreen?.screen, playing)
        XCTAssertEqual(sim.lastScreen?.playSession, s)

        sim.send("E")  // 播完
        let v6 = await sim.waitFor { $0.screens.last?.screen == self.idle }
        XCTAssertTrue(v6, "播完回待機")
        sim.quit()
    }

    /// 播放中 PWR 短按、長按都是退出（不錄音、不關機）；中間觸控暫停 / 繼續；App 開始錄音會先停止播放；
    /// 沒有錄音時資訊頁觸控不播。
    func testPlayerExitAndPause() async throws {
        let sim = try DevSim(dir: dir)
        sim.subscribe()

        sim.send("T")
        let v7 = await sim.waitFor { $0.screens.last?.screen == self.info }
        XCTAssertTrue(v7)
        XCTAssertEqual(sim.lastScreen?.canPlay, false)
        sim.send("T")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(sim.snapshot { $0.plays.isEmpty }, "沒有錄音時不播")

        let (s, _) = try await record(sim)
        let starts = { (sim: DevSim) in sim.messages.filter { if case .sessionStarted = $0 { true } else { false } }.count }
        let startsBefore = sim.snapshot(starts)

        for (key, what) in [("P", "短按"), ("L", "長按")] {
            XCTAssertEqual(sim.lastScreen?.screen, idle, "\(what)：從待機開始")
            let n = sim.snapshot { $0.plays.count }
            await touchToPlay(sim)
            let v8 = await sim.waitFor { $0.screens.last?.screen == self.playing }
            XCTAssertTrue(v8, "\(what)：進入播放")
            XCTAssertEqual(sim.lastScreen?.playSession, s)
            sim.send(Character(key))
            let v9 = await sim.waitFor { $0.plays.count == n + 2 && $0.plays.last! == nil }
            XCTAssertTrue(v9, "\(what)：送出停止")
            let v10 = await sim.waitFor { $0.screens.last?.screen == self.idle }
            XCTAssertTrue(v10, "\(what)：回待機（沒關機）")
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(sim.snapshot(starts), startsBefore, "播放中按 PWR 不會開始錄音")

        // 中間觸控：暫停、再按繼續；不會停止
        await touchToPlay(sim)
        let v11 = await sim.waitFor { $0.screens.last?.screen == self.playing }
        XCTAssertTrue(v11)
        let n = sim.snapshot { $0.plays.count }
        touch(sim, .center)
        let v12 = await sim.waitFor { $0.pauses == [true] && $0.screens.last?.paused == true }
        XCTAssertTrue(v12, "暫停")
        touch(sim, .center)
        let v13 = await sim.waitFor { $0.pauses == [true, false] && $0.screens.last?.paused == false }
        XCTAssertTrue(v13, "繼續")
        XCTAssertEqual(sim.snapshot { $0.plays.count }, n, "暫停不是停止")

        // 播放中 App 開始錄音：先停止播放
        let r = try await sim.request(.startRecording)
        XCTAssertEqual(r.result, .ok)
        XCTAssertTrue(sim.snapshot { $0.plays.count == n + 1 && $0.plays.last! == nil }, "開始錄音前先停止播放")
        _ = try await sim.request(.stopRecording)
        sim.quit()
    }

    private enum Zone: UInt8 { case center = 0, left = 1, right = 2 }
    private func touch(_ sim: DevSim, _ z: Zone) { sim.send("T", Data([z.rawValue])) }

    /// 播放清單由新到舊、混合未同步與已同步保留：右 = 下一段（較舊）、左 = 上一段（較新），
    /// 到底不動、到頂重播；播完自動接下一段，最舊的播完回待機；暫停中換段會直接播。
    func testPlayerNavigatesNewestFirst() async throws {
        let sim = try DevSim(dir: dir)
        sim.subscribe()
        var ss: [UInt32] = []
        for _ in 0 ..< 3 { ss.append(try await record(sim, seconds: 0.2).0) }
        let v0 = try await sim.request(.deleteFile(session: ss[1])).result  // 中間那段變成已同步保留
        XCTAssertEqual(v0, .ok)
        let (a, b, c) = (ss[0], ss[1], ss[2])

        func playing(_ s: UInt32, _ index: UInt16) async -> Bool {
            await sim.waitFor {
                guard let p = $0.plays.last, let p, let sc = $0.screens.last else { return false }
                return p.path.hasSuffix(String(format: "%08X.BAF", s)) && sc.screen == self.playing
                    && sc.playSession == s && sc.index == index && sc.count == 3
            }
        }

        await touchToPlay(sim)
        let v1 = await playing(c, 1)
        XCTAssertTrue(v1, "從最新開始")
        touch(sim, .right)
        let v2 = await playing(b, 2)
        XCTAssertTrue(v2, "下一段（已同步保留的也在清單裡）")
        touch(sim, .right)
        let v3 = await playing(a, 3)
        XCTAssertTrue(v3)
        let n = sim.snapshot { $0.plays.count }
        touch(sim, .right)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(sim.snapshot { $0.plays.count }, n, "最舊的再按下一段：不動")

        touch(sim, .left)
        let v4 = await playing(b, 2)
        XCTAssertTrue(v4, "上一段")
        touch(sim, .left)
        let v5 = await playing(c, 1)
        XCTAssertTrue(v5)
        let m = sim.snapshot { $0.plays.count }
        touch(sim, .left)
        let v6 = await sim.waitFor { $0.plays.count == m + 1 }
        XCTAssertTrue(v6, "最新的再按上一段：從頭重播")

        touch(sim, .center)
        let v7 = await sim.waitFor { $0.screens.last?.paused == true }
        XCTAssertTrue(v7)
        touch(sim, .right)
        let v8 = await playing(b, 2)
        XCTAssertTrue(v8, "暫停中換段")
        XCTAssertEqual(sim.lastScreen?.paused, false, "換段後是播放狀態")

        sim.send("E")
        let v9 = await playing(a, 3)
        XCTAssertTrue(v9, "播完自動接下一段")
        sim.send("E")
        let v10 = await sim.waitFor { $0.screens.last?.screen == self.idle }
        XCTAssertTrue(v10, "最舊的播完回待機")
        XCTAssertTrue(sim.snapshot { $0.logs.contains("全部播完") })
        sim.quit()
    }

    /// 剩餘空間不夠時，從最舊的已同步段開始刪；未同步的段不動。
    func testReclaimDeletesOldestSyncedFirst() async throws {
        let sim = try DevSim(dir: dir)
        sim.subscribe()
        var sessions: [UInt32] = []
        for _ in 0 ..< 3 {
            let (s, _) = try await record(sim, seconds: 0.2)
            sessions.append(s)
            let v12 = try await sim.request(.deleteFile(session: s)).result
            XCTAssertEqual(v12, .ok)
        }
        let (unsynced, _) = try await record(sim, seconds: 0.2)
        XCTAssertEqual(bafFiles().count, 4)

        sim.setFreeBytes(1_000_000)  // 低於預設門檻（60 分鐘 ≈ 11 MB）
        let r = try await sim.request(.startRecording)  // 開始錄音前回收
        XCTAssertEqual(r.result, .ok)
        _ = try await sim.request(.stopRecording)

        let freed = sim.snapshot { $0.logs.filter { $0.contains("釋放已同步") } }
        XCTAssertEqual(freed.count, 3, "\(freed)")
        for (log, s) in zip(freed, sessions) { XCTAssertTrue(log.contains("session=\(s)"), "由舊到新：\(freed)") }
        let left = bafFiles()
        XCTAssertTrue(left.contains(String(format: "%08X.BAF", unsynced)), "未同步的段不能刪：\(left)")
        XCTAssertEqual(left.count, 2, "剩下未同步的那段與剛錄的這段：\(left)")
        sim.quit()
    }
}
