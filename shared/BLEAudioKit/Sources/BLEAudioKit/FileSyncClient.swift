import Foundation

/// App 端的檔案同步（F5，ble-gatt.md「傳檔」流程）：
/// listFiles（分頁）→ 每個已結束的段 readFile（從已收到的 bytes 續傳）→ 驗 CRC32 → getMarkers → 交給 App 存檔 → deleteFile。
/// 收到一半的檔案存在 `partialDirectory`，斷線或 App 重開後從同一個 offset 繼續。
/// 不碰傳輸層：由外部轉送 Control 回應與 File 分塊，並提供送指令的方法。只能在單一序列 queue 上使用。
public final class FileSyncClient {
    public struct Pulled {
        public var entry: FileEntry
        public var data: Data
        public var markers: [UInt32]
    }

    public enum Phase: Equatable {
        case idle
        case listing
        case reading(session: UInt32, received: Int, total: Int)
        case markers(session: UInt32)
        case deleting(session: UInt32)
    }

    public struct Progress: Equatable {
        public var phase: Phase
        /// 這一輪第幾個檔案（從 1 起）與總數。
        public var fileIndex: Int
        public var fileCount: Int
    }

    /// 送 Control 指令（外部負責 req_id）。
    public var send: ((Command) -> Void)?
    /// 檔案驗證完成。回傳 true 表示 App 已存好，才會要求裝置刪除。
    public var onPulled: ((Pulled) -> Bool)?
    public var onProgress: ((Progress) -> Void)?
    public var onLog: ((String) -> Void)?
    /// 沒有進度多久就重送 readFile（斷線、分塊遺失）。
    public var stallTimeout: TimeInterval = 3

    public private(set) var phase: Phase = .idle { didSet { report() } }
    public private(set) var completedCount = 0
    public private(set) var bytesReceived = 0
    public private(set) var resumedCount = 0
    public private(set) var crcFailures = 0
    /// 發現缺塊（或裝置傳完但還沒收滿）而立刻重讀的次數。
    public private(set) var rereadCount = 0

    private let partialDirectory: URL
    private var listed: [FileEntry] = []
    private var queue: [FileEntry] = []
    private var current: FileEntry?
    private var partial = Data()
    private var markers: [UInt32] = []
    private var lastProgress = Date()
    private var retriedAfterCRC = Set<UInt32>()
    private var roundCount = 0
    private var needsAnotherRound = false
    /// 已送 readFile、還沒收到回應：這段時間的缺塊可能是舊傳輸留下的，不重複要求。
    private var awaitingReadAck = false

    public init(partialDirectory: URL) {
        self.partialDirectory = partialDirectory
        try? FileManager.default.createDirectory(at: partialDirectory, withIntermediateDirectories: true)
    }

    // MARK: - 外部事件

    /// 開始一輪同步（已在同步中則等這輪結束後再跑一輪）。
    public func start() {
        guard phase == .idle else { needsAnotherRound = true; return }
        needsAnotherRound = false
        listed = []
        queue = []
        phase = .listing
        lastProgress = Date()
        send?(.listFiles(startIndex: 0))
    }

    /// 連線中斷：停在目前位置（收到的部分已在磁碟上），重連後再 `start()`。
    public func linkDown() {
        if phase != .idle { onLog?("同步暫停（斷線）：\(describe(phase))") }
        current = nil
        queue = []
        awaitingReadAck = false
        phase = .idle
    }

    public func handleResponse(_ r: DeviceMessage.Response) {
        guard let op = r.opcode else { return }
        switch (op, phase) {
        case (.listFiles, .listing):
            guard r.result == .ok, case let .files(total, start, entries) = r.body else { return fail("listFiles \(r.result)") }
            listed += entries
            lastProgress = Date()
            let next = Int(start) + entries.count
            if next < Int(total), !entries.isEmpty {
                send?(.listFiles(startIndex: UInt16(next)))
            } else {
                queue = listed.filter { !$0.recording }
                roundCount = queue.count
                onLog?("裝置有 \(listed.count) 個檔案，\(queue.count) 個可同步")
                nextFile()
            }
        case (.readFile, .reading(let session, _, _)):
            awaitingReadAck = false
            guard r.result == .ok, case let .readFile(length) = r.body else {
                if r.result == .busy { return } // 等逾時再試
                onLog?("readFile session=\(session) 失敗：\(r.result)，略過")
                return nextFile()
            }
            lastProgress = Date()
            if length == 0 { verify() }
        case (.getMarkers, .markers(let session)):
            guard r.result == .ok, case let .markers(total, start, frames) = r.body else {
                onLog?("getMarkers session=\(session) 失敗：\(r.result)")
                return deliver()
            }
            markers += frames
            let next = Int(start) + frames.count
            if next < Int(total), !frames.isEmpty { send?(.getMarkers(session: session, startIndex: UInt16(next))) }
            else { deliver() }
        case (.deleteFile, .deleting(let session)):
            if r.result != .ok { onLog?("deleteFile session=\(session) 失敗：\(r.result)") }
            removePartial(for: current)
            completedCount += 1
            nextFile()
        default:
            break
        }
    }

    public func handleChunk(_ c: FileChunk) {
        guard case let .reading(session, _, total) = phase, c.session == session else { return }
        // 分塊必須連續。跳號（中間有塊遺失）就丟掉，並立刻從缺的地方重讀（裝置以新的 readFile 取代舊的傳輸）。
        guard Int(c.offset) == partial.count else {
            if Int(c.offset) > partial.count { reread(session, reason: "缺塊 offset \(partial.count)") }
            return
        }
        partial.append(c.data)
        appendToDisk(c.data)
        bytesReceived += c.data.count
        lastProgress = Date()
        phase = .reading(session: session, received: partial.count, total: total)
        if partial.count >= total { verify() }
    }

    /// 裝置的狀態顯示沒有在傳檔（Status flags bit2 = 0）：若還沒收滿，代表最後幾塊遺失，立刻重讀。
    public func deviceTransferIdle() {
        guard case let .reading(session, received, total) = phase, received < total else { return }
        reread(session, reason: "裝置已傳完，還差 \(total - received) bytes")
    }

    private func reread(_ session: UInt32, reason: String) {
        guard !awaitingReadAck else { return }
        rereadCount += 1
        lastProgress = Date()
        onLog?("\(reason)，從 \(partial.count) 重讀 session=\(session)")
        readFile(session, from: partial.count)
    }

    private func readFile(_ session: UInt32, from offset: Int) {
        awaitingReadAck = true
        send?(.readFile(session: session, offset: UInt32(offset), length: 0))
    }

    /// 定期呼叫（例如每秒）：卡住太久就重送目前這一步。
    public func tick(now: Date = Date()) {
        guard phase != .idle, now.timeIntervalSince(lastProgress) > stallTimeout else { return }
        lastProgress = now
        switch phase {
        case .listing: start(restart: true)
        case let .reading(session, received, _):
            onLog?("讀檔逾時，從 \(received) 續傳 session=\(session)")
            resumedCount += 1
            readFile(session, from: received)
        case let .markers(session): send?(.getMarkers(session: session, startIndex: UInt16(markers.count)))
        case let .deleting(session): send?(.deleteFile(session: session))
        case .idle: break
        }
    }

    // MARK: - 流程

    private func start(restart: Bool) {
        phase = .idle
        start()
    }

    private func nextFile() {
        guard !queue.isEmpty else {
            current = nil
            phase = .idle
            if needsAnotherRound { start() }
            return
        }
        let e = queue.removeFirst()
        current = e
        markers = []
        partial = loadPartial(for: e)
        if partial.count > Int(e.size) { partial = Data(); removePartial(for: e) }
        if partial.count > 0 {
            resumedCount += 1
            onLog?("續傳 session=\(e.session)：已有 \(partial.count) / \(e.size) bytes")
        }
        phase = .reading(session: e.session, received: partial.count, total: Int(e.size))
        lastProgress = Date()
        if partial.count == Int(e.size) { verify(); return }
        readFile(e.session, from: partial.count)
    }

    private func verify() {
        guard let e = current else { return }
        let crc = CRC32.checksum(partial)
        guard crc == e.crc32 else {
            crcFailures += 1
            removePartial(for: e)
            if retriedAfterCRC.insert(e.session).inserted {
                onLog?(String(format: "CRC 不符 session=%u（%08X ≠ %08X），整檔重讀", e.session, crc, e.crc32))
                queue.insert(e, at: 0)
            } else {
                onLog?("CRC 再次不符 session=\(e.session)，略過")
            }
            return nextFile()
        }
        phase = .markers(session: e.session)
        send?(.getMarkers(session: e.session, startIndex: 0))
    }

    private func deliver() {
        guard let e = current else { return }
        let saved = onPulled?(Pulled(entry: e, data: partial, markers: markers)) ?? false
        guard saved else {
            onLog?("App 未能存檔 session=\(e.session)，保留在裝置上")
            return nextFile()
        }
        phase = .deleting(session: e.session)
        send?(.deleteFile(session: e.session))
    }

    private func fail(_ why: String) {
        onLog?("同步失敗：\(why)")
        phase = .idle
    }

    private func report() {
        let index = phase == .idle ? 0 : roundCount - queue.count
        onProgress?(Progress(phase: phase, fileIndex: index, fileCount: roundCount))
    }

    private func describe(_ p: Phase) -> String {
        switch p {
        case .idle: "idle"
        case .listing: "列檔"
        case let .reading(s, r, t): "讀 session=\(s) \(r)/\(t)"
        case let .markers(s): "讀標記 session=\(s)"
        case let .deleting(s): "刪除 session=\(s)"
        }
    }

    // MARK: - 未完成的檔案（續傳用）

    /// 以 session + 開始時間 + CRC 命名：裝置上的檔案若換了內容（例如虛擬裝置重開後 session 重複），就不會接錯。
    private func partialURL(for e: FileEntry) -> URL {
        partialDirectory.appendingPathComponent(String(format: "S%u-%u-%08X.part", e.session, e.startUnix, e.crc32))
    }

    private func loadPartial(for e: FileEntry) -> Data {
        (try? Data(contentsOf: partialURL(for: e))) ?? Data()
    }

    private func appendToDisk(_ d: Data) {
        guard let e = current else { return }
        let url = partialURL(for: e)
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        h.seekToEndOfFile()
        h.write(d)
        try? h.close()
    }

    private func removePartial(for e: FileEntry?) {
        guard let e else { return }
        try? FileManager.default.removeItem(at: partialURL(for: e))
    }
}
