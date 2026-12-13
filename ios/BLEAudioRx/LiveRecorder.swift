import BLEAudioKit
import Foundation

/// 一段錄音的中繼資料，與 `.baf` 放在一起（同名 `.json`）。
struct RecordingMeta: Codable, Identifiable, Equatable {
    var id: String { fileName }
    var fileName: String
    var session: UInt32
    var deviceName: String
    /// 裝置時間（unix 秒）；裝置未對時為 0，改用 receivedAt 顯示。
    var startUnix: UInt32
    var receivedAt: Date
    var frames: UInt32
    var lostFrames: UInt32
    var markers: [UInt32]
    /// 收到 sessionStopped（知道總長度）。
    var complete: Bool
    /// 中途才連上（開頭的 frame 只在裝置上，P3 讀檔補齊）。
    var joinedLate: Bool
    var size: Int
    var crc32: UInt32
    /// 由 P3 讀檔取得的完整檔（裝置上的正本，已驗 CRC）；即時串流存的為 nil。
    var syncedFromDevice: Bool?
    /// 即時串流階段由補傳（F4）補回的 frame 數。
    var recoveredFrames: UInt32?

    var startDate: Date { startUnix > 0 ? Date(timeIntervalSince1970: TimeInterval(startUnix)) : receivedAt }
    var duration: TimeInterval { Double(frames) * Double(ProtocolV2.frameMs) / 1000 }
    var bafURL: URL { RecordingStore.directory.appendingPathComponent(fileName) }
    var metaURL: URL { bafURL.deletingPathExtension().appendingPathExtension("json") }

    /// 錄音資料夾裡的 `.json` 只有這種是錄音中繼資料；`*.transcript.json`、`*.summary.json` 是逐字稿與摘要（ADR 0016）。
    static func isMetaFile(_ url: URL) -> Bool {
        // meta 是 `S12-….json`；逐字稿、摘要、草稿、翻譯都是 `S12-….xxx.json`（兩個副檔名），不算（ADR 0019）。
        return url.pathExtension == "json" && url.deletingPathExtension().pathExtension.isEmpty
    }
}

/// 把即時串流與補傳（F4）存成 `.baf`（ADR 0005：Opus 原始資料當正本）。
/// frame 依 seq 放在記憶體（`FrameAssembler`），補傳晚到的也放得回原位；缺的寫 len = 0。
/// 錄音中每 10 秒、結束時整檔重寫（1 小時約 11 MB，ADR 0006）。只在 RxController 的 queue 上使用。
final class LiveRecorder {
    private(set) var meta: RecordingMeta?
    private(set) var assembler: FrameAssembler?
    private var startTimes: [UInt32: UInt32] = [:]
    /// 剛收到 sessionStopped 的段：背壓時最後幾包音訊會比事件晚到，不能當成新的一段（否則清單多一筆殘段）。
    private var stoppedSession: UInt32?
    /// 每段開始時才讀：App 啟動時還沒連上裝置，名稱是空字串，不能先存下來。
    var deviceName: () -> String = { "" }
    /// 一段結束（完整或中斷）時呼叫。
    var onFinish: ((RecordingMeta) -> Void)?

    // MARK: 裝置事件

    func sessionStarted(session: UInt32, startUnix: UInt32) {
        startTimes[session] = startUnix
        stoppedSession = nil
        if meta?.session != session { finish(complete: false) }
        if meta == nil { begin(session: session, joinedLate: false) }
    }

    /// 即時串流封包。回傳是否在前面留下新缺口。
    @discardableResult
    func handle(_ p: StreamPacket) -> Bool {
        if p.session == stoppedSession { return false }
        if meta?.session != p.session {
            finish(complete: false)
            begin(session: p.session, joinedLate: p.seq > 0)
        }
        guard let a = assembler else { return false }
        let missingBefore = a.missingCount
        for (i, f) in p.frames.enumerated() { a.insert(seq: p.seq + UInt32(i), frame: f) }
        sync()
        return a.missingCount > missingBefore
    }

    /// 補傳封包（flags bit0）：只放進目前這一段；回傳補上的 frame 數。
    @discardableResult
    func handleResent(_ p: StreamPacket) -> Int {
        guard let a = assembler, a.session == p.session else { return 0 }
        let before = a.recoveredCount
        for (i, f) in p.frames.enumerated() { a.insert(seq: p.seq + UInt32(i), frame: f) }
        sync()
        return a.recoveredCount - before
    }

    func marker(session: UInt32, frame: UInt32) {
        guard meta?.session == session else { return }
        meta?.markers.append(frame)
        save()
    }

    func sessionStopped(session: UInt32, frames: UInt32) {
        stoppedSession = session
        guard meta?.session == session, let a = assembler else { return }
        a.extend(to: Int(frames))
        finish(complete: true)
    }

    /// 裝置狀態：沒在錄、或已換到別段，就把手上這段收尾（斷線期間結束的段，P3 再從裝置讀完整檔）。
    func status(_ s: StatusSnapshot) {
        if s.state == .recording, s.session == stoppedSession { stoppedSession = nil }
        guard let meta else { return }
        if s.state == .idle || s.session != meta.session { finish(complete: false) }
    }

    // MARK: 內部

    private func begin(session: UInt32, joinedLate: Bool) {
        let now = Date()
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let name = "S\(session)-\(f.string(from: now)).baf"
        let start = startTimes[session] ?? 0
        assembler = FrameAssembler(session: session)
        meta = RecordingMeta(fileName: name, session: session, deviceName: deviceName(), startUnix: start,
                             receivedAt: now, frames: 0, lostFrames: 0, markers: [], complete: false,
                             joinedLate: joinedLate, size: 0, crc32: 0)
        writeFile()
        save()
    }

    private func finish(complete: Bool) {
        guard meta != nil else { return }
        sync()
        meta?.complete = complete
        writeFile()
        save()
        if let m = meta { onFinish?(m) }
        meta = nil
        assembler = nil
    }

    private func sync() {
        guard let a = assembler else { return }
        meta?.frames = UInt32(a.count)
        meta?.lostFrames = UInt32(a.missingCount)
        meta?.recoveredFrames = UInt32(a.recoveredCount)
    }

    private func writeFile() {
        guard let a = assembler, let m = meta else { return }
        let data = a.encodeBAF(startUnix: m.startUnix)
        do {
            try FileManager.default.createDirectory(at: RecordingStore.directory, withIntermediateDirectories: true)
            try data.write(to: m.bafURL, options: .atomic)
            meta?.size = data.count
            meta?.crc32 = CRC32.checksum(data)
        } catch {}
    }

    private var lastSave = Date.distantPast

    /// 中繼資料：開始、標記、結束時寫；錄音中每 10 秒連同 `.baf` 更新一次（App 被終止也留得下大部分）。
    private func save(force: Bool = true) {
        guard meta != nil else { return }
        if !force {
            guard Date().timeIntervalSince(lastSave) >= 10 else { return }
            writeFile()
        }
        lastSave = Date()
        if let m = meta, let data = try? JSONEncoder().encode(m) { try? data.write(to: m.metaURL, options: .atomic) }
    }

    func periodicSave() { save(force: false) }
}

/// 把從裝置讀回、已驗 CRC 的完整檔併進錄音清單（ADR 0005：裝置檔與 App 正本同格式，直接覆蓋）。
/// 同一段已有即時串流存的檔就換掉它（補齊斷線缺口、中途才連上的開頭）；沒有就新增一筆。
enum RecordingMerge {
    static func save(_ p: FileSyncClient.Pulled, deviceName: String) throws -> RecordingMeta {
        guard let file = BAF.decode(p.data) else { throw CocoaError(.fileReadCorruptFile) }
        let dir = RecordingStore.directory
        let metas = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter(RecordingMeta.isMetaFile)
            .compactMap { try? JSONDecoder().decode(RecordingMeta.self, from: Data(contentsOf: $0)) }
        // 同裝置、同段號、開始時間相同（或即時串流沒拿到開始時間），且還沒被同步過的才算同一段。
        // 裝置名稱空白：舊版 App 的即時串流檔（名稱在連上前就取了），也算同一台。
        let existing = metas.filter {
            $0.session == p.entry.session && ($0.deviceName == deviceName || $0.deviceName.isEmpty)
                && $0.syncedFromDevice != true
                && ($0.startUnix == p.entry.startUnix || $0.startUnix == 0)
        }.max { $0.receivedAt < $1.receivedAt }

        var m: RecordingMeta
        if let existing {
            m = existing
        } else {
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss"
            let start = p.entry.startUnix > 0 ? Date(timeIntervalSince1970: TimeInterval(p.entry.startUnix)) : Date()
            m = RecordingMeta(fileName: "S\(p.entry.session)-\(f.string(from: start)).baf", session: p.entry.session,
                              deviceName: deviceName, startUnix: p.entry.startUnix, receivedAt: Date(), frames: 0,
                              lostFrames: 0, markers: [], complete: false, joinedLate: false, size: 0, crc32: 0)
        }
        try p.data.write(to: m.bafURL, options: .atomic)
        m.startUnix = p.entry.startUnix
        m.frames = UInt32(file.frames.count)
        m.lostFrames = UInt32(file.frames.filter(\.isEmpty).count)
        m.markers = p.markers
        m.complete = true
        m.joinedLate = false
        m.size = p.data.count
        m.crc32 = p.entry.crc32
        m.syncedFromDevice = true
        try JSONEncoder().encode(m).write(to: m.metaURL, options: .atomic)
        return m
    }

    /// 舊版 App 留下的重複：即時串流存的那份與裝置同步的那份內容完全相同（段號、大小、CRC 都一樣），
    /// 回傳可以刪掉的即時串流那份。內容不同的（例如有缺 frame）不算重複，留給使用者判斷。
    static func duplicates(in metas: [RecordingMeta]) -> [RecordingMeta] {
        let synced = Set(metas.filter { $0.syncedFromDevice == true }.map { "\($0.session)/\($0.size)/\($0.crc32)" })
        return metas.filter {
            $0.syncedFromDevice != true && $0.size > 0 && synced.contains("\($0.session)/\($0.size)/\($0.crc32)")
        }
    }
}
