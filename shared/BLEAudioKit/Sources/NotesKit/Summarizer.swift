// 用 Claude 把逐字稿整理成摘要（ADR 0016）。
// Swift 沒有官方 Anthropic SDK，所以直接用 URLSession 打 REST：POST /v1/messages。
// - structured outputs（output_config.format = json_schema）：回應一定是符合 schema 的 JSON。
// - fallbacks: "default"（beta server-side-fallback-2026-07-01）：被安全分類器拒絕時，伺服器自動換模型重跑。
import Foundation

public enum SummarizerError: Error, LocalizedError, Equatable {
    case missingAPIKey
    case emptyTranscript
    /// HTTP 不是 2xx；message 是 API 回的錯誤說明。
    case http(status: Int, message: String)
    /// 安全分類器拒絕（備援模型也拒絕）。category 例如 cyber、bio。
    case refusal(category: String?)
    /// 輸出超過 max_tokens，JSON 不完整。
    case truncated
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "沒有設定 Claude API key"
        case .emptyTranscript: return "逐字稿是空的，沒有東西可以摘要"
        case .http(let s, let m): return "Claude API 錯誤（HTTP \(s)）：\(m)"
        case .refusal("apple-guardrail"): return "Apple 模型的安全過濾拒絕產生摘要（可試 permissive 過濾）"
        case .refusal(let c): return "Claude 拒絕產生摘要" + (c.map { "（\($0)）" } ?? "")
        case .truncated: return "摘要太長被截斷（max_tokens）"
        case .badResponse(let m): return "Claude 回應格式不對：\(m)"
        }
    }
}

public struct Summarizer: Sendable {
    public static let defaultModel = "claude-sonnet-5-5"
    public static let apiVersion = "2026-10-21"
    public static let fallbackBeta = "server-side-fallback-2026-07-01"

    public var apiKey: String
    public var model: String
    /// 低 / 中 / 高。摘要不需要深度推理，用 medium。
    public var effort: String
    public var endpoint: URL
    public var session: URLSession

    public init(apiKey: String, model: String = defaultModel, effort: String = "medium",
                endpoint: URL = URL(string: "https://api.anthropic.com/v1/messages")!,
                session: URLSession = .shared) {
        self.apiKey = apiKey
        self.model = model
        self.effort = effort
        self.endpoint = endpoint
        self.session = session
    }

    // MARK: 提示詞

    static let system = """
    你負責把錄音的逐字稿整理成摘要。
    - 逐字稿是裝置上的語音辨識產生的：會有同音錯字、外文拼錯、幾乎沒有標點。依上下文理解原意，摘要裡寫正確的字，不要照抄錯字。
    - 一律用繁體中文（台灣用語）。
    - 只根據逐字稿的內容；逐字稿沒說的不要補。聽不清楚、無法判斷的地方就略過，不要猜。
    """

    static func userPrompt(transcript: String) -> String {
        """
        請整理下面這份逐字稿。每行開頭的 [mm:ss] 是說話的時間。

        欄位說明：
        - title：一句話的標題，20 字以內。
        - overview：2–3 句總結整段在講什麼。
        - sections：依話題分段，每段一個小標（heading）和 2–5 個重點（points）。
          逐字稿裡的「[標記 n @ mm:ss]」是錄音的人按下的標記，代表換話題：標記前後要分成不同段，小標可以寫出標記編號。
          沒有標記時自己依話題分，最多 5 段。
        - decisions：明確講到「決定、確定、就這樣做」的事；沒有就空陣列。
        - todos：明確講到要去做的事（誰、做什麼）；沒有就空陣列。不要把一般的想法當成待辦。

        <transcript>
        \(transcript)
        </transcript>
        """
    }

    /// structured outputs 的 schema：每個物件都要 additionalProperties: false 和 required。
    static var schema: [String: Any] {
        let strings: [String: Any] = ["type": "array", "items": ["type": "string"]]
        let section: [String: Any] = [
            "type": "object",
            "properties": ["heading": ["type": "string"], "points": strings],
            "required": ["heading", "points"],
            "additionalProperties": false,
        ]
        return [
            "type": "object",
            "properties": [
                "title": ["type": "string"],
                "overview": ["type": "string"],
                "sections": ["type": "array", "items": section],
                "decisions": strings,
                "todos": strings,
            ],
            "required": ["title", "overview", "sections", "decisions", "todos"],
            "additionalProperties": false,
        ]
    }

    // MARK: 請求

    public func makeRequest(transcript: Transcript, markerFrames: [UInt32] = []) throws -> URLRequest {
        guard !apiKey.isEmpty else { throw SummarizerError.missingAPIKey }
        guard !transcript.segments.isEmpty else { throw SummarizerError.emptyTranscript }
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 16000,
            "system": Self.system,
            "messages": [["role": "user", "content": Self.userPrompt(transcript: transcript.plainText(markerFrames: markerFrames))]],
            "output_config": [
                "effort": effort,
                "format": ["type": "json_schema", "schema": Self.schema],
            ],
            "fallbacks": "default",
        ]
        var r = URLRequest(url: endpoint)
        r.httpMethod = "POST"
        r.timeoutInterval = 300
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        r.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        r.setValue(Self.fallbackBeta, forHTTPHeaderField: "anthropic-beta")
        r.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return r
    }

    public func summarize(_ transcript: Transcript, markerFrames: [UInt32] = []) async throws -> Summary {
        let request = try makeRequest(transcript: transcript, markerFrames: markerFrames)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return try Self.parse(data: data, status: status, transcriptCreatedAt: transcript.createdAt)
    }

    /// 確認金鑰可用（設定頁的「測試連線」）：GET /v1/models?limit=1，不產生內容、不花錢。
    public func verifyKey() async throws {
        guard !apiKey.isEmpty else { throw SummarizerError.missingAPIKey }
        var url = endpoint.deletingLastPathComponent().appendingPathComponent("models")
        url.append(queryItems: [URLQueryItem(name: "limit", value: "1")])
        var r = URLRequest(url: url)
        r.timeoutInterval = 30
        r.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        r.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        let (data, response) = try await session.data(for: r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200 ..< 300).contains(status) else { throw Self.httpError(data: data, status: status) }
    }

    // MARK: 回應

    static func httpError(data: Data, status: Int) -> SummarizerError {
        let msg = (try? JSONDecoder().decode(APIError.self, from: data)).map { "\($0.error.type): \($0.error.message)" }
            ?? String(decoding: data.prefix(300), as: UTF8.self)
        return .http(status: status, message: msg)
    }

    private struct APIResponse: Decodable {
        struct Block: Decodable { let type: String; let text: String? }
        struct Usage: Decodable { let input_tokens: Int; let output_tokens: Int }
        struct StopDetails: Decodable { let category: String? }
        let model: String
        let content: [Block]
        let stop_reason: String?
        let stop_details: StopDetails?
        let usage: Usage
    }

    private struct APIError: Decodable {
        struct E: Decodable { let type: String; let message: String }
        let error: E
    }

    static func parse(data: Data, status: Int, transcriptCreatedAt: Date) throws -> Summary {
        guard (200 ..< 300).contains(status) else { throw httpError(data: data, status: status) }
        let r: APIResponse
        do { r = try JSONDecoder().decode(APIResponse.self, from: data) } catch {
            throw SummarizerError.badResponse("無法解析回應：\(error)")
        }
        // 先看 stop_reason 再讀 content。
        switch r.stop_reason {
        case "refusal": throw SummarizerError.refusal(category: r.stop_details?.category)
        case "max_tokens": throw SummarizerError.truncated
        default: break
        }
        // 回應可能先有 thinking、fallback 等區塊；只取 text。
        let text = r.content.filter { $0.type == "text" }.compactMap(\.text).joined()
        let content: Summary.Content
        do { content = try JSONDecoder().decode(Summary.Content.self, from: Data(text.utf8)) } catch {
            throw SummarizerError.badResponse("摘要 JSON 不符合格式：\(error)")
        }
        return Summary(content: content, model: r.model, transcriptCreatedAt: transcriptCreatedAt,
                       inputTokens: r.usage.input_tokens, outputTokens: r.usage.output_tokens)
    }
}
