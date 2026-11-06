@testable import BLEAudioKit
import XCTest

final class AudioTests: XCTestCase {
    /// 以過零點估計頻率。
    private func frequency(_ pcm: ArraySlice<Float>) -> Double {
        var crossings = 0
        var prev = pcm.first ?? 0
        for s in pcm.dropFirst() {
            if prev < 0, s >= 0 { crossings += 1 }
            prev = s
        }
        return Double(crossings) / (Double(pcm.count) / AudioFormat.sampleRate)
    }

    func testToneSourceFrequencyEncodesSecond() {
        let src = ToneSource()
        let pcm = (0 ..< 150).flatMap { _ in src.nextFrame() } // 3 秒
        for n in 0 ..< 3 {
            let sec = pcm[(n * 16000 + 1600) ..< (n * 16000 + 14400)]
            XCTAssertEqual(frequency(sec), ToneSource.frequency(atSecond: n), accuracy: 5)
        }
    }

    func testOpusRoundTripKeepsToneFrequency() throws {
        let src = ToneSource()
        let enc = try OpusEncoder()
        var frames: [Data] = []
        for _ in 0 ..< 100 { frames += enc.encode(src.nextFrame()) } // 2 秒
        XCTAssertGreaterThanOrEqual(frames.count, 98)
        XCTAssertTrue(frames.allSatisfy { (1 ... 255).contains($0.count) }, "每個 frame 放得進 len u8")
        let avg = frames.reduce(0) { $0 + $1.count } / frames.count
        XCTAssertTrue((30 ... 100).contains(avg), "24 kbps 約 60 bytes，實際 \(avg)")

        let pcm = try OpusDecoder().decodeAll(frames)
        XCTAssertGreaterThan(pcm.count, 16000 + 12000)
        // 第 1 秒中段應為 420 Hz（避開編解碼延遲與換頻的邊界）
        XCTAssertEqual(frequency(pcm[20000 ..< 28000]), ToneSource.frequency(atSecond: 1), accuracy: 15)
    }

    func testDecoderTurnsEmptyFrameIntoSilence() throws {
        let pcm = try OpusDecoder().decode(Data())
        XCTAssertEqual(pcm.count, AudioFormat.samplesPerFrame)
        XCTAssertTrue(pcm.allSatisfy { $0 == 0 })
    }

    func testBAFWriterFillsGapsAndMatchesEncoder() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test-\(UUID()).baf")
        defer { try? FileManager.default.removeItem(at: url) }
        let header = RecordingFileHeader(session: 3, startUnix: 100)
        let w = try BAFWriter(url: url, header: header)
        XCTAssertEqual(w.append(seq: 0, frame: Data([1, 2])), .appended)
        XCTAssertEqual(w.append(seq: 3, frame: Data([3])), .filledGap(2))
        XCTAssertEqual(w.append(seq: 1, frame: Data([9])), .ignored)
        w.padMissing(upTo: 6)
        w.close()
        XCTAssertEqual(w.frameCount, 6)
        XCTAssertEqual(w.lostFrames, 4)

        let data = try Data(contentsOf: url)
        let expected = BAF.encode(header: header, frames: [Data([1, 2]), Data(), Data(), Data([3]), Data(), Data()])
        XCTAssertEqual(data, expected)
        XCTAssertEqual(w.crc32, CRC32.checksum(data))
        XCTAssertEqual(w.byteCount, data.count)
        let decoded = try XCTUnwrap(BAF.decode(data))
        XCTAssertEqual(decoded.header, header)
        XCTAssertEqual(decoded.frames.count, 6)
        // 結尾是 [01 03][00][00]：切掉 3 bytes 後只剩 len = 1 卻沒有內容
        XCTAssertNil(BAF.decode(data.dropLast(3)), "最後一個 frame 不完整")
        XCTAssertEqual(BAF.decode(data.dropLast(2))?.frames.count, 4)
    }

    func testExportM4AAndWAV() throws {
        let src = ToneSource()
        let pcm = (0 ..< 50).flatMap { _ in src.nextFrame() }
        let dir = FileManager.default.temporaryDirectory
        let m4a = dir.appendingPathComponent("t-\(UUID()).m4a")
        let wav = dir.appendingPathComponent("t-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: m4a); try? FileManager.default.removeItem(at: wav) }
        try AudioExport.writeM4A(pcm, to: m4a)
        try AudioExport.writeWAV(pcm, to: wav)
        let back = try FileSource.load(m4a)
        XCTAssertEqual(Double(back.count), 16000, accuracy: 2048)
        XCTAssertEqual(try FileSource.load(wav).count, 16000)
    }
}
