import Foundation
@testable import NotesKit
import XCTest

/// 不呼叫模型的部分：草稿設定、純文字格式與解析、檔名（ADR 0018）。
final class AppleSummarizerTests: XCTestCase {
    func testDraftURLSitsNextToClaudeSummary() {
        let baf = URL(fileURLWithPath: "/tmp/rec/S12.baf")
        XCTAssertEqual(Summary.url(forRecording: baf).lastPathComponent, "S12.summary.json")
        XCTAssertEqual(Summary.draftURL(forRecording: baf).lastPathComponent, "S12.summary-apple.json")
    }

    #if canImport(FoundationModels)
    func testDraftPreset() throws {
        guard #available(macOS 26.4, iOS 26.4, *) else { throw XCTSkip("需要 26.4") }
        let s = AppleSummarizer.draft()
        XCTAssertTrue(s.permissiveGuardrails)
        XCTAssertEqual(s.maxChunkTokens, 800)
        XCTAssertEqual(s.maxPoints, 8)
        XCTAssertFalse(s.includeActionItems)
    }

    func testTextFormatWithoutActionItems() throws {
        guard #available(macOS 26.4, iOS 26.4, *) else { throw XCTSkip("需要 26.4") }
        let draft = AppleSummarizer.chunkTextFormat(maxPoints: 8, actionItems: false)
        XCTAssertTrue(draft.contains("2 到 8 點"))
        XCTAssertFalse(draft.contains("決議"))
        XCTAssertFalse(draft.contains("待辦"))
        let full = AppleSummarizer.chunkTextFormat(maxPoints: 5)
        XCTAssertTrue(full.contains("決議"))
        XCTAssertTrue(full.contains("待辦"))
    }

    func testParseChunk() throws {
        guard #available(macOS 26.4, iOS 26.4, *) else { throw XCTSkip("需要 26.4") }
        let p = AppleSummarizer.parseChunk("""
        **小標：** 情緒勒索的三個元素
        重點：
        - 壓力、恐懼與罪惡感
        - - 例子：媽媽說「你不聽話我就不管你」
        * （重點）
        決議：
        - 無
        """)
        XCTAssertEqual(p.heading, "情緒勒索的三個元素")
        XCTAssertEqual(p.points, ["壓力、恐懼與罪惡感", "例子：媽媽說「你不聽話我就不管你」", "重點"])
        XCTAssertEqual(p.decisions, [])
        XCTAssertEqual(p.todos, [])
    }

    /// 2026-11-19 實測：模型照抄「- 第一個重點」，真正的重點寫在下一行；或用編號。
    func testParseChunkCopiedPlaceholders() throws {
        guard #available(macOS 26.4, iOS 26.4, *) else { throw XCTSkip("需要 26.4") }
        let p = AppleSummarizer.parseChunk("""
        小標：情緒勒索的三元素
        重點：
        - 第一個重點
        包含貶低、罪惡感與剝奪安全感。
        - 第二個重點
        貶低讓人被迫符合對方標準。
        3. 罪惡感讓人照對方要求做事。
        4、剝奪安全感讓對方控制生存環境。
        """)
        XCTAssertEqual(p.points, ["包含貶低、罪惡感與剝奪安全感。", "貶低讓人被迫符合對方標準。",
                                  "罪惡感讓人照對方要求做事。", "剝奪安全感讓對方控制生存環境。"])
    }
    #endif
}
