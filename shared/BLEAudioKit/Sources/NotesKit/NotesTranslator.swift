// 用 Apple Translation framework 在裝置上翻譯逐字稿、摘要、草稿（ADR 0019）。
// session 由呼叫的人提供：App 用 SwiftUI `.translationTask`（系統會跳出模型下載提示），
// CLI 用 `TranslationSession(installedSource:target:)`（模型要已下載）。
#if canImport(Translation)
import Foundation
import Translation

@available(iOS 18, macOS 15, *)
public enum NotesTranslator {
    public enum Status: Sendable, Equatable {
        case installed       // 可以直接翻
        case needsDownload   // 支援，但模型還沒下載（App 會跳下載提示）
        case unsupported     // 這組語言不支援
    }

    public static func status(source: String, target: String) async -> Status {
        let s = await LanguageAvailability().status(from: Locale.Language(identifier: source),
                                                    to: Locale.Language(identifier: target))
        switch s {
        case .installed: return .installed
        case .supported: return .needsDownload
        default: return .unsupported
        }
    }

    /// 分批翻（每批 `batchSize` 句），每批結束回報進度（0–1）。
    public static func translate(transcript: Transcript, summary: Summary?, draft: Summary?, target: String,
                                 using session: TranslationSession, batchSize: Int = 20,
                                 progress: (@Sendable (Double) -> Void)? = nil) async throws -> TranslatedNotes {
        let items = TranslatedNotes.items(transcript: transcript, summary: summary, draft: draft)
        var out: [String: String] = [:]
        var done = 0
        while done < items.count {
            try Task.checkCancellation()
            let batch = items[done ..< min(done + batchSize, items.count)]
            let requests = batch.map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.id) }
            for r in try await session.translations(from: requests) {
                if let id = r.clientIdentifier { out[id] = r.targetText }
            }
            done += batch.count
            progress?(Double(done) / Double(items.count))
        }
        return TranslatedNotes.assemble(transcript: transcript, summary: summary, draft: draft,
                                        target: target, translated: out)
    }
}
#endif
