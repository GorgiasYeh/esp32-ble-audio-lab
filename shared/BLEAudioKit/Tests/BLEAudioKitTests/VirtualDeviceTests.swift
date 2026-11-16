@testable import BLEAudioKit
import XCTest

/// 可控的傳輸層：可模擬傳送佇列滿（背壓），並記錄所有訊息。
final class FakeTransport: VirtualDeviceTransport {
    var accepting = true
    var audio: [Data] = []
    var status: [Data] = []
    var power: [Bool] = []
    var files: [Data] = []
    var acceptingFiles = true
    var maxNotifyLength = 244
    func sendFile(_ data: Data) -> Bool {
        guard acceptingFiles else { return false }
        files.append(data)
        return true
    }
    func sendAudio(_ data: Data) -> Bool {
        guard accepting else { return false }
        audio.append(data)
        return true
    }
    func sendStatus(_ data: Data) { status.append(data) }
    func devicePowerChanged(on: Bool) { power.append(on) }

    var packets: [StreamPacket] { audio.compactMap(StreamPacket.decode) }
    var messages: [DeviceMessage] { status.compactMap(DeviceMessage.decode) }
    var responses: [DeviceMessage.Response] {
        messages.compactMap { if case let .response(r) = $0 { r } else { nil } }
    }
    var lastStatus: StatusSnapshot? {
        messages.reversed().lazy.compactMap { if case let .status(s) = $0 { s } else { nil } }.first
    }
}

final class VirtualDeviceTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.device")

    private func makeDevice(_ edit: (inout VirtualDevice.Config) -> Void = { _ in }) -> (VirtualDevice, FakeTransport) {
        var cfg = VirtualDevice.Config()
        cfg.usesTimer = false
        cfg.makeEncoder = { FakeEncoder() }
        edit(&cfg)
        let d = VirtualDevice(config: cfg, queue: queue)
        let t = FakeTransport()
        d.transport = t
        return (d, t)
    }

    private func control(_ d: VirtualDevice, _ c: Command, req: UInt8 = 1) {
        d.handleControl(c.encode(reqID: req))
    }

    // MARK: 錄音與串流

    func testStartFromAppStreamsAndStopSendsEndPacket() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            d.tick() // 尚未開始，不送
            control(d, .startRecording, req: 7)
            for _ in 0 ..< 5 { d.tick() }
            control(d, .stopRecording, req: 8)
        }
        let packets = t.packets
        XCTAssertEqual(packets.map(\.seq), [0, 1, 2, 3, 4, 5])
        XCTAssertTrue(packets.allSatisfy { $0.session == 1 })
        XCTAssertEqual(packets[0].flags, ProtocolV2.StreamFlags.sessionStart)
        XCTAssertEqual(packets[1].flags, 0)
        XCTAssertEqual(packets.last!.flags, ProtocolV2.StreamFlags.sessionEnd)
        XCTAssertEqual(packets[3].frames, [FakeEncoder.payload(index: 3, size: 60)])

        XCTAssertEqual(t.responses.map(\.reqID), [7, 8])
        XCTAssertEqual(t.responses.map(\.body), [.session(1), .session(1)])
        XCTAssertTrue(t.messages.contains(.sessionStarted(session: 1, startUnix: 0, source: .app)))
        XCTAssertTrue(t.messages.contains(.sessionStopped(session: 1, frames: 6, reason: .user, source: .app)))
        XCTAssertEqual(t.lastStatus?.state, .idle)
        XCTAssertEqual(t.lastStatus?.unsyncedFiles, 1)
        XCTAssertEqual(d.storedRecordings.first?.frames.count, 6)
    }

    func testRecordingContinuesOfflineAndStreamResumesAtCurrentFrame() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            control(d, .startRecording)
            d.tick(); d.tick()
            d.subscriberCountChanged(0)
            XCTAssertEqual(d.ui.led, .slowBlink)
            XCTAssertEqual(d.ui.screen, .recording(minutes: 0, markers: 0, offline: true))
            d.tick(); d.tick(); d.tick()
            d.subscriberCountChanged(1)
            XCTAssertEqual(d.ui.led, .on)
            d.tick()
        }
        XCTAssertEqual(t.packets.map(\.seq), [0, 1, 5], "離線期間照錄，重連後從目前 frame 繼續（缺口由 P4 補傳）")
        XCTAssertEqual(d.recording?.frames.count, 6)
        XCTAssertEqual(t.lastStatus?.frames, 5, "重新訂閱時先送狀態快照")
    }

    func testControlErrors() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            control(d, .stopRecording, req: 1)
            control(d, .addMarker, req: 2)
            control(d, .startRecording, req: 3)
            control(d, .startRecording, req: 4)
            control(d, .readFile(session: 1, offset: 0, length: 0), req: 5) // 錄音中的段不能讀
            d.handleControl(Data([0x7F, 6]))
            d.handleControl(Data([0x04, 7, 1])) // setTime 參數不足
        }
        let r = t.responses
        XCTAssertEqual(r.map(\.result), [.invalidState, .invalidState, .ok, .invalidState, .invalidState, .unknownOpcode, .badParam])
        XCTAssertEqual(r[5].rawOpcode, 0x7F)
        XCTAssertEqual(r.map(\.reqID), [1, 2, 3, 4, 5, 6, 7])
    }

    func testSetTimeAndInfo() {
        let (d, t) = makeDevice()
        let unix = UInt32(Date().timeIntervalSince1970)
        queue.sync {
            d.subscriberCountChanged(1)
            control(d, .getInfo, req: 1)
            control(d, .setTime(unix: unix, tzOffsetMin: 480), req: 2)
            control(d, .startRecording, req: 3)
        }
        guard case let .info(info) = t.responses[0].body else { return XCTFail() }
        XCTAssertEqual(info.protoMinor, ProtocolV2.versionMinor)
        XCTAssertEqual(info.firmware, "virtual-0.2")
        XCTAssertNotNil(d.ui.clock)
        XCTAssertTrue(d.snapshot.timeValid)
        let started = t.messages.compactMap { if case let .sessionStarted(_, s, _) = $0 { s } else { nil } }.first!
        XCTAssertLessThanOrEqual(abs(Int(started) - Int(unix)), 2)
    }

    func testMarkersFromTouchAndApp() {
        let (d, t) = makeDevice { $0.markerMinIntervalMs = 0 }
        var flashes: [DeviceUI.Flash] = []
        d.onFlash = { flashes.append($0) }
        queue.sync {
            d.subscriberCountChanged(1)
            control(d, .startRecording)
            d.tick(); d.tick()
            d.touch()
            d.tick()
            control(d, .addMarker, req: 9)
        }
        let markers = t.messages.compactMap { m -> (UInt32, UInt16, ProtocolV2.Source)? in
            if case let .marker(_, f, i, s) = m { (f, i, s) } else { nil }
        }
        XCTAssertEqual(markers.map(\.0), [2, 3])
        XCTAssertEqual(markers.map(\.1), [1, 2])
        XCTAssertEqual(markers.map(\.2), [.device, .app])
        XCTAssertEqual(flashes, [.marker, .marker])
        XCTAssertEqual(d.ui.screen, .recording(minutes: 0, markers: 2, offline: false))
    }

    func testMarkerDebounce() {
        let (d, _) = makeDevice { $0.markerMinIntervalMs = 10_000 }
        queue.sync {
            d.subscriberCountChanged(1)
            control(d, .startRecording)
            d.touch(); d.touch(); d.touch()
        }
        XCTAssertEqual(d.recording?.markers.count, 1)
    }

    func testMinuteRolloverUpdatesScreenAndStatus() {
        let (d, t) = makeDevice()
        var refreshes: [EPaperRefresh] = []
        d.onUIChange = { _, r in refreshes.append(r) }
        queue.sync {
            d.subscriberCountChanged(1)
            control(d, .startRecording)
            refreshes.removeAll()
            for _ in 0 ..< 3000 { d.tick() }
        }
        XCTAssertEqual(d.ui.screen, .recording(minutes: 1, markers: 0, offline: false))
        XCTAssertEqual(refreshes, [.partial], "一分鐘只刷新一次")
        XCTAssertEqual(t.lastStatus?.frames, 3000)
    }

    // MARK: 按鍵

    func testButtonShortPressStartsLongPressStops() {
        let (d, _) = makeDevice { $0.shortPressMaxMs = 200; $0.longPressMs = 300 }
        var flashes: [DeviceUI.Flash] = []
        d.onFlash = { flashes.append($0) }
        queue.sync { d.setPowerButton(pressed: true); d.setPowerButton(pressed: false) }
        XCTAssertNotNil(queue.sync { d.recording })
        XCTAssertEqual(d.lastSource, .device)

        // 錄音中短按無作用
        queue.sync { d.setPowerButton(pressed: true); d.setPowerButton(pressed: false) }
        XCTAssertNotNil(queue.sync { d.recording })

        // 長按：按住滿 300 ms 當下就停止（不等放開）
        queue.sync { d.setPowerButton(pressed: true) }
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertNil(queue.sync { d.recording })
        queue.sync { d.setPowerButton(pressed: false) }
        XCTAssertNil(queue.sync { d.recording }, "放開時不會再觸發短按")
        XCTAssertEqual(flashes, [.ack])
    }

    func testHoldBetweenShortAndLongDoesNothing() {
        let (d, _) = makeDevice { $0.shortPressMaxMs = 50; $0.longPressMs = 500 }
        queue.sync { d.setPowerButton(pressed: true) }
        Thread.sleep(forTimeInterval: 0.15)
        queue.sync { d.setPowerButton(pressed: false) }
        Thread.sleep(forTimeInterval: 0.5)
        queue.sync {
            XCTAssertNil(d.recording)
            XCTAssertTrue(d.poweredOn)
        }
    }

    func testLongPressWhenIdlePowersOffWithFullRefresh() {
        let (d, t) = makeDevice { $0.longPressMs = 50 }
        var refreshes: [EPaperRefresh] = []
        d.onUIChange = { _, r in refreshes.append(r) }
        queue.sync { d.setPowerButton(pressed: true) }
        Thread.sleep(forTimeInterval: 0.15)
        queue.sync {
            d.setPowerButton(pressed: false)
            XCTAssertFalse(d.poweredOn)
            XCTAssertEqual(d.ui.screen, .off(unsynced: 0, lastRecording: nil, battery: 87))
            XCTAssertEqual(refreshes.last, .full)
            XCTAssertEqual(t.power, [false])
            // 關機時短按 = 開機
            d.shortPress()
            XCTAssertTrue(d.poweredOn)
            XCTAssertEqual(t.power, [false, true])
        }
    }

    func testTouchWhenIdleShowsInfoThenReturns() {
        let (d, _) = makeDevice { $0.infoPageSeconds = 0.1 }
        queue.sync { d.touch() }
        guard case .info = queue.sync(execute: { d.ui.screen }) else { return XCTFail() }
        Thread.sleep(forTimeInterval: 0.25)
        XCTAssertEqual(queue.sync { d.ui.screen }, .idle(unsynced: 0))
    }

    // MARK: 背壓

    func testBackpressureQueuesWithoutSkippingSeq() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            control(d, .startRecording)
            d.tick()
            t.accepting = false
            for _ in 0 ..< 3 { d.tick() }
            XCTAssertEqual(d.pendingCount, 3)
            t.accepting = true
            d.transportReady()
            d.tick()
        }
        XCTAssertEqual(t.packets.map(\.seq), [0, 1, 2, 3, 4])
        XCTAssertEqual(d.pendingCount, 0)
        XCTAssertGreaterThan(d.backpressureEvents, 0)
    }

    func testPendingLimitDropsOldest() {
        let (d, t) = makeDevice { $0.pendingLimit = 2 }
        queue.sync {
            d.subscriberCountChanged(1)
            control(d, .startRecording)
            t.accepting = false
            for _ in 0 ..< 4 { d.tick() }
            t.accepting = true
            d.transportReady()
        }
        XCTAssertEqual(t.packets.map(\.seq), [2, 3])
        XCTAssertEqual(d.droppedLocal, 2)
    }

    // MARK: 刷新策略

    func testRefreshPolicyFullEveryTenPartials() {
        var p = EPaperRefreshPolicy(partialsBeforeFull: 10)
        let seq = (0 ..< 12).map { _ in p.next(forceFull: false) }
        XCTAssertEqual(seq.filter { $0 == .full }.count, 1)
        XCTAssertEqual(seq[10], .full)
        XCTAssertEqual(p.next(forceFull: true), .full)
    }
}
