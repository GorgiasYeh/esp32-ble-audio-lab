@testable import BLEAudioKit
import XCTest

/// 虛擬裝置的本機試聽與同步後保留（ADR 0010），行為對齊韌體 bap_device.c（CPlaybackTests）。
final class VirtualPlaybackTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.playback")

    private func makeDevice(_ edit: (inout VirtualDevice.Config) -> Void = { _ in })
        -> (VirtualDevice, FakeTransport, () -> [VirtualDevice.Playback]) {
        var cfg = VirtualDevice.Config()
        cfg.usesTimer = false
        cfg.makeEncoder = { FakeEncoder() }
        cfg.markerMinIntervalMs = 0
        edit(&cfg)
        let d = VirtualDevice(config: cfg, queue: queue)
        let t = FakeTransport()
        d.transport = t
        var events: [VirtualDevice.Playback] = []
        d.onPlayback = { events.append($0) }
        return (d, t, { events })
    }

    private func control(_ d: VirtualDevice, _ c: Command, req: UInt8 = 1) { d.handleControl(c.encode(reqID: req)) }

    /// 錄 n 段，每段 frames 個 frame（session 1...n）。
    private func record(_ d: VirtualDevice, segments n: Int, frames: Int = 3) {
        for _ in 0 ..< n {
            d.shortPress()
            for _ in 0 ..< frames { d.tick() }
            d.longPress()
        }
    }

    private func startedSessions(_ events: [VirtualDevice.Playback]) -> [UInt32] {
        events.compactMap { if case let .start(_, s, _) = $0 { s } else { nil } }
    }

    private func lastToken(_ events: [VirtualDevice.Playback]) -> Int? {
        events.reversed().lazy.compactMap { if case let .start(t, _, _) = $0 { t } else { nil } }.first
    }

    func testDeleteFileKeepsSegmentHiddenFromApp() {
        let (d, t, _) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            record(d, segments: 1)
            control(d, .deleteFile(session: 1), req: 1)
            control(d, .deleteFile(session: 1), req: 2)
            control(d, .listFiles(startIndex: 0), req: 3)
        }
        XCTAssertEqual(t.responses.map(\.result), [.ok, .notFound, .ok])
        XCTAssertEqual(t.responses[2].body, .files(total: 0, startIndex: 0, entries: []))
        XCTAssertEqual(t.lastStatus?.unsyncedFiles, 0)
        XCTAssertEqual(d.keptRecordings.map(\.session), [1])
        XCTAssertEqual(d.ui.screen, .idle(unsynced: 0))
    }

    func testInfoTouchPlaysLatestIncludingKept() {
        let (d, _, events) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            record(d, segments: 2)
            control(d, .deleteFile(session: 2)) // 最新那段已同步，仍可播
            d.touch() // 資訊頁
            guard case let .info(_, _, _, _, canPlay) = d.ui.screen else { return XCTFail("應顯示資訊頁") }
            XCTAssertTrue(canPlay)
            d.touch() // 播放最近一段
        }
        XCTAssertEqual(startedSessions(events()), [2])
        XCTAssertEqual(d.ui.screen, .playing(session: 2, index: 1, total: 2, paused: false))
        if case let .start(_, _, frames) = events().last {
            XCTAssertEqual(frames.count, 4, "3 個 tick + 停止時最後一個 frame")
        } else { XCTFail() }
    }

    func testInfoTouchWithNothingToPlayStaysOnInfo() {
        let (d, _, events) = makeDevice()
        queue.sync { d.touch(); d.touch() }
        XCTAssertTrue(events().isEmpty)
        guard case let .info(_, _, _, _, canPlay) = d.ui.screen else { return XCTFail() }
        XCTAssertFalse(canPlay)
    }

    func testZonesSkipAndPause() {
        let (d, _, events) = makeDevice()
        queue.sync {
            record(d, segments: 3)
            d.touch(); d.touch()          // 播 3
            d.touch(zone: .right)         // 下一段（較舊）→ 2
            d.touch(zone: .right)         // → 1
            d.touch(zone: .right)         // 到底不動
            d.touch(zone: .left)          // 上一段（較新）→ 2
            d.touch(zone: .left)          // → 3
            d.touch(zone: .left)          // 到頂：重播 3
            d.touch(zone: .center)        // 暫停
        }
        XCTAssertEqual(startedSessions(events()), [3, 2, 1, 2, 3, 3])
        XCTAssertEqual(events().last, .pause(true))
        XCTAssertEqual(d.ui.screen, .playing(session: 3, index: 1, total: 3, paused: true))
    }

    func testFinishedPlaysOlderThenReturnsToIdleAndIgnoresStaleToken() {
        let (d, _, events) = makeDevice()
        queue.sync {
            record(d, segments: 2)
            d.touch(); d.touch()                      // 播 2
            let first = lastToken(events())!
            d.touch(zone: .right)                     // 換到 1
            d.playFinished(token: first)              // 舊段的播完事件：丟掉
            XCTAssertEqual(d.playingSession, 1)
            d.playFinished(token: lastToken(events())!)
        }
        XCTAssertFalse(d.playing)
        XCTAssertEqual(startedSessions(events()), [2, 1])
        XCTAssertEqual(d.ui.screen, .idle(unsynced: 2))
    }

    func testPowerButtonExitsPlayerWithoutRecordingOrPoweringOff() {
        let (d, _, events) = makeDevice()
        queue.sync {
            record(d, segments: 1)
            d.touch(); d.touch()
            d.shortPress()
            XCTAssertFalse(d.playing)
            XCTAssertNil(d.recording, "短按只退出播放器，不開始錄音")
            d.touch(); d.touch()
            d.longPress()
            XCTAssertFalse(d.playing)
            XCTAssertTrue(d.poweredOn, "長按只退出播放器，不關機")
        }
        XCTAssertEqual(events().filter { $0 == .stop }.count, 2)
    }

    func testAppStartRecordingStopsPlayback() {
        let (d, t, events) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            record(d, segments: 1)
            d.touch(); d.touch()
            control(d, .startRecording, req: 5)
        }
        XCTAssertEqual(t.responses.last?.result, .ok)
        XCTAssertEqual(events().last, .stop)
        XCTAssertNotNil(d.recording)
    }

    func testReclaimAfterStopDropsOldestKeptNeverUnsynced() {
        // 1 分鐘 = 3000 frames（2999 個 tick + 停止時的最後一個）；容量 3 分鐘、至少留 2 分鐘。
        let (d, _, _) = makeDevice { $0.storageMinutes = 3; $0.minFreeMinutes = 2 }
        queue.sync {
            d.subscriberCountChanged(1)
            record(d, segments: 1, frames: 2999)
            control(d, .deleteFile(session: 1))
            XCTAssertEqual(d.keptRecordings.map(\.session), [1], "還剩 2 分鐘，不回收")
            record(d, segments: 1, frames: 2999) // 停止後只剩 1 分鐘 → 回收已同步的 1
        }
        XCTAssertTrue(d.keptRecordings.isEmpty)
        XCTAssertEqual(d.storedRecordings.map(\.session), [2], "未同步的段不回收")
    }

    func testMaxKeptFilesDropsOldest() {
        let (d, _, _) = makeDevice { $0.maxKeptFiles = 2 }
        queue.sync {
            d.subscriberCountChanged(1)
            record(d, segments: 3)
            for s: UInt32 in 1 ... 3 { control(d, .deleteFile(session: s)) }
        }
        XCTAssertEqual(d.keptRecordings.map(\.session), [2, 3])
    }

    func testPlayerDefersFullRefresh() {
        let (d, _, _) = makeDevice()
        var refreshes: [EPaperRefresh] = []
        queue.sync {
            record(d, segments: 3)
            d.touch(); d.touch()
            d.onUIChange = { _, r in refreshes.append(r) }
            for _ in 0 ..< 6 { d.touch(zone: .right); d.touch(zone: .left) }
        }
        XCTAssertEqual(refreshes.count, 12)
        XCTAssertFalse(refreshes.contains(.full), "播放器內連續操作不插入全刷（最多累積 30 次局刷）")
    }
}
