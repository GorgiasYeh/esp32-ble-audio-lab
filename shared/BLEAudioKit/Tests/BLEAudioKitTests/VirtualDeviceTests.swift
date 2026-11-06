@testable import BLEAudioKit
import XCTest

/// 可控的傳輸層：可模擬傳送佇列滿（背壓）。
private final class FakeTransport: VirtualDeviceTransport {
    var accepting = true
    var audio: [Data] = []
    var status: [Data] = []
    func sendAudio(_ data: Data) -> Bool {
        guard accepting else { return false }
        audio.append(data)
        return true
    }
    func sendStatus(_ data: Data) { status.append(data) }
}

final class VirtualDeviceTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.device")

    private func makeDevice(_ edit: (inout VirtualDevice.Config) -> Void = { _ in }) -> (VirtualDevice, FakeTransport) {
        var cfg = VirtualDevice.Config()
        cfg.usesTimer = false
        edit(&cfg)
        let d = VirtualDevice(config: cfg, queue: queue)
        let t = FakeTransport()
        d.transport = t
        return (d, t)
    }

    func testStartEmitsSequentialPacketsWithSegmentStart() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            d.emitFrame() // 尚未開始，不送
            d.handleControl(Data([AudioProtocol.Opcode.start.rawValue]))
            for _ in 0 ..< 5 { d.emitFrame() }
        }
        let packets = t.audio.compactMap(AudioPacket.decode)
        XCTAssertEqual(packets.map(\.seq), [0, 1, 2, 3, 4])
        XCTAssertEqual(packets[0].flags & AudioProtocol.Flags.segmentStart, AudioProtocol.Flags.segmentStart)
        XCTAssertEqual(packets[1].flags, 0)
        XCTAssertEqual(packets[3].payload, VirtualDevice.fakePayload(seq: 3, size: 60))
        XCTAssertEqual(DeviceStatus.decode(t.status.last!), DeviceStatus(streaming: true, sent: 0))
    }

    func testStopAndUnsubscribeHaltStreaming() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            d.handleControl(Data([AudioProtocol.Opcode.start.rawValue]))
            d.emitFrame()
            d.handleControl(Data([AudioProtocol.Opcode.stop.rawValue]))
            d.emitFrame()
        }
        XCTAssertEqual(t.audio.count, 1)
        XCTAssertFalse(d.streaming)
        XCTAssertEqual(DeviceStatus.decode(t.status.last!)?.streaming, false)

        queue.sync {
            d.handleControl(Data([AudioProtocol.Opcode.start.rawValue]))
            d.subscriberCountChanged(0)
        }
        XCTAssertFalse(d.streaming)
    }

    func testBackpressureQueuesWithoutSkippingSeq() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            d.handleControl(Data([AudioProtocol.Opcode.start.rawValue]))
            d.emitFrame()
            t.accepting = false
            for _ in 0 ..< 3 { d.emitFrame() }
            XCTAssertEqual(d.pendingCount, 3)
            t.accepting = true
            d.transportReady()
            d.emitFrame()
        }
        XCTAssertEqual(t.audio.compactMap(AudioPacket.decode).map(\.seq), [0, 1, 2, 3, 4])
        XCTAssertEqual(d.sent, 5)
        XCTAssertEqual(d.pendingCount, 0)
        XCTAssertGreaterThan(d.backpressureEvents, 0)
    }

    func testPendingLimitDropsOldest() {
        let (d, t) = makeDevice { $0.pendingLimit = 2 }
        queue.sync {
            d.subscriberCountChanged(1)
            d.handleControl(Data([AudioProtocol.Opcode.start.rawValue]))
            t.accepting = false
            for _ in 0 ..< 4 { d.emitFrame() }
            t.accepting = true
            d.transportReady()
        }
        XCTAssertEqual(t.audio.compactMap(AudioPacket.decode).map(\.seq), [2, 3])
        XCTAssertEqual(d.droppedLocal, 2)
    }

    func testAutostartOnSubscribe() {
        let (d, _) = makeDevice { $0.autostartOnSubscribe = true }
        queue.sync { d.subscriberCountChanged(1) }
        XCTAssertTrue(d.streaming)
    }
}
