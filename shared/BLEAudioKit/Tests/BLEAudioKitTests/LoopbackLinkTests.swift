@testable import BLEAudioKit
import XCTest

private final class Recorder: DeviceLinkDelegate {
    var states: [LinkState] = []
    var audio: [AudioPacket] = []
    var status: [DeviceStatus] = []
    var events: [String] = []
    var onAudio: ((Int) -> Void)?

    func link(_ link: DeviceLink, didChangeState state: LinkState) { states.append(state) }
    func link(_ link: DeviceLink, didReceiveAudio data: Data) {
        if let p = AudioPacket.decode(data) { audio.append(p) }
        onAudio?(audio.count)
    }
    func link(_ link: DeviceLink, didReceiveStatus data: Data) {
        if let s = DeviceStatus.decode(data) { status.append(s) }
    }
    func link(_ link: DeviceLink, event: String, detail: String) { events.append(event) }
}

final class LoopbackLinkTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.loopback")

    private func makeLink(_ edit: (inout LoopbackLink.Config) -> Void = { _ in }) -> (LoopbackLink, Recorder) {
        var cfg = LoopbackLink.Config()
        cfg.connectDelay = 0.01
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

    func testConnectReachesReadyWithMTU() {
        let (link, rec) = makeLink()
        link.connect()
        waitUntil { link.state == .ready }
        queue.sync {
            XCTAssertEqual(rec.states, [.connecting, .discovering, .ready])
            XCTAssertEqual(link.mtu, 247)
            XCTAssertEqual(rec.events, ["connected", "mtu", "subscribed"])
        }
    }

    func testEndToEndStreamingAt20ms() {
        let (link, rec) = makeLink()
        link.connect()
        waitUntil { link.state == .ready }
        link.sendControl(Data([AudioProtocol.Opcode.start.rawValue]))
        waitUntil { rec.audio.count >= 10 }
        link.sendControl(Data([AudioProtocol.Opcode.stop.rawValue]))
        waitUntil { rec.status.last?.streaming == false }
        queue.sync {
            let seqs = rec.audio.map(\.seq)
            XCTAssertEqual(seqs, Array(0 ..< UInt32(seqs.count)))
            XCTAssertEqual(rec.status.first?.streaming, true)
            XCTAssertTrue(rec.events.contains("control_write"))
        }
    }

    func testDisconnectStopsDeviceAndControlIsIgnoredWhenIdle() {
        let (link, rec) = makeLink()
        link.connect()
        waitUntil { link.state == .ready }
        link.sendControl(Data([AudioProtocol.Opcode.start.rawValue]))
        waitUntil { link.device.streaming }
        link.disconnect()
        waitUntil { link.state == .idle }
        queue.sync {
            XCTAssertFalse(link.device.streaming)
            XCTAssertEqual(link.mtu, 0)
            XCTAssertTrue(rec.events.contains("disconnected"))
        }
        link.sendControl(Data([AudioProtocol.Opcode.start.rawValue]))
        queue.sync { XCTAssertFalse(link.device.streaming) }
    }

    func testSmallMTUTruncatesLikeBLE() {
        let (link, rec) = makeLink { $0.mtu = 23 }
        var raw = 0
        rec.onAudio = { _ in raw += 1 }
        link.connect()
        waitUntil { link.state == .ready }
        link.sendControl(Data([AudioProtocol.Opcode.start.rawValue]))
        waitUntil { raw >= 3 }
        // 70 bytes 被截成 20 bytes，解不出完整封包
        queue.sync { XCTAssertTrue(rec.audio.isEmpty) }
    }
}
