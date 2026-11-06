// 裝置端 / App 端共用的錄音檔格式 `.baf`：16 bytes header + 連續的 `[len u8][Opus frame]`。
// len = 0 代表該 frame 遺失（App 端串流收不到時用來佔位，保持時間對齊；解碼時補靜音）。
import Foundation

public enum BAF {
    public static func encode(header: RecordingFileHeader, frames: [Data]) -> Data {
        var d = header.encode()
        for f in frames {
            d.append(UInt8(min(f.count, 255)))
            d.append(f.prefix(255))
        }
        return d
    }

    public static func decode(_ data: Data) -> (header: RecordingFileHeader, frames: [Data])? {
        guard let h = RecordingFileHeader.decode(data) else { return nil }
        let b = [UInt8](data)
        var i = RecordingFileHeader.size
        var frames: [Data] = []
        while i < b.count {
            let len = Int(b[i])
            i += 1
            guard i + len <= b.count else { return nil }
            frames.append(Data(b[i ..< i + len]))
            i += len
        }
        return (h, frames)
    }
}

/// 邊收邊寫 `.baf`（App 端即時串流存檔）。以 seq 對齊：中間缺的 frame 寫成 len = 0。
public final class BAFWriter {
    public enum AppendResult: Equatable {
        case appended
        /// 前面缺了 n 個 frame，已用空 frame 佔位。
        case filledGap(UInt32)
        /// seq 比目前位置小（重複或晚到）。P4 補傳時再處理。
        case ignored
    }

    public let url: URL
    public let header: RecordingFileHeader
    /// 下一個要寫的 seq（= 目前檔案內的 frame 數）。
    public private(set) var frameCount: UInt32 = 0
    public private(set) var lostFrames: UInt32 = 0
    public private(set) var byteCount = 0
    public private(set) var crc32: UInt32 = 0
    private var handle: FileHandle?

    public init(url: URL, header: RecordingFileHeader) throws {
        self.url = url
        self.header = header
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
        write(header.encode())
    }

    deinit { try? handle?.close() }

    @discardableResult
    public func append(seq: UInt32, frame: Data) -> AppendResult {
        guard seq >= frameCount else { return .ignored }
        let gap = seq - frameCount
        if gap > 0 { padMissing(upTo: seq) }
        var d = Data([UInt8(min(frame.count, 255))])
        d.append(frame.prefix(255))
        write(d)
        frameCount = seq + 1
        return gap > 0 ? .filledGap(gap) : .appended
    }

    /// 把缺的 frame 用 len = 0 補到 `frames` 個（例如段落結束時，裝置說總共有幾個 frame）。
    public func padMissing(upTo frames: UInt32) {
        guard frames > frameCount else { return }
        let n = frames - frameCount
        write(Data(repeating: 0, count: Int(n)))
        lostFrames += n
        frameCount = frames
    }

    public func close() {
        try? handle?.close()
        handle = nil
    }

    private func write(_ d: Data) {
        handle?.write(d)
        byteCount += d.count
        crc32 = CRC32.update(crc32, d)
    }
}
