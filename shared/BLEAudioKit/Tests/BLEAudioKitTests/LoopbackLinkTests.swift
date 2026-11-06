@testable import BLEAudioKit
import XCTest

private final class Recorder: DeviceLinkDelegate {
    var states: [LinkState] = []
    var packets: [StreamPacket] = []
    var rawAudio = 0
    var messages: [DeviceMessage] = []
    var events: [String] = []

    func link(_ link: DeviceLink, didChangeState state: LinkState) { states.append(state) }
    func link(_ link: DeviceLink, didReceiveAudio data: Data) {
        rawAudio += 1
        if let p = StreamPacket.decode(data) { packets.append(p) }
    }
    func link(_ link: DeviceLink, didReceiveStatus data: Data) {
        if let m = DeviceMessage.decode(data) { messages.append(m) }
    }
    func link(_ link: DeviceLink, event: String, detail: String) { events.append(event) }
    var files: [FileChunk] = []
    func link(_ link: DeviceLink, didReceiveFile data: Data) {
        if let c = FileChunk.decode(data) { files.append(c) }
    }

    var lastStatus: StatusSnapshot? {
        messages.reversed().lazy.compactMap { if case let .status(s) = $0 { s } else { nil } }.first
    }
}

final class LoopbackLinkTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.loopback")

    private func makeLink(_ edit: (inout LoopbackLink.Config) -> Void = { _ in }) -> (LoopbackLink, Recorder) {
        var cfg = LoopbackLink.Config()
        cfg.connectDelay = 0.01
        cfg.device.makeEncoder = { FakeEncoder() }
        edit(&cfg)
        let link = LoopbackLink(queue: queue, config: cfg)
        let rec = Recorder()
        link.delegate = rec
        return (link, rec)
    }

    private func waitUntil(_ timeout: TimeInterval = 2, _ cond: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if queue.sync(execute: cond) { return }
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTFail("等待逾時")
    }

    func testConnectReachesReadyAndReceivesStatus() {
        let (link, rec) = makeLink()
        link.connect()
        waitUntil { link.state == .ready }
        queue.sync {
            XCTAssertEqual(rec.states, [.connecting, .discovering, .ready])
            XCTAssertEqual(link.mtu, 247)
            XCTAssertEqual(rec.events, ["connected", "mtu", "subscribed"])
            XCTAssertEqual(rec.lastStatus?.state, .idle, "訂閱時裝置主動送狀態快照")
        }
    }

    func testEndToEndRecordingAt20ms() {
        let (link, rec) = makeLink()
        link.connect()
        waitUntil { link.state == .ready }
        link.sendControl(Command.startRecording.encode(reqID: 1))
        waitUntil { rec.packets.count >= 10 }
        link.sendControl(Command.stopRecording.encode(reqID: 2))
        waitUntil { rec.lastStatus?.state == .idle && rec.lastStatus?.unsyncedFiles == 1 }
        queue.sync {
            let seqs = rec.packets.map(\.seq)
            XCTAssertEqual(seqs, Array(0 ..< UInt32(seqs.count)))
            XCTAssertNotEqual(rec.packets.last!.flags & ProtocolV2.StreamFlags.sessionEnd, 0)
            XCTAssertTrue(rec.events.contains("control_write"))
        }
    }

    func testOutOfRangeKeepsRecordingAndReconnects() {
        let (link, rec) = makeLink()
        link.connect()
        waitUntil { link.state == .ready }
        link.sendControl(Command.startRecording.encode(reqID: 1))
        waitUntil { rec.packets.count >= 3 }
        link.setOutOfRange(true)
        waitUntil { link.state == .waitingReconnect }
        let before = queue.sync { rec.packets.count }
        Thread.sleep(forTimeInterval: 0.2)
        queue.sync {
            XCTAssertEqual(rec.packets.count, before)
            XCTAssertNotNil(link.device.recording)
            XCTAssertEqual(link.device.ui.led, .slowBlink)
        }
        link.setOutOfRange(false)
        waitUntil { link.state == .ready && rec.packets.count > before + 2 }
        queue.sync {
            let resumed = rec.packets[before].seq
            XCTAssertGreaterThan(resumed, rec.packets[before - 1].seq + 1, "中間的 frame 只存在裝置上")
            XCTAssertTrue(rec.events.contains("disconnected"))
        }
    }

    func testDevicePowerOffDropsLinkAndPowerOnReconnects() {
        let (link, _) = makeLink()
        link.connect()
        waitUntil { link.state == .ready }
        queue.sync { link.device.longPress() }
        waitUntil { link.state == .waitingReconnect }
        queue.sync { link.device.shortPress() }
        waitUntil { link.state == .ready }
    }

    func testUserDisconnectDoesNotStopRecording() {
        let (link, _) = makeLink()
        link.connect()
        waitUntil { link.state == .ready }
        link.sendControl(Command.startRecording.encode(reqID: 1))
        waitUntil { link.device.recording != nil }
        link.disconnect()
        waitUntil { link.state == .idle }
        queue.sync {
            XCTAssertNotNil(link.device.recording, "狀態以裝置為準：App 斷線不影響錄音")
            XCTAssertEqual(link.mtu, 0)
        }
        link.sendControl(Command.stopRecording.encode(reqID: 2))
        queue.sync { XCTAssertNotNil(link.device.recording, "未連線時寫不進 Control") }
        queue.sync { link.device.shutdown() }
    }

    func testSmallMTUTruncatesLikeBLE() {
        let (link, rec) = makeLink { $0.mtu = 23 }
        link.connect()
        waitUntil { link.state == .ready }
        queue.sync { link.device.shortPress() }
        waitUntil { rec.rawAudio >= 3 }
        // 71 bytes 被截成 20 bytes，解不出完整封包
        queue.sync {
            XCTAssertTrue(rec.packets.isEmpty)
            link.device.shutdown()
        }
    }
}
