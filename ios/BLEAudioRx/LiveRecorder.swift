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

    var startDate: Date { startUnix > 0 ? Date(timeIntervalSince1970: TimeInterval(startUnix)) : receivedAt }
    var duration: TimeInterval { Double(frames) * Double(ProtocolV2.frameMs) / 1000 }
    var bafURL: URL { RecordingStore.directory.appendingPathComponent(fileName) }
    var metaURL: URL { bafURL.deletingPathExtension().appendingPathExtension("json") }
}

/// 把即時串流存成 `.baf`（ADR 0005：Opus 原始資料當正本）。以 seq 對齊，缺的 frame 寫 len = 0。
/// 只在 RxController 的 queue 上使用。
final class LiveRecorder {
    private(set) var meta: RecordingMeta?
    private var writer: BAFWriter?
    private var startTimes: [UInt32: UInt32] = [:]
    var deviceName = ""
    /// 一段結束（完整或中斷）時呼叫。
    var onFinish: ((RecordingMeta) -> Void)?

    // MARK: 裝置事件

    func sessionStarted(session: UInt32, startUnix: UInt32) {
        startTimes[session] = startUnix
        if meta?.session != session { finish(complete: false) }
        if meta == nil { begin(session: session, joinedLate: false) }
    }

    /// 回傳寫入結果（給統計 / log 用）。
    @discardableResult
    func handle(_ p: StreamPacket) -> [BAFWriter.AppendResult] {
        if meta?.session != p.session {
            finish(complete: false)
            begin(session: p.session, joinedLate: p.seq > 0)
        }
        guard let writer else { return [] }
        let results = p.frames.enumerated().map { writer.append(seq: p.seq + UInt32($0.offset), frame: $0.element) }
        sync()
        return results
    }

    func marker(session: UInt32, frame: UInt32) {
        guard meta?.session == session else { return }
        meta?.markers.append(frame)
        save()
    }

    func sessionStopped(session: UInt32, frames: UInt32) {
        guard meta?.session == session, let writer else { return }
        writer.padMissing(upTo: frames)
        finish(complete: true)
    }

    /// 裝置狀態：沒在錄、或已換到別段，就把手上這段收尾（斷線期間結束的段，P3 再從裝置讀完整檔）。
    func status(_ s: StatusSnapshot) {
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
        let header = RecordingFileHeader(session: session, startUnix: start)
        do {
            writer = try BAFWriter(url: RecordingStore.directory.appendingPathComponent(name), header: header)
        } catch {
            writer = nil
            return
        }
        meta = RecordingMeta(fileName: name, session: session, deviceName: deviceName, startUnix: start,
                             receivedAt: now, frames: 0, lostFrames: 0, markers: [], complete: false,
                             joinedLate: joinedLate, size: 0, crc32: 0)
        save()
    }

    private func finish(complete: Bool) {
        guard meta != nil, let writer else { return }
        writer.close()
        sync()
        meta?.complete = complete
        save()
        if let m = meta { onFinish?(m) }
        meta = nil
        self.writer = nil
    }

    private func sync() {
        guard let writer else { return }
        meta?.frames = writer.frameCount
        meta?.lostFrames = writer.lostFrames
        meta?.size = writer.byteCount
        meta?.crc32 = writer.crc32
    }

    private var lastSave = Date.distantPast

    /// 中繼資料：開始、標記、結束時寫；錄音中每 10 秒更新一次（App 被終止也留得下大致長度）。
    private func save(force: Bool = true) {
        guard let meta else { return }
        if !force, Date().timeIntervalSince(lastSave) < 10 { return }
        lastSave = Date()
        if let data = try? JSONEncoder().encode(meta) { try? data.write(to: meta.metaURL, options: .atomic) }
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
            .filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(RecordingMeta.self, from: Data(contentsOf: $0)) }
        // 同裝置、同段號、開始時間相同（或即時串流沒拿到開始時間），且還沒被同步過的才算同一段。
        let existing = metas.filter {
            $0.session == p.entry.session && $0.deviceName == deviceName && $0.syncedFromDevice != true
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
}
