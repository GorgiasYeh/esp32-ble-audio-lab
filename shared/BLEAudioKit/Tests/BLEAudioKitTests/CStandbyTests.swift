@testable import BLEAudioKit
import XCTest

/// 待機省電（ADR 0011）：待機狀態通知與「待機且沒連線」自動關機，對 C 版裝置邏輯（bap_devsim）測試。
final class CStandbyTests: XCTestCase {
    private var dir: URL!
    private let off: UInt8 = 0, recording: UInt8 = 2, playing: UInt8 = 5

    override func setUpWithError() throws {
        guard FileManager.default.isExecutableFile(atPath: DevSim.binary.path) else {
            throw XCTSkip("找不到 \(DevSim.binary.path)；先執行 firmware/host_sim/run-tests.sh 或用 cmake 編譯")
        }
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("bap-standby-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    /// 開機就是待機；錄音、播放時離開待機，結束後回到待機。
    func testStandbyFollowsActivity() async throws {
        let sim = try DevSim(dir: dir)
        sim.subscribe()
        let v1 = await sim.waitFor { $0.standby == [true] }
        XCTAssertTrue(v1, "開機進入待機")

        _ = try await sim.request(.startRecording)
        let v2 = await sim.waitFor { $0.standby.last == false }
        XCTAssertTrue(v2, "錄音中不是待機")
        try await Task.sleep(nanoseconds: 300_000_000)
        _ = try await sim.request(.stopRecording)
        let v3 = await sim.waitFor { $0.standby.last == true }
        XCTAssertTrue(v3, "停止錄音回待機")

        sim.send("T")
        try await Task.sleep(nanoseconds: 100_000_000)
        sim.send("T")
        let v4 = await sim.waitFor { $0.screens.last?.screen == self.playing && $0.standby.last == false }
        XCTAssertTrue(v4, "播放中不是待機")
        sim.send("P")
        let v5 = await sim.waitFor { $0.standby.last == true }
        XCTAssertTrue(v5, "退出播放器回待機")
        sim.quit()
    }

    /// 待機且沒有連線才會自動關機：連著不關；斷線後重新計時；錄音中不關。
    func testAutoPowerOffOnlyWhenDisconnectedStandby() async throws {
        let sim = try DevSim(dir: dir, autoOffMs: 600)
        sim.subscribe()
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertNotEqual(sim.lastScreen?.screen, off, "連線中不自動關機")

        // 沒連線但在錄音：不關
        sim.subscribe(false)
        sim.send("P")
        let v1 = await sim.waitFor { $0.screens.last?.screen == self.recording }
        XCTAssertTrue(v1)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(sim.lastScreen?.screen, recording, "錄音中不自動關機")

        // 停止錄音後待機、沒連線：約 0.6 s 後關機
        sim.send("L")
        let stopped = Date()
        let v2 = await sim.waitFor(3) { $0.screens.last?.screen == self.off }
        XCTAssertTrue(v2, "待機沒連線要自動關機")
        XCTAssertGreaterThan(Date().timeIntervalSince(stopped), 0.5, "要等滿設定的時間")
        XCTAssertTrue(sim.snapshot { $0.logs.contains { $0.contains("自動關機") } })
        sim.quit()
    }
}
