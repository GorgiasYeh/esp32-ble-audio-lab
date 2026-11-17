import Foundation
@testable import NotesKit
import XCTest

/// 假的網路層：記下送出的 request，回固定的回應。不連網、不花錢。
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var lastRequest: URLRequest?
    nonisolated(unsafe) static var lastBody: Data?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        // URLSession 會把 httpBody 改成 stream，要自己讀出來。
        if let s = request.httpBodyStream {
            s.open()
            var d = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while s.hasBytesAvailable { let n = s.read(&buf, maxLength: buf.count); if n <= 0 { break }; d.append(buf, count: n) }
            s.close()
            Self.lastBody = d
        } else {
            Self.lastBody = request.httpBody
        }
        let r = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class SummarizerTests: XCTestCase {
    private let transcript = Transcript(
        locale: "zh-TW", engine: "test", createdAt: Date(timeIntervalSince1970: 1_800_000_000),
        audioDuration: 60, elapsed: 1,
        segments: [.init(start: 1, end: 5, text: "今天先決定外殼用 PETG"),
                   .init(start: 20, end: 25, text: "我下週去買磁吸環貼片")])

    private func summarizer() -> Summarizer {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [StubProtocol.self]
        return Summarizer(apiKey: "test-key", session: URLSession(configuration: c))
    }

    private let content = Summary.Content(
        title: "外殼材料", overview: "討論外殼材料與採購。",
        sections: [.init(heading: "材料", points: ["改用 PETG"])],
        todos: ["下週買磁吸環貼片"], decisions: ["外殼用 PETG"])

    /// 模擬 API 成功回應：前面放一個 thinking 區塊，確認只會讀 text。
    private func okBody(stop: String = "end_turn", model: String = "claude-sonnet-5-5") throws -> Data {
        let json = String(decoding: try JSONEncoder().encode(content), as: UTF8.self)
        let obj: [String: Any] = [
            "id": "msg_1", "type": "message", "role": "assistant", "model": model,
            "content": [["type": "thinking", "thinking": "", "signature": "x"], ["type": "text", "text": json]],
            "stop_reason": stop, "usage": ["input_tokens": 1234, "output_tokens": 210],
        ]
        return try JSONSerialization.data(withJSONObject: obj)
    }

    override func setUp() {
        StubProtocol.status = 200
        StubProtocol.body = Data()
        StubProtocol.lastRequest = nil
        StubProtocol.lastBody = nil
    }

    func testRequestShape() async throws {
        StubProtocol.body = try okBody()
        _ = try await summarizer().summarize(transcript, markerFrames: [500])

        let r = try XCTUnwrap(StubProtocol.lastRequest)
        XCTAssertEqual(r.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(r.httpMethod, "POST")
        XCTAssertEqual(r.value(forHTTPHeaderField: "x-api-key"), "test-key")
        XCTAssertEqual(r.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertEqual(r.value(forHTTPHeaderField: "anthropic-beta"), "server-side-fallback-2026-07-01")

        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubProtocol.lastBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "claude-sonnet-5-5")
        XCTAssertEqual(body["fallbacks"] as? String, "default")
        XCTAssertNil(body["thinking"], "Sonnet 5.5 不能送 disabled；不送 = adaptive")
        XCTAssertNil(body["temperature"], "API 版本 2026-10-21 不接受 temperature")
        let oc = try XCTUnwrap(body["output_config"] as? [String: Any])
        XCTAssertEqual(oc["effort"] as? String, "medium")
        let format = try XCTUnwrap(oc["format"] as? [String: Any])
        XCTAssertEqual(format["type"] as? String, "json_schema")
        let schema = try XCTUnwrap(format["schema"] as? [String: Any])
        XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
        XCTAssertEqual(Set(schema["required"] as? [String] ?? []), ["title", "overview", "sections", "decisions", "todos"])

        // 使用者訊息裡有逐字稿（含時間）和標記（frame 500 = 10 秒）。
        let msgs = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let text = try XCTUnwrap(msgs.first?["content"] as? String)
        XCTAssertTrue(text.contains("[00:01] 今天先決定外殼用 PETG"))
        XCTAssertTrue(text.contains("[標記 1 @ 00:10]"))
    }

    func testSchemaMatchesContentType() throws {
        // schema 的欄位要跟 Summary.Content 的 Codable 欄位一致，不然解析會失敗。
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(content)) as? [String: Any])
        let props = try XCTUnwrap(Summarizer.schema["properties"] as? [String: Any])
        XCTAssertEqual(Set(encoded.keys), Set(props.keys))
    }

    func testParsesSummary() async throws {
        StubProtocol.body = try okBody(model: "claude-sonnet-5")
        let s = try await summarizer().summarize(transcript)
        XCTAssertEqual(s.content, content)
        XCTAssertEqual(s.model, "claude-sonnet-5", "記下實際回答的模型（備援時會不同）")
        XCTAssertEqual(s.inputTokens, 1234)
        XCTAssertEqual(s.outputTokens, 210)
        XCTAssertEqual(s.transcriptCreatedAt, transcript.createdAt)
        XCTAssertTrue(s.markdown.contains("- [ ] 下週買磁吸環貼片"))
    }

    func testRefusal() async throws {
        let obj: [String: Any] = ["model": "claude-sonnet-5-5", "content": [], "stop_reason": "refusal",
                                  "stop_details": ["type": "refusal", "category": "general_harms"],
                                  "usage": ["input_tokens": 10, "output_tokens": 0]]
        StubProtocol.body = try JSONSerialization.data(withJSONObject: obj)
        do { _ = try await summarizer().summarize(transcript); XCTFail() } catch {
            XCTAssertEqual(error as? SummarizerError, .refusal(category: "general_harms"))
        }
    }

    func testTruncated() async throws {
        StubProtocol.body = try okBody(stop: "max_tokens")
        do { _ = try await summarizer().summarize(transcript); XCTFail() } catch {
            XCTAssertEqual(error as? SummarizerError, .truncated)
        }
    }

    func testHTTPError() async throws {
        StubProtocol.status = 401
        StubProtocol.body = Data(#"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#.utf8)
        do { _ = try await summarizer().summarize(transcript); XCTFail() } catch {
            XCTAssertEqual(error as? SummarizerError, .http(status: 401, message: "authentication_error: invalid x-api-key"))
        }
    }

    func testVerifyKey() async throws {
        StubProtocol.body = Data(#"{"data":[],"has_more":true}"#.utf8)
        try await summarizer().verifyKey()
        let r = try XCTUnwrap(StubProtocol.lastRequest)
        XCTAssertEqual(r.url?.absoluteString, "https://api.anthropic.com/v1/models?limit=1")
        XCTAssertEqual(r.httpMethod, "GET")
        XCTAssertEqual(r.value(forHTTPHeaderField: "x-api-key"), "test-key")

        StubProtocol.status = 401
        StubProtocol.body = Data(#"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#.utf8)
        do { try await summarizer().verifyKey(); XCTFail() } catch {
            XCTAssertEqual(error as? SummarizerError, .http(status: 401, message: "authentication_error: invalid x-api-key"))
        }
    }

    func testNoRequestWithoutKeyOrText() {
        XCTAssertThrowsError(try Summarizer(apiKey: "").makeRequest(transcript: transcript)) {
            XCTAssertEqual($0 as? SummarizerError, .missingAPIKey)
        }
        var empty = transcript
        empty.segments = []
        XCTAssertThrowsError(try summarizer().makeRequest(transcript: empty)) {
            XCTAssertEqual($0 as? SummarizerError, .emptyTranscript)
        }
    }

    func testSummaryFileRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let s = Summary(content: content, model: "m", createdAt: Date(timeIntervalSince1970: 1_800_000_100),
                        transcriptCreatedAt: transcript.createdAt, inputTokens: 1, outputTokens: 2)
        try s.write(to: url)
        XCTAssertEqual(try Summary.read(from: url), s)
        XCTAssertEqual(Summary.url(forRecording: URL(fileURLWithPath: "/r/S1.baf")).lastPathComponent, "S1.summary.json")
    }
}
