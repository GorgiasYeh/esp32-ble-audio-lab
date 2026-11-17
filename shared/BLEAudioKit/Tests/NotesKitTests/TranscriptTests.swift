import Foundation
@testable import NotesKit
import XCTest

final class TranscriptTests: XCTestCase {
    private func sample() -> Transcript {
        Transcript(locale: "zh-TW", engine: "test", createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                   audioDuration: 75, elapsed: 3.5,
                   segments: [.init(start: 0.5, end: 4, text: "大家好"),
                              .init(start: 10, end: 14, text: "今天討論外殼"),
                              .init(start: 70, end: 74, text: "下次再試印")])
    }

    func testRoundTripJSON() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let t = sample()
        try t.write(to: url)
        XCTAssertEqual(try Transcript.read(from: url), t)
        // 中文不轉成 \u 跳脫，人可以直接讀。
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("今天討論外殼"))
    }

    func testFileNameNextToRecording() {
        let baf = URL(fileURLWithPath: "/tmp/recordings/S12-20261117.baf")
        XCTAssertEqual(Transcript.url(forRecording: baf).lastPathComponent, "S12-20261117.transcript.json")
    }

    func testText() {
        XCTAssertEqual(sample().text, "大家好今天討論外殼下次再試印")
    }

    func testMarkersMergedByTime() {
        // frame 20 ms：250 → 5 s、500 → 10 s（跟句子同時，排在句子前面）、5000 → 100 s（最後面）。
        let lines = sample().lines(markerFrames: [5000, 500, 250])
        XCTAssertEqual(lines.map(\.time), [0.5, 5, 10, 10, 70, 100])
        XCTAssertEqual(lines[1], .marker(index: 1, time: 5))
        XCTAssertEqual(lines[2], .marker(index: 2, time: 10))
        if case .segment(let s) = lines[3] { XCTAssertEqual(s.text, "今天討論外殼") } else { XCTFail() }
        XCTAssertEqual(lines[5], .marker(index: 3, time: 100))
    }

    func testPlainText() {
        XCTAssertEqual(sample().plainText(markerFrames: [250]), """
        [00:00] 大家好
        [標記 1 @ 00:05]
        [00:10] 今天討論外殼
        [01:10] 下次再試印
        """)
    }

    func testTimestamp() {
        XCTAssertEqual(Transcript.timestamp(0), "00:00")
        XCTAssertEqual(Transcript.timestamp(59.9), "00:59")
        XCTAssertEqual(Transcript.timestamp(3725), "1:02:05")
    }
}
