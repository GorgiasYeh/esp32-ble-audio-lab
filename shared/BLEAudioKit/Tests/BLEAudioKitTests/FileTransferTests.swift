@testable import BLEAudioKit
import XCTest

// MARK: - 裝置端：listFiles / readFile / deleteFile / getMarkers

final class DeviceFileTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.files")

    private func makeDevice(_ edit: (inout VirtualDevice.Config) -> Void = { _ in }) -> (VirtualDevice, FakeTransport) {
        var cfg = VirtualDevice.Config()
        cfg.usesTimer = false
        cfg.makeEncoder = { FakeEncoder() }
        cfg.markerMinIntervalMs = 0
        edit(&cfg)
        let d = VirtualDevice(config: cfg, queue: queue)
        let t = FakeTransport()
        d.transport = t
        return (d, t)
    }

    /// 錄 n 段，每段 frames 個 frame、第 1 個 frame 時加一個標記。
    private func record(_ d: VirtualDevice, sessions n: Int, frames: Int) {
        for _ in 0 ..< n {
            d.shortPress()
            d.tick()
            d.touch()
            for _ in 1 ..< frames { d.tick() }
            d.longPress()
        }
    }

    private func control(_ d: VirtualDevice, _ c: Command, req: UInt8 = 1) { d.handleControl(c.encode(reqID: req)) }

    func testListFilesPagesAndIncludesActiveRecording() {
        let (d, t) = makeDevice()
        t.maxNotifyLength = 182 // MTU 185 → 每頁 7 筆
        queue.sync {
            d.subscriberCountChanged(1)
            record(d, sessions: 8, frames: 3)
            d.shortPress() // 第 9 段錄音中
            control(d, .listFiles(startIndex: 0), req: 1)
            control(d, .listFiles(startIndex: 7), req: 2)
        }
        let pages = t.responses.compactMap { r -> (UInt16, UInt16, [FileEntry])? in
            if case let .files(total, start, entries) = r.body { (total, start, entries) } else { nil }
        }
        XCTAssertEqual(pages.map(\.0), [9, 9])
        XCTAssertEqual(pages[0].2.count, 7)
        XCTAssertEqual(pages[1].2.map(\.session), [8, 9])
        XCTAssertEqual(pages[1].2.map(\.recording), [false, true])
        let e = pages[0].2[0]
        XCTAssertEqual(e.frames, 3 + 1, "停止時多一個最後的 frame")
        XCTAssertEqual(e.markers, 1)
        XCTAssertEqual(e.crc32, CRC32.checksum(d.storedRecordings[0].fileData))
        XCTAssertEqual(Int(e.size), d.storedRecordings[0].fileData.count)
    }

    func testReadFileSendsContiguousChunksWithBackpressure() {
        let (d, t) = makeDevice { $0.fileChunksPerPump = 3 }
        t.maxNotifyLength = 40 // 每塊 32 bytes
        queue.sync {
            d.subscriberCountChanged(1)
            record(d, sessions: 1, frames: 20)
            control(d, .readFile(session: 1, offset: 0, length: 0), req: 5)
            XCTAssertTrue(d.transferring)
            XCTAssertEqual(t.lastStatus?.syncing, true)
            XCTAssertEqual(d.ui.led, .syncPulse)
            guard case .syncing = d.ui.screen else { return XCTFail("應顯示同步中") }
            d.pumpFile()
            t.acceptingFiles = false
            d.pumpFile()
            t.acceptingFiles = true
            while d.transferring { d.pumpFile() }
        }
        let file = d.storedRecordings[0].fileData
        guard case let .readFile(length) = t.responses.last?.body else { return XCTFail() }
        XCTAssertEqual(Int(length), file.count)
        let chunks = t.files.compactMap(FileChunk.decode)
        XCTAssertTrue(chunks.allSatisfy { $0.data.count <= 32 })
        XCTAssertEqual(chunks.map(\.offset), chunks.indices.map { UInt32($0 * 32) }, "連續、不重複")
        XCTAssertEqual(chunks.reduce(Data()) { $0 + $1.data }, file)
        XCTAssertEqual(t.lastStatus?.syncing, false)
        XCTAssertEqual(d.ui.screen, .idle(unsynced: 1))
    }

    func testReadFileOffsetAndLength() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            record(d, sessions: 1, frames: 10)
            control(d, .readFile(session: 1, offset: 100, length: 50))
            while d.transferring { d.pumpFile() }
            let file = d.storedRecordings[0].fileData
            control(d, .readFile(session: 1, offset: UInt32(file.count), length: 0))
        }
        let chunks = t.files.compactMap(FileChunk.decode)
        XCTAssertEqual(chunks.first?.offset, 100)
        XCTAssertEqual(chunks.reduce(Data()) { $0 + $1.data }, d.storedRecordings[0].fileData.subdata(in: 100 ..< 150))
        XCTAssertEqual(t.responses.last?.body, .readFile(length: 0), "從檔尾讀：長度 0，立刻結束")
        XCTAssertFalse(d.transferring)
    }

    func testFileErrors() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            record(d, sessions: 1, frames: 5)
            d.shortPress() // session 2 錄音中
            control(d, .readFile(session: 9, offset: 0, length: 0), req: 1)
            control(d, .readFile(session: 2, offset: 0, length: 0), req: 2)
            control(d, .readFile(session: 1, offset: 99_999, length: 0), req: 3)
            control(d, .readFile(session: 1, offset: 0, length: 0), req: 4)
            control(d, .readFile(session: 1, offset: 0, length: 0), req: 5)
            control(d, .deleteFile(session: 2), req: 6)
            control(d, .deleteFile(session: 9), req: 7)
            control(d, .getMarkers(session: 9, startIndex: 0), req: 8)
        }
        XCTAssertEqual(t.responses.map(\.result),
                       [.notFound, .invalidState, .badParam, .ok, .ok, .invalidState, .notFound, .notFound], "第二個 readFile 取代第一個")
    }

    func testDeleteAndMarkers() {
        let (d, t) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            d.shortPress()
            d.tick(); d.touch(); d.tick(); d.tick(); d.touch()
            d.longPress()
            control(d, .getMarkers(session: 1, startIndex: 0), req: 1)
            control(d, .getMarkers(session: 1, startIndex: 1), req: 2)
            control(d, .deleteFile(session: 1), req: 3)
        }
        XCTAssertEqual(t.responses[0].body, .markers(total: 2, startIndex: 0, frames: [1, 3]))
        XCTAssertEqual(t.responses[1].body, .markers(total: 2, startIndex: 1, frames: [3]))
        XCTAssertEqual(t.responses[2].result, .ok)
        XCTAssertTrue(d.storedRecordings.isEmpty)
        XCTAssertEqual(t.lastStatus?.unsyncedFiles, 0)
        XCTAssertEqual(d.ui.screen, .idle(unsynced: 0))
    }

    func testDisconnectCancelsTransfer() {
        let (d, _) = makeDevice()
        queue.sync {
            d.subscriberCountChanged(1)
            record(d, sessions: 1, frames: 50)
            control(d, .readFile(session: 1, offset: 0, length: 0))
            d.pumpFile()
            d.subscriberCountChanged(0)
            XCTAssertFalse(d.transferring)
            XCTAssertEqual(d.storedRecordings.count, 1, "沒傳完就不刪")
        }
    }
}

// MARK: - App 端：FileSyncClient（手動模擬裝置回應）

final class FileSyncClientTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-\(UUID())")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private let file = Data((0 ..< 1000).map { UInt8($0 % 251) })
    private var entry: FileEntry {
        FileEntry(session: 4, startUnix: 1000, frames: 10, size: UInt32(file.count), crc32: CRC32.checksum(file), markers: 1)
    }

    private func ok(_ op: ProtocolV2.Opcode, _ body: DeviceMessage.Body = .none) -> DeviceMessage.Response {
        .init(opcode: op, reqID: 0, result: .ok, body: body)
    }

    private func chunks(from offset: Int, to end: Int, size: Int = 100) -> [FileChunk] {
        stride(from: offset, to: end, by: size).map {
            FileChunk(session: 4, offset: UInt32($0), data: file.subdata(in: $0 ..< min($0 + size, end)))
        }
    }

    func testFullFlowWithPagingVerifyMarkersAndDelete() {
        let c = FileSyncClient(partialDirectory: dir)
        var sent: [Command] = []
        var pulled: [FileSyncClient.Pulled] = []
        c.send = { sent.append($0) }
        c.onPulled = { pulled.append($0); return true }

        c.start()
        XCTAssertEqual(sent.last, .listFiles(startIndex: 0))
        let recordingEntry = FileEntry(session: 5, startUnix: 0, frames: 3, size: 0, crc32: 0, markers: 0, recording: true)
        c.handleResponse(ok(.listFiles, .files(total: 2, startIndex: 0, entries: [entry])))
        XCTAssertEqual(sent.last, .listFiles(startIndex: 1), "還有下一頁")
        c.handleResponse(ok(.listFiles, .files(total: 2, startIndex: 1, entries: [recordingEntry])))
        XCTAssertEqual(sent.last, .readFile(session: 4, offset: 0, length: 0), "錄音中的段不讀")
        c.handleResponse(ok(.readFile, .readFile(length: 1000)))
        chunks(from: 0, to: 1000).forEach(c.handleChunk)
        XCTAssertEqual(sent.last, .getMarkers(session: 4, startIndex: 0))
        c.handleResponse(ok(.getMarkers, .markers(total: 1, startIndex: 0, frames: [7])))
        XCTAssertEqual(pulled.first?.data, file)
        XCTAssertEqual(pulled.first?.markers, [7])
        XCTAssertEqual(sent.last, .deleteFile(session: 4))
        c.handleResponse(ok(.deleteFile))
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.completedCount, 1)
        XCTAssertTrue((try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.isEmpty ?? true, "收完清掉暫存")
    }

    func testResumeFromPartialAfterAppRestart() {
        var sent: [Command] = []
        do {
            let c = FileSyncClient(partialDirectory: dir)
            c.send = { sent.append($0) }
            c.start()
            c.handleResponse(ok(.listFiles, .files(total: 1, startIndex: 0, entries: [entry])))
            c.handleResponse(ok(.readFile, .readFile(length: 1000)))
            chunks(from: 0, to: 400).forEach(c.handleChunk)
            c.linkDown()
        }
        // App 重開：新的 client，同一個暫存資料夾
        let c = FileSyncClient(partialDirectory: dir)
        var pulled: Data?
        c.send = { sent.append($0) }
        c.onPulled = { pulled = $0.data; return true }
        c.start()
        c.handleResponse(ok(.listFiles, .files(total: 1, startIndex: 0, entries: [entry])))
        XCTAssertEqual(sent.last, .readFile(session: 4, offset: 400, length: 0), "從已收到的 400 bytes 續傳")
        XCTAssertEqual(c.resumedCount, 1)
        c.handleResponse(ok(.readFile, .readFile(length: 600)))
        chunks(from: 400, to: 1000).forEach(c.handleChunk)
        c.handleResponse(ok(.getMarkers, .markers(total: 0, startIndex: 0, frames: [])))
        XCTAssertEqual(pulled, file)
    }

    func testStallTimeoutRereadsFromCurrentOffsetAndIgnoresGaps() {
        let c = FileSyncClient(partialDirectory: dir)
        var sent: [Command] = []
        c.send = { sent.append($0) }
        c.start()
        c.handleResponse(ok(.listFiles, .files(total: 1, startIndex: 0, entries: [entry])))
        c.handleResponse(ok(.readFile, .readFile(length: 1000)))
        let cs = chunks(from: 0, to: 1000)
        c.handleChunk(cs[0])
        c.handleChunk(cs[2]) // 跳號：丟掉
        XCTAssertEqual(c.phase, .reading(session: 4, received: 100, total: 1000))
        c.tick(now: Date().addingTimeInterval(10))
        XCTAssertEqual(sent.last, .readFile(session: 4, offset: 100, length: 0))
    }

    func testCRCMismatchRereadsOnceThenSkipsWithoutDeleting() {
        let c = FileSyncClient(partialDirectory: dir)
        var sent: [Command] = []
        c.send = { sent.append($0) }
        c.onPulled = { _ in XCTFail("CRC 不符不該交給 App"); return true }
        var bad = entry
        bad.crc32 ^= 1
        c.start()
        c.handleResponse(ok(.listFiles, .files(total: 1, startIndex: 0, entries: [bad])))
        for _ in 0 ..< 2 {
            XCTAssertEqual(sent.last, .readFile(session: 4, offset: 0, length: 0))
            c.handleResponse(ok(.readFile, .readFile(length: 1000)))
            chunks(from: 0, to: 1000).forEach(c.handleChunk)
        }
        XCTAssertEqual(c.crcFailures, 2)
        XCTAssertEqual(c.phase, .idle)
        XCTAssertFalse(sent.contains(.deleteFile(session: 4)))
    }

    func testNotSavedKeepsFileOnDevice() {
        let c = FileSyncClient(partialDirectory: dir)
        var sent: [Command] = []
        c.send = { sent.append($0) }
        c.onPulled = { _ in false }
        c.start()
        c.handleResponse(ok(.listFiles, .files(total: 1, startIndex: 0, entries: [entry])))
        c.handleResponse(ok(.readFile, .readFile(length: 1000)))
        chunks(from: 0, to: 1000).forEach(c.handleChunk)
        c.handleResponse(ok(.getMarkers, .markers(total: 0, startIndex: 0, frames: [])))
        XCTAssertFalse(sent.contains(.deleteFile(session: 4)))
        XCTAssertEqual(c.phase, .idle)
    }
}

// MARK: - 端到端：虛擬裝置 + LoopbackLink + FileSyncClient，傳到一半斷線再續傳

private final class SyncHarness: DeviceLinkDelegate {
    let client: FileSyncClient
    weak var link: LoopbackLink?
    var req: UInt8 = 0
    var pulled: [FileSyncClient.Pulled] = []

    init(dir: URL) {
        client = FileSyncClient(partialDirectory: dir)
        client.send = { [weak self] cmd in
            guard let self, let link = self.link else { return }
            self.req &+= 1
            link.sendControl(cmd.encode(reqID: self.req))
        }
        client.onPulled = { [weak self] p in self?.pulled.append(p); return true }
    }

    func link(_ link: DeviceLink, didChangeState state: LinkState) {
        if state != .ready { client.linkDown() }
    }
    func link(_ link: DeviceLink, didReceiveAudio data: Data) {}
    func link(_ link: DeviceLink, didReceiveStatus data: Data) {
        if case let .response(r) = DeviceMessage.decode(data) { client.handleResponse(r) }
    }
    func link(_ link: DeviceLink, didReceiveFile data: Data) {
        if let c = FileChunk.decode(data) { client.handleChunk(c) }
    }
    func link(_ link: DeviceLink, event: String, detail: String) {}
}

final class FileSyncEndToEndTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.sync.e2e")

    private func waitUntil(_ timeout: TimeInterval = 5, _ cond: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if queue.sync(execute: cond) { return }
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTFail("等待逾時")
    }

    func testPullTwoFilesResumingAfterOutOfRange() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("e2e-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = LoopbackLink.Config()
        cfg.connectDelay = 0.01
        cfg.mtu = 40 // 每塊 29 bytes，讓傳輸久一點才有機會在中途斷線
        cfg.device.makeEncoder = { FakeEncoder() }
        cfg.device.fileChunksPerPump = 1
        cfg.device.filePumpIntervalMs = 2
        let link = LoopbackLink(queue: queue, config: cfg)
        let h = SyncHarness(dir: dir)
        h.link = link
        link.delegate = h
        link.connect()
        waitUntil { link.state == .ready }

        // 錄兩段（約 0.3 s、0.2 s）
        for ms in [300, 200] {
            queue.sync { link.device.shortPress() }
            Thread.sleep(forTimeInterval: Double(ms) / 1000)
            queue.sync { link.device.longPress() }
        }
        let originals = queue.sync { link.device.storedRecordings.map(\.fileData) }
        XCTAssertEqual(originals.count, 2)

        queue.sync { h.client.start() }
        // 第一個檔案傳到一半時走出範圍
        waitUntil {
            if case let .reading(_, received, total) = h.client.phase { return received > 0 && received < total / 2 }
            return false
        }
        link.setOutOfRange(true)
        waitUntil { link.state == .waitingReconnect }
        queue.sync { XCTAssertEqual(h.client.phase, .idle) }
        link.setOutOfRange(false)
        waitUntil { link.state == .ready }
        queue.sync { h.client.start() }
        waitUntil { h.client.completedCount == 2 && h.client.phase == .idle }

        queue.sync {
            XCTAssertEqual(h.pulled.map(\.data), originals, "兩個檔案與裝置上的 byte 完全相同")
            XCTAssertTrue(h.pulled.allSatisfy { CRC32.checksum($0.data) == $0.entry.crc32 })
            XCTAssertGreaterThanOrEqual(h.client.resumedCount, 1)
            XCTAssertLessThan(h.client.bytesReceived, originals.reduce(0) { $0 + $1.count } * 2, "續傳而不是整檔重來")
            XCTAssertTrue(link.device.storedRecordings.isEmpty, "確認後裝置端刪除")
        }
    }
}
