import Foundation
import NotesKit
import Security

/// 每段錄音的逐字稿與摘要（ADR 0016）。檔案放在 `.baf` 旁邊：`<名稱>.transcript.json`、`<名稱>.summary.json`。
/// - 轉文字：裝置上（SpeechTranscriber），錄音結束、從裝置同步回來時自動跑。
/// - 摘要：Claude，要按按鈕（會花錢、要網路）。
@MainActor
final class NotesStore: ObservableObject {
    enum Job: Equatable {
        case transcribing(progress: Double)
        case summarizing
    }

    @Published private(set) var transcripts: [String: Transcript] = [:]
    @Published private(set) var summaries: [String: Summary] = [:]
    @Published private(set) var jobs: [String: Job] = [:]
    @Published var errorMessage: String?
    /// 設定頁存了金鑰沒有（只記有沒有，金鑰本身不放在記憶體裡的 published 屬性）。
    @Published private(set) var hasAPIKey = APIKeyStore.load() != nil

    // MARK: 讀檔

    /// 進詳細頁、清單出現時讀一次（檔案小，直接讀）。
    func load(_ m: RecordingMeta) {
        transcripts[m.id] = try? Transcript.read(from: Transcript.url(forRecording: m.bafURL))
        summaries[m.id] = try? Summary.read(from: Summary.url(forRecording: m.bafURL))
    }

    /// 逐字稿是不是對應目前的錄音檔（從裝置同步回來後檔案會變長，要重轉）。
    func isStale(_ m: RecordingMeta) -> Bool {
        guard let t = transcripts[m.id] else { return false }
        return abs(t.audioDuration - m.duration) > 0.5
    }

    /// 摘要是不是用目前這份逐字稿產生的。
    func isSummaryStale(_ m: RecordingMeta) -> Bool {
        guard let s = summaries[m.id], let t = transcripts[m.id] else { return false }
        return s.transcriptCreatedAt != t.createdAt
    }

    // MARK: 轉文字

    /// 轉文字途中錄音檔又被換掉（例如同步回完整檔）：做完這次再轉一次。
    private var rerun: [String: RecordingMeta] = [:]

    func transcribe(_ m: RecordingMeta) {
        if case .transcribing = jobs[m.id] { rerun[m.id] = m; return }
        guard jobs[m.id] == nil else { return }
        jobs[m.id] = .transcribing(progress: 0)
        Task {
            defer {
                jobs[m.id] = nil
                if let again = rerun.removeValue(forKey: m.id) { transcribe(again) }
            }
            do {
                let t = try await AppleTranscriber.transcribe(recording: m.bafURL) { p in
                    Task { @MainActor in
                        if case .transcribing = self.jobs[m.id] { self.jobs[m.id] = .transcribing(progress: p) }
                    }
                }
                try t.write(to: Transcript.url(forRecording: m.bafURL))
                transcripts[m.id] = t
            } catch {
                errorMessage = "轉文字失敗：\(error.localizedDescription)"
            }
        }
    }

    // MARK: 摘要

    func summarize(_ m: RecordingMeta) {
        guard jobs[m.id] == nil, let t = transcripts[m.id] else { return }
        guard let key = APIKeyStore.load() else { errorMessage = "請先到設定頁輸入 Claude API key"; return }
        jobs[m.id] = .summarizing
        Task {
            defer { jobs[m.id] = nil }
            do {
                let s = try await Summarizer(apiKey: key).summarize(t, markerFrames: m.markers)
                try s.write(to: Summary.url(forRecording: m.bafURL))
                summaries[m.id] = s
            } catch {
                errorMessage = "摘要失敗：\(error.localizedDescription)"
            }
        }
    }

    // MARK: 金鑰

    func saveKey(_ key: String) throws {
        try APIKeyStore.save(key.trimmingCharacters(in: .whitespacesAndNewlines))
        hasAPIKey = true
    }

    func deleteKey() {
        APIKeyStore.delete()
        hasAPIKey = false
    }

    /// 測試連線：列出模型（不花錢）。
    func verifyKey() async throws {
        guard let key = APIKeyStore.load() else { throw SummarizerError.missingAPIKey }
        try await Summarizer(apiKey: key).verifyKey()
    }
}

/// Claude API key 存在 iOS 鑰匙圈（ADR 0016：不進版控、不包進 App）。
/// 只在這台裝置解鎖後可讀，不同步到 iCloud。
enum APIKeyStore {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "anthropic-api-key",
        kSecAttrAccount as String: "default",
    ]

    static func load() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
              let s = String(data: d, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    static func save(_ key: String) throws {
        guard !key.isEmpty else { throw SummarizerError.missingAPIKey }
        delete()
        var q = query
        q[kSecValueData as String] = Data(key.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}
