@testable import BLEAudioKit
import XCTest

/// 配對畫面（ADR 0012 P1）：數字比對、PWR 確認 / 長按取消、逾時、忙碌中拒絕，對 C 版裝置邏輯（bap_devsim）測試。
final class CPairingTests: XCTestCase {
    private var dir: URL!
    private let idle: UInt8 = 1, recording: UInt8 = 2, info: UInt8 = 4, pairing: UInt8 = 6
    private let confirm: UInt8 = 1, waiting: UInt8 = 2, ok: UInt8 = 3, failed: UInt8 = 4

    override func setUpWithError() throws {
        guard FileManager.default.isExecutableFile(atPath: DevSim.binary.path) else {
            throw XCTSkip("找不到 \(DevSim.binary.path)；先執行 firmware/host_sim/run-tests.sh 或用 cmake 編譯")
        }
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("bap-pair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func request(_ sim: DevSim, _ code: UInt32) {
        sim.send("K", Data((0 ..< 4).map { UInt8(truncatingIfNeeded: code >> (8 * $0)) }))
    }

    /// 顯示配對碼 → PWR 短按確認（不會開始錄音）→ 等手機 → 成功 → 2 s 後回待機。
    func testConfirmWithShortPress() async throws {
        let sim = try DevSim(dir: dir)
        request(sim, 123_456)
        let v1 = await sim.waitFor {
            $0.screens.last?.screen == self.pairing && $0.screens.last?.pairPhase == self.confirm
                && $0.screens.last?.pairCode == 123_456 && ($0.screens.last?.pairSeconds ?? 0) > 0
        }
        XCTAssertTrue(v1, "顯示配對碼與倒數")

        sim.send("P")
        let v2 = await sim.waitFor { $0.pairReplies == [true] && $0.screens.last?.pairPhase == self.waiting }
        XCTAssertTrue(v2, "短按 = 確認")
        sim.send("P")  // 等待中再按：無作用
        sim.send("D", Data([1]))
        let v3 = await sim.waitFor { $0.screens.last?.pairPhase == self.ok }
        XCTAssertTrue(v3, "配對成功畫面")
        let v4 = await sim.waitFor(4) { $0.screens.last?.screen == self.idle }
        XCTAssertTrue(v4, "結果顯示後回待機")
        XCTAssertFalse(sim.snapshot { $0.screens.contains { $0.screen == self.recording } }, "配對畫面的 PWR 不會開始錄音")
        XCTAssertEqual(sim.snapshot { $0.pairReplies }, [true], "每個要求剛好回覆一次")
        sim.quit()
    }

    /// 長按取消 → 回覆拒絕、顯示失敗；觸控無作用。
    func testCancelWithLongPress() async throws {
        let sim = try DevSim(dir: dir)
        request(sim, 42)
        let v1 = await sim.waitFor { $0.screens.last?.pairCode == 42 }
        XCTAssertTrue(v1, "配對碼不足 6 位也照樣顯示（畫面補 0）")
        sim.send("T")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(sim.lastScreen?.screen, pairing, "觸控不會離開配對畫面")

        sim.send("L")
        let v2 = await sim.waitFor { $0.pairReplies == [false] && $0.screens.last?.pairPhase == self.failed }
        XCTAssertTrue(v2, "長按 = 取消")
        sim.send("D", Data([0]))  // BLE 層之後回報失敗：不再回覆
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(sim.snapshot { $0.pairReplies }, [false])
        XCTAssertNotEqual(sim.lastScreen?.screen, 0, "長按在配對畫面不會關機")
        sim.quit()
    }

    /// 沒人確認：逾時回覆拒絕。
    func testConfirmTimeout() async throws {
        let sim = try DevSim(dir: dir, pairConfirmMs: 300)
        request(sim, 999_999)
        let v = await sim.waitFor { $0.pairReplies == [false] && $0.screens.last?.pairPhase == self.failed }
        XCTAssertTrue(v, "逾時 = 拒絕")
        sim.quit()
    }

    /// 手機先放棄（斷線）：比對中收到失敗，仍回覆一次，顯示失敗。
    func testPeerGivesUpDuringConfirm() async throws {
        let sim = try DevSim(dir: dir)
        request(sim, 1)
        _ = await sim.waitFor { $0.screens.last?.pairPhase == self.confirm }
        sim.send("D", Data([0]))
        let v = await sim.waitFor { $0.pairReplies == [false] && $0.screens.last?.pairPhase == self.failed }
        XCTAssertTrue(v)
        sim.quit()
    }

    /// 錄音中不打斷錄音：直接拒絕，不顯示配對畫面（P1）。資訊頁會被配對畫面取代。
    func testRejectWhileRecordingAndReplaceInfoPage() async throws {
        let sim = try DevSim(dir: dir)
        sim.send("P")
        _ = await sim.waitFor { $0.screens.last?.screen == self.recording }
        request(sim, 5)
        let v1 = await sim.waitFor { $0.pairReplies == [false] }
        XCTAssertTrue(v1, "錄音中拒絕")
        XCTAssertEqual(sim.lastScreen?.screen, recording)
        sim.send("L")
        _ = await sim.waitFor { $0.screens.last?.screen == self.idle }

        sim.send("T")
        _ = await sim.waitFor { $0.screens.last?.screen == self.info }
        request(sim, 6)
        let v2 = await sim.waitFor { $0.screens.last?.screen == self.pairing }
        XCTAssertTrue(v2, "資訊頁時可以配對")
        sim.quit()
    }

    /// 沒在配對時收到結果（例如已綁定手機重新加密）：忽略。
    func testDoneWithoutRequestIgnored() async throws {
        let sim = try DevSim(dir: dir)
        sim.send("D", Data([1]))
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(sim.snapshot { $0.screens.contains { $0.screen == self.pairing } })
        XCTAssertTrue(sim.snapshot { $0.pairReplies.isEmpty })
        sim.quit()
    }
}

/// 配對模式、連線設定、重置、unpair（ADR 0012 P2），對 C 版裝置邏輯（bap_devsim）測試。
final class CPairingModeTests: XCTestCase {
    private var dir: URL!
    private let off: UInt8 = 0, idle: UInt8 = 1, info: UInt8 = 4, pairing: UInt8 = 6, settings: UInt8 = 7, reset: UInt8 = 8

    override func setUpWithError() throws {
        guard FileManager.default.isExecutableFile(atPath: DevSim.binary.path) else {
            throw XCTSkip("找不到 \(DevSim.binary.path)；先執行 firmware/host_sim/run-tests.sh 或用 cmake 編譯")
        }
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("bap-pairmode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func bonded(_ sim: DevSim, _ n: UInt8 = 1) async {
        sim.send("N", Data([n]))
        _ = await sim.waitFor { $0.screens.last?.bonds == n && $0.screens.last?.pairable == false }
    }

    private func openSettings(_ sim: DevSim) async -> Bool {
        sim.send("T")
        _ = await sim.waitFor { $0.screens.last?.screen == self.info }
        sim.send("X", Data([100, 180]))  // 資訊頁下方的「連線設定 ›」
        return await sim.waitFor { $0.screens.last?.screen == self.settings }
    }

    /// 出廠：開機就可配對（不逾時）；配對成功後只接受已綁定的手機，新的配對要求被拒絕。
    func testFactoryThenBonded() async throws {
        let sim = try DevSim(dir: dir)
        let v1 = await sim.waitFor { $0.pairable.last?.pairable == true && $0.pairable.last?.hasBonds == false }
        XCTAssertTrue(v1, "出廠可配對")
        XCTAssertEqual(sim.lastScreen?.pairable, true, "待機畫面顯示等待配對")
        XCTAssertEqual(sim.lastScreen?.pairModeMinutes, 0, "出廠不倒數")

        sim.send("K", Data([1, 0, 0, 0]))
        _ = await sim.waitFor { $0.screens.last?.screen == self.pairing }
        sim.send("P")
        sim.send("D", Data([1]))
        let v2 = await sim.waitFor { $0.pairable.last?.pairable == false && $0.pairable.last?.hasBonds == true }
        XCTAssertTrue(v2, "綁定後不再接受新配對")

        sim.send("K", Data([2, 0, 0, 0]))
        let v3 = await sim.waitFor { $0.pairReplies == [true, false] }
        XCTAssertTrue(v3, "一般模式的配對要求直接拒絕")
        sim.quit()
    }

    /// 資訊頁下方 → 連線設定 → 左 = 配對模式（3 分鐘倒數），長按取消配對模式（不關機）。
    func testPairingModeFromSettings() async throws {
        let sim = try DevSim(dir: dir)
        await bonded(sim)
        let opened = await openSettings(sim)
        XCTAssertTrue(opened, "資訊頁下方進入連線設定")
        sim.send("X", Data([30, 100]))
        let v1 = await sim.waitFor {
            $0.screens.last?.screen == self.idle && $0.screens.last?.pairable == true && $0.screens.last?.pairModeMinutes == 3
        }
        XCTAssertTrue(v1, "配對模式：等待配對、剩 3 分")
        XCTAssertEqual(sim.snapshot { $0.pairable.last?.pairable }, true)

        sim.send("L")
        let v2 = await sim.waitFor { $0.pairable.last?.pairable == false }
        XCTAssertTrue(v2, "長按結束配對模式")
        XCTAssertNotEqual(sim.lastScreen?.screen, off, "長按不會關機")

        // 配對模式中加入新手機 → 自動結束配對模式
        _ = await openSettings(sim)
        sim.send("X", Data([30, 100]))
        _ = await sim.waitFor { $0.pairable.last?.pairable == true }
        sim.send("K", Data([3, 0, 0, 0]))
        _ = await sim.waitFor { $0.screens.last?.screen == self.pairing }
        sim.send("P")
        sim.send("D", Data([1]))
        let v3 = await sim.waitFor { $0.pairable.last?.pairable == false && $0.screens.last?.bonds == 2 }
        XCTAssertTrue(v3, "加入第二支後結束配對模式")
        sim.quit()
    }

    /// 資訊頁其他位置照舊（觸控播放）；連線設定短按 PWR 不會開始錄音、長按返回。
    func testSettingsPageKeys() async throws {
        let sim = try DevSim(dir: dir)
        await bonded(sim)
        _ = await openSettings(sim)
        sim.send("P")
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(sim.lastScreen?.screen, settings, "短按無作用")
        sim.send("L")
        let v = await sim.waitFor { $0.screens.last?.screen == self.idle }
        XCTAssertTrue(v, "長按返回")
        sim.quit()
    }

    /// 重置：右 = 重置確認；長按取消回連線設定；短按確認 → 清除綁定、回到出廠（錄音保留）。
    func testReset() async throws {
        let sim = try DevSim(dir: dir)
        sim.subscribe()
        _ = try await sim.request(.startRecording)
        try await Task.sleep(nanoseconds: 200_000_000)
        _ = try await sim.request(.stopRecording)
        await bonded(sim, 2)

        _ = await openSettings(sim)
        sim.send("X", Data([170, 100]))
        let v1 = await sim.waitFor { $0.screens.last?.screen == self.reset }
        XCTAssertTrue(v1, "重置確認")
        sim.send("L")
        let v2 = await sim.waitFor { $0.screens.last?.screen == self.settings }
        XCTAssertTrue(v2, "長按取消回連線設定")
        XCTAssertEqual(sim.snapshot { $0.clearedBonds }, 0)

        sim.send("X", Data([170, 100]))
        _ = await sim.waitFor { $0.screens.last?.screen == self.reset }
        sim.send("P")
        let v3 = await sim.waitFor { $0.clearedBonds == 1 && $0.pairable.last?.pairable == true && $0.pairable.last?.hasBonds == false }
        XCTAssertTrue(v3, "清除綁定、回到出廠")
        let r = try await sim.request(.listFiles(startIndex: 0))
        if case let .files(total, _, _) = r.body { XCTAssertEqual(total, 1, "錄音保留") } else { XCTFail("listFiles 回應 \(r)") }
        sim.quit()
    }

    /// unpair：先回應 ok，再要求傳輸層刪除這支手機；最後一支被移除就回到出廠。
    func testUnpairCommand() async throws {
        let sim = try DevSim(dir: dir)
        sim.subscribe()
        await bonded(sim)
        let r = try await sim.request(.unpair)
        XCTAssertEqual(r.result, .ok)
        let v = await sim.waitFor { $0.unpaired == 1 && $0.pairable.last?.pairable == true }
        XCTAssertTrue(v, "解除後回到出廠、可配對")
        sim.quit()
    }

    /// 連線設定 30 s 沒操作自動返回（用預設值太久，這裡只確認不在資訊頁時下方觸控不會進入）。
    func testBottomTouchOnlyFromInfoPage() async throws {
        let sim = try DevSim(dir: dir)
        await bonded(sim)
        sim.send("X", Data([100, 180]))  // 待機時：叫出資訊頁，不是連線設定
        let v = await sim.waitFor { $0.screens.last?.screen == self.info }
        XCTAssertTrue(v)
        sim.quit()
    }
}
