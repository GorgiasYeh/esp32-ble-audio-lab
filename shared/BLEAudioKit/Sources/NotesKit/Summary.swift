// 摘要格式（ADR 0016）。存成 `<錄音名稱>.summary.json`，放在 `.baf` 旁邊。
import Foundation

public struct Summary: Codable, Equatable, Sendable {
    /// 一段（有標記時依標記分段；沒有時依話題分）。
    public struct Section: Codable, Equatable, Sendable {
        public var heading: String
        public var points: [String]

        public init(heading: String, points: [String]) {
            self.heading = heading
            self.points = points
        }
    }

    /// 模型產生的內容（跟送出的 JSON schema 一一對應）。
    public struct Content: Codable, Equatable, Sendable {
        public var title: String
        public var overview: String
        public var sections: [Section]
        public var todos: [String]
        public var decisions: [String]

        public init(title: String, overview: String, sections: [Section], todos: [String], decisions: [String]) {
            self.title = title
            self.overview = overview
            self.sections = sections
            self.todos = todos
            self.decisions = decisions
        }
    }

    public var version = 1
    public var content: Content
    /// 實際產生回應的模型（被安全分類器拒絕、改由備援模型回答時會不同）。
    public var model: String
    public var createdAt: Date
    /// 用的是哪一版逐字稿（逐字稿重轉後，摘要就過期了）。
    public var transcriptCreatedAt: Date
    public var inputTokens: Int
    public var outputTokens: Int

    public init(content: Content, model: String, createdAt: Date = Date(), transcriptCreatedAt: Date,
                inputTokens: Int, outputTokens: Int) {
        self.content = content
        self.model = model
        self.createdAt = createdAt
        self.transcriptCreatedAt = transcriptCreatedAt
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }

    // MARK: 檔案

    /// `S12.baf` → `S12.summary.json`。
    public static func url(forRecording baf: URL) -> URL {
        baf.deletingPathExtension().appendingPathExtension("summary.json")
    }

    /// 裝置上模型的草稿（ADR 0018）：`S12.baf` → `S12.summary-apple.json`，跟 Claude 摘要分開存。
    public static func draftURL(forRecording baf: URL) -> URL {
        baf.deletingPathExtension().appendingPathExtension("summary-apple.json")
    }

    public func write(to url: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        try e.encode(self).write(to: url, options: .atomic)
    }

    public static func read(from url: URL) throws -> Summary {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(Summary.self, from: Data(contentsOf: url))
    }

    /// Markdown 版（notes-cli 印出、App 分享用）。
    public var markdown: String {
        var s = "# \(content.title)\n\n\(content.overview)\n"
        for sec in content.sections {
            s += "\n## \(sec.heading)\n" + sec.points.map { "- \($0)\n" }.joined()
        }
        if !content.decisions.isEmpty { s += "\n## 決議\n" + content.decisions.map { "- \($0)\n" }.joined() }
        if !content.todos.isEmpty { s += "\n## 待辦\n" + content.todos.map { "- [ ] \($0)\n" }.joined() }
        return s
    }
}
