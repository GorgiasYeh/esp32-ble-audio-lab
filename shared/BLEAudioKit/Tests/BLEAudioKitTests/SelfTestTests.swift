@testable import BLEAudioKit
import XCTest

/// 把 LoopbackLink 的 notify 轉給自我測試（App 的 RxController 做的事）。
private final class SelfTestHarness: DeviceLinkDelegate {
    let test: ProtocolSelfTest
    init(link: LoopbackLink) {
        test = ProtocolSelfTest(send: { [weak link] in link?.sendControl($0) }, mtu: { [weak link] in link?.mtu ?? 0 })
        test.recordSeconds = 1.5
    }
    func link(_ link: DeviceLink, didChangeState state: LinkState) {}
    func link(_ link: DeviceLink, didReceiveAudio data: Data) { test.receiveAudio(data) }
    func link(_ link: DeviceLink, didReceiveStatus data: Data) { test.receiveStatus(data) }
    func link(_ link: DeviceLink, didReceiveFile data: Data) { test.receiveFile(data) }
    func link(_ link: DeviceLink, event: String, detail: String) {}
}

final class SelfTestTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.selftest")

    private func connect(_ edit: (inout LoopbackLink.Config) -> Void = { _ in }) async throws -> (LoopbackLink, SelfTestHarness) {
        var cfg = LoopbackLink.Config()
        cfg.connectDelay = 0.01
        cfg.device.makeEncoder = { FakeEncoder() }
        edit(&cfg)
        let link = LoopbackLink(queue: queue, config: cfg)
        let h = SelfTestHarness(link: link)
        link.delegate = h
        link.connect()
        for _ in 0 ..< 200 where queue.sync(execute: { link.state != .ready }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(queue.sync { link.state }, .ready)
        return (link, h)
    }

    private func describe(_ r: ProtocolSelfTest.Report) -> String {
        r.checks.filter { $0.outcome != .pass }.map { "\($0.id) \($0.title)：\($0.detail)" }.joined(separator: "\n")
    }

    func testVirtualDevicePassesEverythingAndKeepsOtherFiles() async throws {
        let (link, h) = try await connect()
        // 裝置上原本就有一段未同步的錄音：測試不能動到它
        queue.sync { link.device.shortPress() }
        try await Task.sleep(nanoseconds: 200_000_000)
        queue.sync { link.device.longPress() }
        let before = queue.sync { link.device.storedRecordings.map(\.session) }

        let report = await h.test.run()
        XCTAssertTrue(report.allPassed, describe(report))
        XCTAssertEqual(report.checks.count, 22)
        XCTAssertEqual(queue.sync { link.device.storedRecordings.map(\.session) }, before, "只刪測試自己錄的那一段")
        XCTAssertTrue(report.markdown.contains("通過 22、失敗 0、略過 0"))
    }

    func testRefusesToRecordWhileDeviceIsRecording() async throws {
        let (link, h) = try await connect()
        queue.sync { link.device.shortPress() }
        let report = await h.test.run()
        let byID = Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0) })
        XCTAssertEqual(byID["3"]?.outcome, .fail)
        XCTAssertEqual(byID["10"]?.outcome, .skip, "不在待機就不開始測試錄音")
        XCTAssertEqual(byID["17"]?.outcome, .skip)
        XCTAssertNotNil(queue.sync { link.device.recording }, "使用者的錄音照常進行")
        queue.sync { link.device.shutdown() }
    }

    func testSmallMTUIsReported() async throws {
        let (_, h) = try await connect { $0.mtu = 100 }
        h.test.timeout = 0.5
        let report = await h.test.run()
        XCTAssertFalse(report.allPassed)
        XCTAssertEqual(report.checks.first { $0.id == "2" }?.outcome, .fail)
    }
}
