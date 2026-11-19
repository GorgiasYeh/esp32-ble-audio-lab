// 用 Apple 裝置上的模型（Foundation Models）產生摘要：免費、離線、逐字稿不離開裝置。
// 研究見 docs/research/stt-summary-apis.md §2.1。
//
// 限制：上下文很小（iOS 26 約 4,096 tokens，macOS 27 實測 8,192），提示詞、逐字稿、回應共用。
// 長逐字稿一次放不下，所以分兩步：
//   1. 分段（map）：依標記與 token 預算切成幾段，每段各自整理成一個 Section（小標、重點、決議、待辦）。
//   2. 合併（reduce）：把各段的小標與重點交給模型，產生整份的標題與總結。
// `contextBudget` 可以設得比裝置實際上限小，用來在新系統上模擬 iOS 26 的 4K。
#if canImport(FoundationModels)
import Foundation
import FoundationModels

@available(iOS 26.4, macOS 26.4, *)
public struct AppleSummarizer: Sendable {
    public static let modelName = "apple-on-device"

    /// 這次要用的上下文上限（tokens）；nil = 用裝置的 `contextSize`。
    public var contextBudget: Int?
    /// 留給模型回應的 tokens。
    public var reservedForOutput: Int
    /// 用 `.permissiveContentTransformations` 安全過濾（Apple 給摘要、改寫這類「轉換既有文字」用的寬鬆設定）。
    /// 預設過濾會擋下談情緒勒索、威脅等話題的正常演講（2026-11-18 實測）。
    public var permissiveGuardrails: Bool
    /// 每段逐字稿最多幾個 tokens（nil = 預算放得下多少就放多少）。切小段讓每段各自整理，重點會比較多。
    public var maxChunkTokens: Int?
    /// 每段最多幾個重點（只有寬鬆模式的純文字格式用得到；結構化輸出固定 2–5 點）。
    public var maxPoints: Int
    /// 要不要產生決議／待辦。小模型常把建議、假設寫成決議（2026-11-18 評分最大扣分來源），App 草稿不產生（ADR 0018）。
    public var includeActionItems: Bool
    /// 每段開始時回報（第幾段、共幾段）。
    public var progress: (@Sendable (Int, Int) -> Void)?

    public init(contextBudget: Int? = nil, reservedForOutput: Int = 900, permissiveGuardrails: Bool = false,
                maxChunkTokens: Int? = nil, maxPoints: Int = 5, includeActionItems: Bool = true,
                progress: (@Sendable (Int, Int) -> Void)? = nil) {
        self.contextBudget = contextBudget
        self.reservedForOutput = reservedForOutput
        self.permissiveGuardrails = permissiveGuardrails
        self.maxChunkTokens = maxChunkTokens
        self.maxPoints = maxPoints
        self.includeActionItems = includeActionItems
        self.progress = progress
    }

    /// App 的草稿設定（ADR 0018）：實測最好的組合（寬鬆過濾＋純文字、切 800、8 點），不產生決議／待辦。
    public static func draft(progress: (@Sendable (Int, Int) -> Void)? = nil) -> AppleSummarizer {
        AppleSummarizer(permissiveGuardrails: true, maxChunkTokens: 800, maxPoints: 8,
                        includeActionItems: false, progress: progress)
    }

    // MARK: 可用性

    /// 不能用時回傳原因（給 CLI / 設定頁顯示）；能用回傳 nil。
    public static func unavailableReason() -> String? {
        switch SystemLanguageModel.default.availability {
        case .available: return nil
        case .unavailable(.deviceNotEligible): return "這台裝置不支援 Apple Intelligence"
        case .unavailable(.appleIntelligenceNotEnabled): return "Apple Intelligence 沒有打開"
        case .unavailable(.modelNotReady): return "模型還在下載或準備中"
        case .unavailable(let r): return "Apple 模型不能用：\(r)"
        }
    }

    // MARK: 產生內容的型別（guided generation）

    @Generable
    struct ChunkNotes {
        @Guide(description: "這一段的小標，15 字以內")
        var heading: String
        @Guide(description: "這一段的重點，每點一句話", .count(2 ... 5))
        var points: [String]
        @Guide(description: "明確講到「決定、確定、就這樣做」的事；沒有就空陣列")
        var decisions: [String]
        @Guide(description: "明確講到要去做的事（誰、做什麼）；沒有就空陣列")
        var todos: [String]
    }

    @Generable
    struct Overall {
        @Guide(description: "一句話的標題，20 字以內")
        var title: String
        @Guide(description: "2 到 3 句話，總結整段錄音在講什麼")
        var overview: String
    }

    static let instructions = """
    你負責整理錄音的逐字稿。
    - 逐字稿是語音辨識產生的，會有同音錯字、幾乎沒有標點。依上下文理解原意，寫正確的字。
    - 一律用繁體中文（台灣用語）。
    - 只根據逐字稿的內容；沒說的不要補，聽不清楚的地方就略過。
    """

    // MARK: 摘要

    public struct Stats: Sendable {
        public var budget: Int
        public var deviceContextSize: Int
        public var chunks: [Int] = []          // 每段送出的 tokens（含指示）
        public var promptTokens = 0
        public var outputTokens = 0
        public var elapsed: TimeInterval = 0
    }

    public func summarize(_ transcript: Transcript, markerFrames: [UInt32] = []) async throws -> (Summary, Stats) {
        let lines = transcript.plainText(markerFrames: markerFrames)
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard !transcript.segments.isEmpty, !lines.isEmpty else { throw SummarizerError.emptyTranscript }
        if let why = Self.unavailableReason() { throw SummarizerError.badResponse(why) }

        let model = permissiveGuardrails
            ? SystemLanguageModel(guardrails: .permissiveContentTransformations) : SystemLanguageModel.default
        let budget = min(contextBudget ?? model.contextSize, model.contextSize)
        var stats = Stats(budget: budget, deviceContextSize: model.contextSize)
        let began = Date()

        // 1. 分段
        let fixed = try await model.tokenCount(for: Instructions(Self.instructions))
            + (permissiveGuardrails ? model.tokenCount(for: Self.chunkTextFormat(maxPoints: maxPoints, actionItems: includeActionItems)) : model.tokenCount(for: ChunkNotes.generationSchema))
            + model.tokenCount(for: Self.chunkPrompt(""))
        let room = budget - fixed - reservedForOutput
        let perChunk = min(room, maxChunkTokens ?? room)
        guard perChunk > 200 else { throw SummarizerError.badResponse("上下文預算 \(budget) 太小，放不下逐字稿") }
        let chunks = try await Self.split(lines, maxTokens: perChunk, model: model)

        // 2. 每段整理
        var notes: [Part] = []
        for (i, chunk) in chunks.enumerated() {
            progress?(i + 1, chunks.count + 1)
            let prompt = Self.chunkPrompt(chunk)
            let n = try await chunkPart(prompt: prompt, model: model)
            notes.append(n)
            let inTok = try await model.tokenCount(for: prompt) + fixed - model.tokenCount(for: Self.chunkPrompt(""))
            stats.chunks.append(inTok)
            stats.promptTokens += inTok
            stats.outputTokens += try await model.tokenCount(for: Self.render(n))
        }

        // 3. 合併：標題與總結
        progress?(chunks.count + 1, chunks.count + 1)
        var outline = notes.enumerated().map { "第 \($0.offset + 1) 段：\($0.element.heading)\n" + $0.element.points.map { "- \($0)" }.joined(separator: "\n") }
            .joined(separator: "\n\n")
        let overallFixed = try await model.tokenCount(for: Instructions(Self.instructions))
            + (permissiveGuardrails ? model.tokenCount(for: Self.overallTextFormat) : model.tokenCount(for: Overall.generationSchema)) + 300
        if try await model.tokenCount(for: outline) > budget - overallFixed {
            // 大綱還是太長：只給小標。
            outline = notes.enumerated().map { "第 \($0.offset + 1) 段：\($0.element.heading)" }.joined(separator: "\n")
        }
        let overallPrompt = "下面是一段錄音各段的重點。請寫出整份的標題與總結。\n\n<outline>\n\(outline)\n</outline>"
        let overall = try await overallPart(prompt: overallPrompt, model: model)
        stats.promptTokens += try await model.tokenCount(for: overallPrompt) + overallFixed - 300
        stats.outputTokens += try await model.tokenCount(for: overall.title + overall.overview)
        stats.elapsed = Date().timeIntervalSince(began)

        let content = Summary.Content(
            title: overall.title, overview: overall.overview,
            sections: notes.map { Summary.Section(heading: $0.heading, points: $0.points) },
            todos: includeActionItems ? Self.dedup(notes.flatMap(\.todos)) : [],
            decisions: includeActionItems ? Self.dedup(notes.flatMap(\.decisions)) : [])
        let s = Summary(content: content, model: "\(Self.modelName) (budget \(budget)\(permissiveGuardrails ? ", permissive" : ""))",
                        transcriptCreatedAt: transcript.createdAt,
                        inputTokens: stats.promptTokens, outputTokens: stats.outputTokens)
        return (s, stats)
    }

    // MARK: 內部

    /// 一段整理的結果（結構化輸出與純文字兩條路共用）。
    struct Part { var heading: String; var points: [String]; var decisions: [String]; var todos: [String] }

    // 寬鬆過濾（permissiveContentTransformations）只在回傳純文字（String）時有效；
    // 用 @Generable 時仍套用一般過濾（2026-11-18 實測）。所以寬鬆模式改用純文字＋固定格式，再自己解析。
    static func chunkTextFormat(maxPoints: Int, actionItems: Bool = true) -> String {
        // 格式說明不用「（…）」佔位：模型會把括號整串照抄到每一點前面（2026-11-19 實測）。
        let head = """
        請完全照下面的格式回答，不要加其他文字：
        小標：這一段的小標
        重點：
        - 第一個重點
        - 第二個重點
        規則：小標 15 字以內；重點 2 到 \(maxPoints) 點，每點一句話、40 字以內，用自己的話濃縮，不要照抄逐字稿；例子、比喻、結論都要寫到。
        """
        guard actionItems else { return head }
        return head + """

        決議：
        - （明確講到「決定、確定、就這樣做」的事；沒有就寫「- 無」）
        待辦：
        - （明確講到要去做的事；沒有就寫「- 無」）
        """
    }

    static let overallTextFormat = """
    請完全照下面的格式回答，不要加其他文字：
    標題：（一句話，20 字以內）
    總結：（2 到 3 句話）
    """

    func chunkPart(prompt: String, model: SystemLanguageModel) async throws -> Part {
        if !permissiveGuardrails {
            let n = try await Self.generate(ChunkNotes.self, prompt: prompt, model: model)
            return Part(heading: n.heading, points: n.points, decisions: n.decisions, todos: n.todos)
        }
        return Self.parseChunk(try await Self.generateText(prompt + "\n\n" + Self.chunkTextFormat(maxPoints: maxPoints, actionItems: includeActionItems), model: model))
    }

    func overallPart(prompt: String, model: SystemLanguageModel) async throws -> (title: String, overview: String) {
        if !permissiveGuardrails {
            let o = try await Self.generate(Overall.self, prompt: prompt, model: model)
            return (o.title, o.overview)
        }
        let text = try await Self.generateText(prompt + "\n\n" + Self.overallTextFormat, model: model)
        var title = "", overview = ""
        for line in text.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if let v = Self.value(line, "標題") { title = v } else if let v = Self.value(line, "總結") { overview = v }
            else if !overview.isEmpty { overview += line }
        }
        return (title, overview)
    }

    /// 「小標：xxx」→ "xxx"（全形、半形冒號都接受）。
    static func value(_ line: String, _ key: String) -> String? {
        for c in ["：", ":"] where line.hasPrefix(key + c) {
            return String(line.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    static func parseChunk(_ text: String) -> Part {
        var p = Part(heading: "", points: [], decisions: [], todos: [])
        var field = ""
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "**", with: "")
            if let v = value(line, "小標") { p.heading = v; field = ""; continue }
            for k in ["重點", "決議", "待辦"] { if let v = value(line, k) { field = k; if !v.isEmpty { add(v) } } }
            if ["重點", "決議", "待辦"].contains(where: { value(line, $0) != nil }) { continue }
            if let r = line.range(of: #"^(?:[-•*]|\d+[.、)）])\s*"#, options: .regularExpression) {
                add(String(line[r.upperBound...]))
            } else if field == "重點", !line.isEmpty {
                // 模型有時把重點寫在項目符號的下一行（前一行是照抄的「- 第一個重點」）。
                add(line)
            }
        }
        func add(_ v: String) {
            // 模型有時寫成「- - 無」：把開頭重複的項目符號都拿掉。
            var v = v.trimmingCharacters(in: .whitespaces)
            while let f = v.first, "-•* ".contains(f) { v.removeFirst() }
            // 模型常照抄格式說明的括號：「（重點）」→「重點」；「（3）重點」→「重點」。
            if let r = v.range(of: #"^（\d+）\s*"#, options: .regularExpression) { v.removeSubrange(r) }
            if v.hasPrefix("（"), v.hasSuffix("）") { v = String(v.dropFirst().dropLast()) }
            guard !v.isEmpty, v != "無", v != "（無）" else { return }
            // 照抄格式說明的佔位文字：「第一個重點」「第 2 點」。
            if v.range(of: #"^第\s*[一二三四五六七八九十\d]+\s*個?(重點|點)$"#, options: .regularExpression) != nil { return }
            switch field { case "重點": p.points.append(v); case "決議": p.decisions.append(v); case "待辦": p.todos.append(v); default: break }
        }
        return p
    }

    static func generateText(_ prompt: String, model: SystemLanguageModel) async throws -> String {
        let session = LanguageModelSession(model: model, instructions: Instructions(instructions))
        do {
            let text = try await session.respond(to: prompt).content
            // 除錯：NOTES_DEBUG=1 印出模型原始回應（解析不到重點時看格式哪裡不一樣）。
            if ProcessInfo.processInfo.environment["NOTES_DEBUG"] != nil { print("----- 原始回應 -----\n\(text)\n--------------------") }
            return text
        } catch let e as LanguageModelSession.GenerationError {
            throw map(e)
        }
    }

    static func map(_ e: LanguageModelSession.GenerationError) -> SummarizerError {
        switch e {
        case .exceededContextWindowSize: return .badResponse("超過上下文上限（分段估算不夠保守）")
        case .guardrailViolation, .refusal: return .refusal(category: "apple-guardrail")
        case .unsupportedLanguageOrLocale: return .badResponse("Apple 模型不支援這個語言")
        default: return .badResponse("Apple 模型錯誤：\(e)")
        }
    }

    static func chunkPrompt(_ chunk: String) -> String {
        """
        請整理下面這段逐字稿。每行開頭的 [mm:ss] 是說話的時間；「[標記 n @ mm:ss]」是錄音的人按下的標記。

        <transcript>
        \(chunk)
        </transcript>
        """
    }

    /// 每段一個新的 session：上下文不會累積，每次都從空的開始。
    static func generate<T: Generable>(_ type: T.Type, prompt: String, model: SystemLanguageModel) async throws -> T {
        let session = LanguageModelSession(model: model, instructions: Instructions(instructions))
        do {
            return try await session.respond(to: prompt, generating: type).content
        } catch let e as LanguageModelSession.GenerationError {
            throw map(e)
        }
    }

    /// 依行切段：遇到標記一定換段；每段不超過 maxTokens。單行太長就再依字數切。
    static func split(_ lines: [String], maxTokens: Int, model: SystemLanguageModel) async throws -> [String] {
        var chunks: [String] = []
        var cur: [String] = []
        var curTok = 0
        func flush() { if !cur.isEmpty { chunks.append(cur.joined(separator: "\n")) }; cur = []; curTok = 0 }

        for line in lines {
            let isMarker = line.hasPrefix("[標記")
            if isMarker, cur.contains(where: { !$0.hasPrefix("[標記") }) { flush() }
            var pieces = [line]
            var tok = try await model.tokenCount(for: line) + 1
            if tok > maxTokens {
                // 一句就超過：依比例切成幾塊。
                let n = Int((Double(tok) / Double(maxTokens)).rounded(.up)) + 1
                let size = line.count / n + 1
                pieces = stride(from: 0, to: line.count, by: size).map {
                    let a = line.index(line.startIndex, offsetBy: $0)
                    let b = line.index(a, offsetBy: min(size, line.distance(from: a, to: line.endIndex)))
                    return String(line[a ..< b])
                }
                tok = 0
            }
            for p in pieces {
                let t = pieces.count == 1 ? tok : try await model.tokenCount(for: p) + 1
                if curTok + t > maxTokens { flush() }
                cur.append(p)
                curTok += t
            }
        }
        flush()
        return chunks
    }

    static func render(_ n: Part) -> String {
        ([n.heading] + n.points + n.decisions + n.todos).joined(separator: "\n")
    }

    /// 去重複，並拿掉「沒有明確的決定」這類填空用的句子（小模型常常不肯回空陣列）。
    static func dedup(_ xs: [String]) -> [String] {
        var seen = Set<String>()
        return xs.filter { !$0.hasPrefix("沒有") && !$0.hasPrefix("無") && seen.insert($0).inserted }
    }
}
#endif
