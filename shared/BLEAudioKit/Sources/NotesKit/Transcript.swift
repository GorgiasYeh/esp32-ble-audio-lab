// 逐字稿格式（ADR 0016）。存成 `<錄音名稱>.transcript.json`，放在 `.baf` 旁邊。
// 這個檔案只用 Foundation，沒有版本限制，Mac 上的 swift test 直接測。
import BLEAudioKit
import Foundation

public struct Transcript: Codable, Equatable, Sendable {
    /// 一句（辨識器回報的一段 final 結果）。時間是從錄音開頭算的秒數。
    public struct Segment: Codable, Equatable, Sendable {
        public var start: Double
        public var end: Double
        public var text: String

        public init(start: Double, end: Double, text: String) {
            self.start = start
            self.end = end
            self.text = text
        }
    }

    /// 格式版本；欄位改了就加一。
    public var version = 1
    /// 辨識語言（BCP 47，例如 zh-TW）。
    public var locale: String
    /// 辨識引擎（例如 apple-speechtranscriber）。
    public var engine: String
    public var createdAt: Date
    /// 錄音長度（秒），用來判斷逐字稿是不是對應目前的檔案（同步後檔案可能變長）。
    public var audioDuration: Double
    /// 辨識花了多久（秒）。
    public var elapsed: Double
    public var segments: [Segment]

    public init(locale: String, engine: String, createdAt: Date = Date(), audioDuration: Double,
                elapsed: Double, segments: [Segment]) {
        self.locale = locale
        self.engine = engine
        self.createdAt = createdAt
        self.audioDuration = audioDuration
        self.elapsed = elapsed
        self.segments = segments
    }

    /// 全文（句子直接接起來；中文不加空白）。
    public var text: String { segments.map(\.text).joined() }

    // MARK: 檔案

    /// `.baf` 對應的逐字稿位置：`S12.baf` → `S12.transcript.json`。
    public static func url(forRecording baf: URL) -> URL {
        baf.deletingPathExtension().appendingPathExtension("transcript.json")
    }

    public func write(to url: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        try e.encode(self).write(to: url, options: .atomic)
    }

    public static func read(from url: URL) throws -> Transcript {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try d.decode(Transcript.self, from: Data(contentsOf: url))
    }

    // MARK: 標記

    /// 逐字稿與標記排在同一條時間軸上（摘要的輸入、App 顯示都用這個）。
    public enum Line: Equatable, Sendable {
        case segment(Segment)
        /// 第幾個標記（從 1 起算）與時間（秒）。
        case marker(index: Int, time: Double)

        public var time: Double {
            switch self {
            case .segment(let s): return s.start
            case .marker(_, let t): return t
            }
        }
    }

    /// 標記是 frame 序號（`RecordingMeta.markers`）。同一時間的標記排在句子前面。
    public func lines(markerFrames: [UInt32]) -> [Line] {
        let markers = markerFrames.sorted().enumerated().map {
            Line.marker(index: $0.offset + 1, time: Self.seconds(frame: $0.element))
        }
        var out: [Line] = []
        var mi = 0
        for s in segments {
            while mi < markers.count, markers[mi].time <= s.start {
                out.append(markers[mi]); mi += 1
            }
            out.append(.segment(s))
        }
        out += markers[mi...]
        return out
    }

    public static func seconds(frame: UInt32) -> Double {
        Double(frame) * Double(ProtocolV2.frameMs) / 1000
    }

    /// `mm:ss`；超過一小時是 `h:mm:ss`。
    public static func timestamp(_ t: Double) -> String {
        let s = max(0, Int(t))
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// 純文字版：每句一行、前面加時間，標記獨立一行。給摘要與 notes-cli 用。
    public func plainText(markerFrames: [UInt32] = []) -> String {
        lines(markerFrames: markerFrames).map {
            switch $0 {
            case .segment(let s): return "[\(Self.timestamp(s.start))] \(s.text)"
            case .marker(let i, let t): return "[標記 \(i) @ \(Self.timestamp(t))]"
            }
        }.joined(separator: "\n")
    }
}
