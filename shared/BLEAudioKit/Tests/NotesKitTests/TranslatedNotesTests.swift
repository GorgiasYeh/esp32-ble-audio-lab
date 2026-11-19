import Foundation
@testable import NotesKit
import XCTest

/// 翻譯檔的純邏輯：要翻哪些字、組回去、過期判斷、檔名（ADR 0019）。不呼叫 Translation framework。
final class TranslatedNotesTests: XCTestCase {
    let t = Transcript(locale: "zh-TW", engine: "test", createdAt: Date(timeIntervalSince1970: 100), audioDuration: 10,
                       elapsed: 1, segments: [.init(start: 0, end: 2, text: "你好"), .init(start: 2, end: 4, text: " "),
                                              .init(start: 4, end: 6, text: "再見")])
    var summary: Summary {
        Summary(content: .init(title: "標題", overview: "總結",
                               sections: [.init(heading: "小標", points: ["重點一", "重點二"])],
                               todos: ["待辦"], decisions: []),
                model: "m", createdAt: Date(timeIntervalSince1970: 200), transcriptCreatedAt: t.createdAt,
                inputTokens: 0, outputTokens: 0)
    }

    func testItemsSkipBlankAndPrefixSummaryAndDraft() {
        let ids = TranslatedNotes.items(transcript: t, summary: summary, draft: summary).map(\.id)
        XCTAssertEqual(ids.filter { $0.hasPrefix("seg.") }, ["seg.0", "seg.2"])
        XCTAssertTrue(ids.contains("sum.s.0.p.1"))
        XCTAssertTrue(ids.contains("draft.todo.0"))
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testAssembleKeepsOriginalWhenMissing() {
        let n = TranslatedNotes.assemble(transcript: t, summary: summary, draft: nil, target: "en",
                                         translated: ["seg.0": "Hello", "sum.title": "Title", "sum.s.0.p.0": "Point one"])
        XCTAssertEqual(n.source, "zh-TW")
        XCTAssertEqual(n.segments, ["Hello", " ", "再見"])
        XCTAssertEqual(n.summary?.title, "Title")
        XCTAssertEqual(n.summary?.overview, "總結")
        XCTAssertEqual(n.summary?.sections.first?.points, ["Point one", "重點二"])
        XCTAssertNil(n.draft)
        XCTAssertFalse(n.isStale(transcript: t, summary: summary, draft: nil))
    }

    func testStaleWhenSummaryOrDraftAppearsLater() {
        let n = TranslatedNotes.assemble(transcript: t, summary: nil, draft: nil, target: "en", translated: [:])
        XCTAssertFalse(n.isStale(transcript: t, summary: nil, draft: nil))
        XCTAssertTrue(n.isStale(transcript: t, summary: summary, draft: nil))
        var t2 = t
        t2.createdAt = Date(timeIntervalSince1970: 999)
        XCTAssertTrue(n.isStale(transcript: t2, summary: nil, draft: nil))
    }

    func testDefaultTargetAndSameLanguage() {
        // 手機是繁中：中文錄音 → 英文、英文錄音 → 繁中
        XCTAssertEqual(TranslatedNotes.defaultTarget(forSource: "zh-TW", preferred: ["zh-Hant-TW"]), "en")
        XCTAssertEqual(TranslatedNotes.defaultTarget(forSource: "en-US", preferred: ["zh-Hant-TW"]), "zh-Hant")
        // 手機是日文：中文錄音 → 日文；手機是英文、英文錄音 → 繁中
        XCTAssertEqual(TranslatedNotes.defaultTarget(forSource: "zh-TW", preferred: ["ja-JP"]), "ja")
        XCTAssertEqual(TranslatedNotes.defaultTarget(forSource: "en-US", preferred: ["en-US"]), "zh-Hant")
        XCTAssertEqual(TranslatedNotes.normalize("zh-Hans-CN"), "zh-Hans")
        XCTAssertEqual(TranslatedNotes.normalize("zh-HK"), "zh-Hant")
        XCTAssertEqual(TranslatedNotes.choices(source: "zh-TW", preferred: ["zh-Hant-TW"]), ["en", "ja", "ko"])
        XCTAssertEqual(TranslatedNotes.choices(source: "zh-TW", preferred: ["fr-FR"]), ["fr", "en", "ja", "ko"])
        XCTAssertTrue(TranslatedNotes.sameLanguage("zh-TW", "zh-Hant"))
        XCTAssertFalse(TranslatedNotes.sameLanguage("zh-TW", "en"))
    }

    func testFileRoundTrip() throws {
        let baf = URL(fileURLWithPath: "/tmp/rec/S12.baf")
        XCTAssertEqual(TranslatedNotes.url(forRecording: baf).lastPathComponent, "S12.translation.json")
        let n = TranslatedNotes.assemble(transcript: t, summary: summary, draft: nil, target: "en",
                                         translated: ["seg.0": "Hello"], createdAt: Date(timeIntervalSince1970: 300))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tn-\(UUID()).translation.json")
        try n.write(to: url)
        XCTAssertEqual(try TranslatedNotes.read(from: url), n)
    }
}
