import Foundation
import NotesKit
import Security
import Translation

/// 每段錄音的逐字稿與摘要（ADR 0016）。檔案放在 `.baf` 旁邊：`<名稱>.transcript.json`、`<名稱>.summary.json`。
/// - 轉文字：裝置上（SpeechTranscriber），錄音結束、從裝置同步回來時自動跑。
/// - 摘要：Claude，要按按鈕（會花錢、要網路）。
/// - 草稿：Apple 裝置上模型（ADR 0018），轉完文字自動跑（免費、離線），存 `<名稱>.summary-apple.json`。
@MainActor
final class NotesStore: ObservableObject {
    enum Job: Equatable {
        case transcribing(progress: Double)
        case summarizing
    }

    /// 草稿進度：第幾步、共幾步（每段一步，最後一步寫標題與總結）；total = 0 表示排隊中。
    struct DraftProgress: Equatable { var step: Int; var total: Int }

    @Published private(set) var transcripts: [String: Transcript] = [:]
    @Published private(set) var summaries: [String: Summary] = [:]
    @Published private(set) var jobs: [String: Job] = [:]
    @Published var errorMessage: String?
    /// 設定頁存了金鑰沒有（只記有沒有，金鑰本身不放在記憶體裡的 published 屬性）。
    @Published private(set) var hasAPIKey = APIKeyStore.load() != nil

    /// 草稿跟轉文字、Claude 摘要分開記，可以同時跑。
    @Published private(set) var drafts: [String: Summary] = [:]
    @Published private(set) var draftJobs: [String: DraftProgress] = [:]
    /// 草稿失敗的原因：顯示在詳細頁草稿區，不跳警告（自動跑的時候使用者沒按任何東西）。
    @Published private(set) var draftErrors: [String: String] = [:]
    /// 轉完文字自動產生草稿（設定頁可關；裝置不支援時不管這個開關都不跑）。
    @Published var autoDraft = UserDefaults.standard.object(forKey: NotesStore.autoDraftKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoDraft, forKey: Self.autoDraftKey) }
    }
    private static let autoDraftKey = "autoDraft"
    /// 一次只跑一段錄音的草稿：新的排在前一個後面（避免同時佔用模型、手機發熱）。
    private var draftTail: Task<Void, Never>?

    /// 翻譯（ADR 0019）：使用者按按鈕才翻；session 由詳細頁的 `.translationTask` 提供。
    @Published private(set) var translations: [String: TranslatedNotes] = [:]
    @Published private(set) var translating: [String: Double] = [:]
    @Published private(set) var translationErrors: [String: String] = [:]
    /// 目標語言；"auto" = 手機的語言（錄音已經是這個語言時改英文）。詳細頁選了語言就記住，下次預設用它。
    @Published var translationTarget = UserDefaults.standard.string(forKey: NotesStore.translationTargetKey) ?? "auto" {
        didSet { UserDefaults.standard.set(translationTarget, forKey: Self.translationTargetKey) }
    }
    private static let translationTargetKey = "translationTarget"
    /// 每組「來源→目標」的語言模型狀態（key = "zh-TW>en"），選單上標 ✓已下載／↓需下載。
    @Published private(set) var languageStatus: [String: NotesTranslator.Status] = [:]

    // MARK: 讀檔

    /// 進詳細頁、清單出現時讀一次（檔案小，直接讀）。
    func load(_ m: RecordingMeta) {
        transcripts[m.id] = try? Transcript.read(from: Transcript.url(forRecording: m.bafURL))
        summaries[m.id] = try? Summary.read(from: Summary.url(forRecording: m.bafURL))
        drafts[m.id] = try? Summary.read(from: Summary.draftURL(forRecording: m.bafURL))
        translations[m.id] = try? TranslatedNotes.read(from: TranslatedNotes.url(forRecording: m.bafURL))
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

    func isDraftStale(_ m: RecordingMeta) -> Bool {
        guard let s = drafts[m.id], let t = transcripts[m.id] else { return false }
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
                if autoDraft, draftUnavailableReason == nil, !t.segments.isEmpty { draft(m) }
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

    // MARK: 草稿（Apple 裝置上模型）

    /// 不能產生草稿的原因；nil = 可以。每次重新查（使用者可能剛打開 Apple Intelligence、模型剛下載完）。
    var draftUnavailableReason: String? {
        if #available(iOS 26.4, *) { return AppleSummarizer.unavailableReason() }
        return "需要 iOS 26.4 以上"
    }

    func draft(_ m: RecordingMeta) {
        guard draftJobs[m.id] == nil, let t = transcripts[m.id] else { return }
        if let why = draftUnavailableReason { draftErrors[m.id] = why; return }
        draftErrors[m.id] = nil
        draftJobs[m.id] = DraftProgress(step: 0, total: 0)
        let previous = draftTail
        draftTail = Task {
            await previous?.value
            defer { draftJobs[m.id] = nil }
            guard #available(iOS 26.4, *) else { return }
            do {
                let s = AppleSummarizer.draft { i, n in
                    Task { @MainActor in
                        if self.draftJobs[m.id] != nil { self.draftJobs[m.id] = DraftProgress(step: i, total: n) }
                    }
                }
                let (summary, _) = try await s.summarize(t, markerFrames: m.markers)
                try summary.write(to: Summary.draftURL(forRecording: m.bafURL))
                drafts[m.id] = summary
            } catch {
                draftErrors[m.id] = "草稿失敗：\(error.localizedDescription)"
            }
        }
    }

    // MARK: 翻譯（Apple Translation，ADR 0019）

    /// 這段逐字稿實際要翻成什麼：設定是自動、或跟來源同語言時用預設。
    func translationTarget(for t: Transcript) -> String {
        if translationTarget == "auto" || TranslatedNotes.sameLanguage(t.locale, translationTarget) {
            return TranslatedNotes.defaultTarget(forSource: t.locale)
        }
        return translationTarget
    }

    /// 逐字稿、摘要、草稿改過（目標語言不同另外顯示，不算過期）。
    func isTranslationStale(_ m: RecordingMeta) -> Bool {
        guard let tr = translations[m.id], let t = transcripts[m.id] else { return false }
        return tr.isStale(transcript: t, summary: summaries[m.id], draft: drafts[m.id])
    }

    /// 查這段錄音能翻成哪些語言、模型下載了沒（進詳細頁時查；使用者可能剛在系統設定下載或刪掉）。
    func refreshLanguageStatus(source: String) async {
        for target in TranslatedNotes.choices(source: source) {
            languageStatus["\(source)>\(target)"] = await NotesTranslator.status(source: source, target: target)
        }
    }

    func languageStatus(source: String, target: String) -> NotesTranslator.Status? {
        languageStatus["\(source)>\(target)"]
    }

    /// 由詳細頁的 `.translationTask` 呼叫（系統會先處理語言模型下載）。
    func translate(_ m: RecordingMeta, using session: TranslationSession) async {
        guard translating[m.id] == nil, let t = transcripts[m.id] else { return }
        let target = translationTarget(for: t)
        translationErrors[m.id] = nil
        translating[m.id] = 0
        defer { translating[m.id] = nil }
        do {
            let n = try await NotesTranslator.translate(
                transcript: t, summary: summaries[m.id], draft: drafts[m.id], target: target, using: session
            ) { p in Task { @MainActor in if self.translating[m.id] != nil { self.translating[m.id] = p } } }
            try n.write(to: TranslatedNotes.url(forRecording: m.bafURL))
            translations[m.id] = n
        } catch is CancellationError {
        } catch {
            translationErrors[m.id] = "翻譯失敗：\(error.localizedDescription)"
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
