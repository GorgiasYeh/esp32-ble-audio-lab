// 翻譯結果（ADR 0019）。存成 `<錄音名稱>.translation.json`，放在 `.baf` 旁邊，一次一種目標語言。
// 這個檔案只用 Foundation：要翻哪些字（items）、翻完怎麼組回去（assemble）都在這裡，Mac 上的 swift test 直接測。
// 真正呼叫 Apple Translation 的部分在 NotesTranslator.swift。
import Foundation

public struct TranslatedNotes: Codable, Equatable, Sendable {
    public var version = 1
    /// 來源語言（逐字稿的 locale，例如 zh-TW）。
    public var source: String
    /// 目標語言（BCP 47，例如 en、zh-Hant）。
    public var target: String
    public var createdAt: Date
    /// 翻譯時用的逐字稿／摘要／草稿版本；跟目前的不一樣就是過期。
    public var transcriptCreatedAt: Date
    public var summaryCreatedAt: Date?
    public var draftCreatedAt: Date?
    /// 逐字稿每句的譯文，跟 `Transcript.segments` 一一對應。
    public var segments: [String]
    public var summary: Summary.Content?
    public var draft: Summary.Content?

    public init(source: String, target: String, createdAt: Date = Date(), transcriptCreatedAt: Date,
                summaryCreatedAt: Date?, draftCreatedAt: Date?, segments: [String],
                summary: Summary.Content?, draft: Summary.Content?) {
        self.source = source
        self.target = target
        self.createdAt = createdAt
        self.transcriptCreatedAt = transcriptCreatedAt
        self.summaryCreatedAt = summaryCreatedAt
        self.draftCreatedAt = draftCreatedAt
        self.segments = segments
        self.summary = summary
        self.draft = draft
    }

    // MARK: 目標語言

    /// 常用目標語言（Apple Translation 都支援；執行時仍要查模型有沒有下載）。
    public static let targets = ["en", "ja", "ko", "zh-Hant"]

    /// 選單要列的語言：常用語言＋手機語言（不在清單裡時），拿掉跟來源同語言的。
    public static func choices(source: String, preferred: [String] = Locale.preferredLanguages) -> [String] {
        var out = targets
        if let p = preferred.first.map(normalize), !out.contains(p) { out.insert(p, at: 0) }
        return out.filter { !sameLanguage($0, source) }
    }

    public static func displayName(_ id: String) -> String {
        if let n = ["en": "英文", "ja": "日文", "ko": "韓文", "zh-Hant": "繁體中文", "zh-Hans": "簡體中文"][id] { return n }
        return Locale(identifier: "zh-Hant-TW").localizedString(forIdentifier: id) ?? id
    }

    /// 系統語言碼 → 翻譯用的語言碼：zh-Hant-TW → zh-Hant、zh-Hans-CN → zh-Hans、en-US → en。
    public static func normalize(_ id: String) -> String {
        let parts = id.split(separator: "-").map(String.init)
        guard let lang = parts.first?.lowercased() else { return id }
        if lang == "zh" {
            if parts.contains("Hans") || parts.contains("CN") || parts.contains("SG") { return "zh-Hans" }
            return "zh-Hant"
        }
        return lang
    }

    /// 預設目標：手機的語言；錄音已經是這個語言時改用英文（錄音是英文就用繁體中文）。
    public static func defaultTarget(forSource source: String, preferred: [String] = Locale.preferredLanguages) -> String {
        let phone = preferred.first.map(normalize) ?? "en"
        if !sameLanguage(phone, source) { return phone }
        return sameLanguage(source, "en") ? "zh-Hant" : "en"
    }

    /// 來源跟目標是不是同一種語言（中文的簡繁也算同一種，不翻）。
    public static func sameLanguage(_ a: String, _ b: String) -> Bool {
        func base(_ s: String) -> String { String(s.lowercased().split(separator: "-").first ?? "") }
        return base(a) == base(b)
    }

    // MARK: 要翻的文字

    public struct Item: Equatable, Sendable {
        public var id: String
        public var text: String
    }

    /// 把逐字稿、摘要、草稿攤平成一串（id, 原文）。空字串不送。
    public static func items(transcript: Transcript, summary: Summary?, draft: Summary?) -> [Item] {
        var out: [Item] = []
        for (i, s) in transcript.segments.enumerated() { out.append(Item(id: "seg.\(i)", text: s.text)) }
        if let summary { out += contentItems(summary.content, prefix: "sum") }
        if let draft { out += contentItems(draft.content, prefix: "draft") }
        return out.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    static func contentItems(_ c: Summary.Content, prefix p: String) -> [Item] {
        var out = [Item(id: "\(p).title", text: c.title), Item(id: "\(p).overview", text: c.overview)]
        for (i, sec) in c.sections.enumerated() {
            out.append(Item(id: "\(p).s.\(i).h", text: sec.heading))
            for (j, pt) in sec.points.enumerated() { out.append(Item(id: "\(p).s.\(i).p.\(j)", text: pt)) }
        }
        for (i, x) in c.todos.enumerated() { out.append(Item(id: "\(p).todo.\(i)", text: x)) }
        for (i, x) in c.decisions.enumerated() { out.append(Item(id: "\(p).dec.\(i)", text: x)) }
        return out
    }

    // MARK: 組回去

    /// 用譯文（id → 譯文）組回同樣的結構；缺的（翻譯失敗、空字串）留原文。
    public static func assemble(transcript: Transcript, summary: Summary?, draft: Summary?, target: String,
                                translated t: [String: String], createdAt: Date = Date()) -> TranslatedNotes {
        TranslatedNotes(
            source: transcript.locale, target: target, createdAt: createdAt,
            transcriptCreatedAt: transcript.createdAt,
            summaryCreatedAt: summary?.createdAt, draftCreatedAt: draft?.createdAt,
            segments: transcript.segments.enumerated().map { t["seg.\($0.offset)"] ?? $0.element.text },
            summary: summary.map { content($0.content, prefix: "sum", t) },
            draft: draft.map { content($0.content, prefix: "draft", t) })
    }

    static func content(_ c: Summary.Content, prefix p: String, _ t: [String: String]) -> Summary.Content {
        Summary.Content(
            title: t["\(p).title"] ?? c.title,
            overview: t["\(p).overview"] ?? c.overview,
            sections: c.sections.enumerated().map { i, sec in
                Summary.Section(heading: t["\(p).s.\(i).h"] ?? sec.heading,
                                points: sec.points.enumerated().map { j, pt in t["\(p).s.\(i).p.\(j)"] ?? pt })
            },
            todos: c.todos.enumerated().map { t["\(p).todo.\($0.offset)"] ?? $0.element },
            decisions: c.decisions.enumerated().map { t["\(p).dec.\($0.offset)"] ?? $0.element })
    }

    /// 逐字稿重轉、摘要或草稿重新產生（或翻譯之後才產生）就算過期。
    public func isStale(transcript: Transcript, summary: Summary?, draft: Summary?) -> Bool {
        transcriptCreatedAt != transcript.createdAt || summaryCreatedAt != summary?.createdAt
            || draftCreatedAt != draft?.createdAt || segments.count != transcript.segments.count
    }

    // MARK: 分享

    /// 譯文 Markdown：摘要、草稿、逐字稿（每句前面加時間）。
    public func markdown(transcript: Transcript) -> String {
        var s = ""
        for (name, c) in [("摘要", summary), ("草稿", draft)] {
            guard let c else { continue }
            s += "# \(c.title)（\(name)）\n\n\(c.overview)\n"
            for sec in c.sections { s += "\n## \(sec.heading)\n" + sec.points.map { "- \($0)\n" }.joined() }
            if !c.decisions.isEmpty { s += "\n## 決議\n" + c.decisions.map { "- \($0)\n" }.joined() }
            if !c.todos.isEmpty { s += "\n## 待辦\n" + c.todos.map { "- [ ] \($0)\n" }.joined() }
            s += "\n"
        }
        s += "# 逐字稿（\(source) → \(target)）\n\n"
        for (seg, text) in zip(transcript.segments, segments) { s += "[\(Transcript.timestamp(seg.start))] \(text)\n" }
        return s
    }

    // MARK: 檔案

    /// `S12.baf` → `S12.translation.json`。
    public static func url(forRecording baf: URL) -> URL {
        baf.deletingPathExtension().appendingPathExtension("translation.json")
    }

    public func write(to url: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        try e.encode(self).write(to: url, options: .atomic)
    }

    public static func read(from url: URL) throws -> TranslatedNotes {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(TranslatedNotes.self, from: Data(contentsOf: url))
    }
}
