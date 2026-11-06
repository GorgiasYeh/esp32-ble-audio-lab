import BLEAudioKit
import Foundation

/// 把統計寫成 CSV 到 App 的 Documents/logs/。可從「檔案」App 或 Finder（iPhone › 檔案）取出。
final class StatsLogger {
    static let header = "time,elapsed_s,event,app_state,protected_data,call,received,lost,dup,out_of_order,gap_events,max_gap,segments,last_seq,kBps_1s,kBps_avg,mtu,detail"

    private(set) var url: URL
    private var handle: FileHandle?
    private let startDate = Date()
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("logs", isDirectory: true)
    }

    init() {
        let dir = Self.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        url = dir.appendingPathComponent("rx-\(f.string(from: Date())).csv")
        FileManager.default.createFile(atPath: url.path, contents: Data((Self.header + "\n").utf8))
        handle = try? FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()
    }

    deinit { try? handle?.close() }

    var fileName: String { url.lastPathComponent }

    func write(event: String, context: LogContext, stats: StatsTracker, kBps1s: Double, kBpsAvg: Double,
               mtu: Int, detail: String = "") {
        let now = Date()
        let fields: [String] = [
            iso.string(from: now),
            String(format: "%.1f", now.timeIntervalSince(startDate)),
            event,
            context.appState,
            context.protectedDataAvailable ? "1" : "0",
            context.callState,
            String(stats.received),
            String(stats.lost),
            String(stats.duplicates),
            String(stats.outOfOrder),
            String(stats.gapEvents),
            String(stats.maxGap),
            String(stats.segments),
            stats.lastSeq.map(String.init) ?? "",
            String(format: "%.2f", kBps1s),
            String(format: "%.2f", kBpsAvg),
            String(mtu),
            "\"" + detail.replacingOccurrences(of: "\"", with: "'") + "\"",
        ]
        handle?.write(Data((fields.joined(separator: ",") + "\n").utf8))
    }
}

/// 寫 log 時附帶的系統狀態。
struct LogContext {
    var appState = "active"          // active / inactive / background
    var protectedDataAvailable = true // false ≈ 鎖定螢幕（需設定密碼）
    var callState = "none"           // none / dialing / incoming / connected
}
