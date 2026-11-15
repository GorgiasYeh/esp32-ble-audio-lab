// MacRx：Mac 當 BLE central 連 ESP32 板子，收即時串流、統計 seq 缺口（E4 / E3 無人值守測試）。
// CSV 欄位與 iPhone App 的 rx log（Documents/logs/rx-*.csv）相同；每段錄音另存一個 .baf（缺的 frame 寫 len = 0）。
//
// 用法（藍牙要經 run.sh 包成 .app）：
//   ./run.sh stream [--minutes N] [--start] [--out 目錄]
//       --start    連上後送 startRecording，N 分鐘後送 stopRecording 並結束
//       沒有 --start 時只收，N 分鐘後結束（0 = 直到 Ctrl-C）
//   swift run -c release MacRx decode 檔案.baf 輸出.wav     .baf → 16 kHz 單聲道 WAV（不需要藍牙）
//
// 板子同時只接受一個 central：iPhone App 要先斷開。
import BLEAudioKit
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    print("[\(f.string(from: Date()))] \(s)")
}

// MARK: - decode

func writeWAV(_ pcm: [Float], to url: URL) throws {
    var d = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    let bytes = UInt32(pcm.count * 2)
    d.append(Data("RIFF".utf8)); u32(36 + bytes); d.append(Data("WAVEfmt ".utf8))
    u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
    d.append(Data("data".utf8)); u32(bytes)
    for s in pcm { u16(UInt16(bitPattern: Int16(max(-1, min(1, s)) * 32767))) }
    try d.write(to: url)
}

func decode(_ args: [String]) -> Int32 {
    guard args.count == 2 else { print("用法：MacRx decode 檔案.baf 輸出.wav"); return 2 }
    guard let data = FileManager.default.contents(atPath: args[0]), let (h, frames) = BAF.decode(data) else {
        print("讀不到 .baf：\(args[0])"); return 1
    }
    do {
        let pcm = try OpusDecoder().decodeAll(frames)
        try writeWAV(pcm, to: URL(fileURLWithPath: args[1]))
        let empty = frames.filter(\.isEmpty).count
        let bytes = frames.reduce(0) { $0 + $1.count }
        print(String(format: "session %u：%d frames（%.1f s）、缺 %d、平均 %.1f B/frame（≈ %.1f kbps）→ %@",
                     h.session, frames.count, Double(frames.count) / 50, empty,
                     Double(bytes) / Double(max(1, frames.count - empty)),
                     Double(bytes) * 8 / 1000 / max(0.02, Double(frames.count - empty) / 50), args[1]))
        return 0
    } catch {
        print("解碼失敗：\(error)"); return 1
    }
}

// MARK: - stream

final class Receiver: DeviceLinkDelegate {
    let queue = DispatchQueue(label: "macrx")
    var link: BLELink!
    let minutes: Double
    let autoStart: Bool
    let outDir: URL
    var stats = StatsTracker()
    var csv: FileHandle?
    let startDate = Date()
    var statsStart = Date()
    var windowBytes = 0
    var windowStart = Date()
    var kBps1s = 0.0
    var writer: BAFWriter?
    var reqID: UInt8 = 0
    var started = false
    var recordingSince: Date?
    var stopSent = false
    var lastStatus = Date()
    let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    init(minutes: Double, autoStart: Bool, outDir: URL) {
        self.minutes = minutes; self.autoStart = autoStart; self.outDir = outDir
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let url = outDir.appendingPathComponent("rx-mac-\(f.string(from: Date())).csv")
        FileManager.default.createFile(atPath: url.path, contents: Data((
            "time,elapsed_s,event,app_state,protected_data,call,received,lost,dup,out_of_order,gap_events,max_gap,"
            + "segments,last_seq,kBps_1s,kBps_avg,mtu,detail\n").utf8))
        csv = try? FileHandle(forWritingTo: url)
        csv?.seekToEndOfFile()
        log("log：\(url.path)")
    }

    func run() {
        link = BLELink(queue: queue, restoreIdentifier: nil)
        link.delegate = self
        link.connect()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }
    var timer: DispatchSourceTimer?

    func write(_ event: String, _ detail: String = "") {
        let now = Date()
        let avg = Double(stats.bytes) / 1000 / max(0.001, now.timeIntervalSince(statsStart))
        let row = [iso.string(from: now), String(format: "%.1f", now.timeIntervalSince(startDate)), event, "mac", "1",
                   "none", "\(stats.received)", "\(stats.lost)", "\(stats.duplicates)", "\(stats.outOfOrder)",
                   "\(stats.gapEvents)", "\(stats.maxGap)", "\(stats.segments)", stats.lastSeq.map(String.init) ?? "",
                   String(format: "%.2f", kBps1s), String(format: "%.2f", avg), "\(link?.mtu ?? 0)",
                   "\"" + detail.replacingOccurrences(of: "\"", with: "'") + "\""]
        csv?.write(Data((row.joined(separator: ",") + "\n").utf8))
    }

    func send(_ c: Command) {
        reqID &+= 1
        link.sendControl(c.encode(reqID: reqID))
    }

    func tick() {
        let now = Date()
        kBps1s = Double(windowBytes) / 1000 / max(0.001, now.timeIntervalSince(windowStart))
        windowBytes = 0
        windowStart = now
        write("stat")
        if now.timeIntervalSince(lastStatus) >= 60 {
            lastStatus = now
            log(String(format: "frames %llu、缺 %llu（%llu 次、最大 %u）、重複 %llu、亂序 %llu、%.2f KB/s",
                       stats.receivedFrames, stats.lost, stats.gapEvents, stats.maxGap, stats.duplicates,
                       stats.outOfOrder, kBps1s))
        }
        let limit = minutes * 60
        if limit > 0 {
            let since = autoStart ? recordingSince : startDate
            if let since, now.timeIntervalSince(since) >= limit, !stopSent {
                stopSent = true
                if autoStart {
                    log("時間到：送 stopRecording")
                    send(.stopRecording)
                    queue.asyncAfter(deadline: .now() + 3) { self.finish() }
                } else {
                    finish()
                }
            }
        }
    }

    func finish() {
        writer?.close()
        write("end", "")
        log(String(format: "結束：packets %llu、frames %llu、缺 %llu、缺口 %llu 次、最大 %u、重複 %llu、亂序 %llu、段數 %llu",
                   stats.received, stats.receivedFrames, stats.lost, stats.gapEvents, stats.maxGap,
                   stats.duplicates, stats.outOfOrder, stats.segments))
        try? csv?.close()
        exit(stats.lost == 0 ? 0 : 3)
    }

    // MARK: DeviceLinkDelegate

    func link(_ link: DeviceLink, didChangeState state: LinkState) {
        log("連線：\(state.label)")
        write("state", state.label)
        if state == .ready {
            let tz = Int16(TimeZone.current.secondsFromGMT() / 60)
            send(.setTime(unix: UInt32(Date().timeIntervalSince1970), tzOffsetMin: tz))
            if autoStart && !started {
                started = true
                statsStart = Date()
                send(.startRecording)
            }
        }
    }

    func link(_ link: DeviceLink, didReceiveAudio data: Data) {
        windowBytes += data.count
        guard let p = StreamPacket.decode(data) else { write("bad_packet", "\(data.count) bytes"); return }
        if p.flags & ProtocolV2.StreamFlags.resend != 0 {
            stats.recordResent(p, byteCount: data.count)
            return
        }
        let lostBefore = stats.lost
        stats.record(p, byteCount: data.count)
        if stats.lost > lostBefore {
            write("gap", "session=\(p.session) seq=\(p.seq) missing=\(stats.lost - lostBefore)")
            log("缺口：session \(p.session) seq \(p.seq) 缺 \(stats.lost - lostBefore)")
        }
        if writer?.header.session != p.session {
            writer?.close()
            let url = outDir.appendingPathComponent("mac-S\(p.session).baf")
            writer = try? BAFWriter(url: url, header: RecordingFileHeader(session: p.session, startUnix: 0))
        }
        for (i, f) in p.frames.enumerated() { writer?.append(seq: p.seq + UInt32(i), frame: f) }
    }

    func link(_ link: DeviceLink, didReceiveStatus data: Data) {
        guard let m = DeviceMessage.decode(data) else { return }
        switch m {
        case let .sessionStarted(s, _, src):
            recordingSince = Date()
            log("開始錄音：session \(s)（\(src)）")
            write("session_started", "session=\(s)")
        case let .sessionStopped(s, frames, reason, src):
            writer?.padMissing(upTo: frames)
            log("停止錄音：session \(s)、裝置 \(frames) frames、本機 \(writer?.frameCount ?? 0)（缺 \(writer?.lostFrames ?? 0)）、\(reason)、\(src)")
            write("session_stopped", "session=\(s) frames=\(frames) reason=\(reason)")
            if autoStart && stopSent { finish() }
        case let .response(r) where r.result != .ok:
            log("指令失敗：\(r.opcode.map { "\($0)" } ?? "?") → \(r.result)")
            write("cmd_error", "\(r.rawOpcode) \(r.result)")
        default: break
        }
    }

    func link(_ link: DeviceLink, event: String, detail: String) { write(event, detail) }
}

var args = Array(CommandLine.arguments.dropFirst())
let cmd = args.isEmpty ? "help" : args.removeFirst()
switch cmd {
case "decode":
    exit(decode(args))
case "stream":
    var minutes = 0.0, start = false
    var out = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("recordings/mac-rx")
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--minutes": i += 1; minutes = Double(args[i]) ?? 0
        case "--start": start = true
        case "--out": i += 1; out = URL(fileURLWithPath: args[i])
        default: print("不認得的參數：\(args[i])"); exit(2)
        }
        i += 1
    }
    let r = Receiver(minutes: minutes, autoStart: start, outDir: out)
    signal(SIGINT, SIG_IGN)
    let sig = DispatchSource.makeSignalSource(signal: SIGINT, queue: r.queue)
    sig.setEventHandler { r.finish() }
    sig.resume()
    r.run()
    dispatchMain()
default:
    print("用法：MacRx stream [--minutes N] [--start] [--out 目錄] ｜ MacRx decode 檔案.baf 輸出.wav")
}
