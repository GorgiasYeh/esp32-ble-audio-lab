import AVFoundation
import BLEAudioKit
import Foundation
import NotesKit

/// App 內的錄音清單：`.baf` 正本 + `.json` 中繼資料；播放時解碼 Opus，分享時才轉 m4a（ADR 0005）。
/// 不設定 AVAudioSession（沿用系統預設的 soloAmbient：靜音開關打開時不會出聲）。
@MainActor
final class RecordingStore: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var items: [RecordingMeta] = []
    @Published private(set) var playingID: String?
    @Published private(set) var busyID: String?
    @Published var errorMessage: String?

    private var player: AVAudioPlayer?

    nonisolated static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("recordings", isDirectory: true)
    }

    override init() {
        super.init()
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        reload()
    }

    func reload() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: nil)) ?? []
        var metas = urls.filter(RecordingMeta.isMetaFile)
            .compactMap { try? JSONDecoder().decode(RecordingMeta.self, from: Data(contentsOf: $0)) }
        let dups = RecordingMerge.duplicates(in: metas)
        for m in dups { Self.removeFiles(of: m) }
        metas.removeAll { m in dups.contains { $0.id == m.id } }
        items = metas.sorted { $0.receivedAt > $1.receivedAt }
    }

    func delete(_ m: RecordingMeta) {
        if playingID == m.id { stop() }
        Self.removeFiles(of: m)
        reload()
    }

    /// 錄音、中繼資料、逐字稿、摘要一起刪（ADR 0016）。
    private static func removeFiles(of m: RecordingMeta) {
        for url in [m.bafURL, m.metaURL, Transcript.url(forRecording: m.bafURL), Summary.url(forRecording: m.bafURL)] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: 播放

    func togglePlay(_ m: RecordingMeta) {
        if playingID == m.id { stop(); return }
        play(m, from: 0)
    }

    /// 從第 `time` 秒開始播（逐字稿點一句）。同一段已解碼好的話直接跳過去，不重新解碼。
    func play(_ m: RecordingMeta, from time: TimeInterval) {
        if playingID == m.id, let player {
            player.currentTime = time
            if !player.isPlaying { player.play() }
            return
        }
        stop()
        busyID = m.id
        Task {
            defer { busyID = nil }
            do {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("playback.wav")
                try await Self.decode(m, to: url, m4a: false)
                let p = try AVAudioPlayer(contentsOf: url)
                p.delegate = self
                p.currentTime = time
                p.play()
                player = p
                playingID = m.id
            } catch {
                errorMessage = "播放失敗：\(error.localizedDescription)"
            }
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playingID = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }

    // MARK: 匯出

    /// 轉成 m4a 放在暫存資料夾，回傳檔案位置給分享面板。
    func exportM4A(_ m: RecordingMeta) async -> URL? {
        busyID = m.id
        defer { busyID = nil }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("錄音-\(f.string(from: m.startDate))-S\(m.session).m4a")
        do {
            try await Self.decode(m, to: url, m4a: true)
            return url
        } catch {
            errorMessage = "匯出失敗：\(error.localizedDescription)"
            return nil
        }
    }

    private nonisolated static func decode(_ m: RecordingMeta, to url: URL, m4a: Bool) async throws {
        try await Task.detached(priority: .userInitiated) {
            let data = try Data(contentsOf: m.bafURL)
            guard let file = BAF.decode(data) else { throw CocoaError(.fileReadCorruptFile) }
            let pcm = try OpusDecoder().decodeAll(file.frames)
            if m4a { try AudioExport.writeM4A(pcm, to: url) } else { try AudioExport.writeWAV(pcm, to: url) }
        }.value
    }
}
