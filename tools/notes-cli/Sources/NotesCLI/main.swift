// NotesCLI：Mac 上測 NotesKit（ADR 0016、plan E7）。不經過藍牙，也不需要 App。
//
// 用法（在 tools/notes-cli 裡）：
//   swift run -c release NotesCLI locales
//       列出 SpeechTranscriber 支援 / 已安裝的語言
//   swift run -c release NotesCLI transcribe 檔案.baf|檔案.wav [--locale zh-TW] [--out 輸出.json]
//       轉文字。預設輸出到錄音旁邊的 <名稱>.transcript.json，另外寫一份 <名稱>.apple.txt（純文字，
//       給 tools/asr-cer.py 算字錯率）。
//   swift run -c release NotesCLI summarize 逐字稿.transcript.json [--markers 250,9000] [--model claude-sonnet-5-5] [--dry-run]
//       用 Claude 產生摘要（要花錢、要網路）。金鑰讀環境變數 ANTHROPIC_API_KEY。
//       --markers 是標記的 frame 序號（20 ms 一個，跟 RecordingMeta.markers 相同）。
//       --dry-run 只印出要送的內容，不送出。
//       輸出到逐字稿旁邊的 <名稱>.summary.json，並印出 Markdown。
import BLEAudioKit
import Foundation
import NotesKit

setvbuf(stdout, nil, _IOLBF, 0)

func fail(_ s: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((s + "\n").utf8))
    exit(code)
}

func option(_ name: String, in args: inout [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]
    args.removeSubrange(i ... i + 1)
    return v
}

/// 進度每 10% 印一次；回呼標成 @Sendable，所以上次的值放在有鎖的盒子裡。
final class LastPercent: @unchecked Sendable {
    private let lock = NSLock()
    private var value = -1
    func swap(_ v: Int) -> Int { lock.withLock { defer { value = v }; return value } }
}

func locales() async {
    let installed = Set(await AppleTranscriber.installedLocales())
    for id in await AppleTranscriber.supportedLocales() {
        print(installed.contains(id) ? "\(id)\t已安裝" : id)
    }
}

func transcribe(_ argv: [String]) async {
    var args = argv
    let localeID = option("--locale", in: &args) ?? AppleTranscriber.defaultLocale
    let outPath = option("--out", in: &args)
    guard args.count == 1 else { fail("用法：NotesCLI transcribe 檔案.baf|檔案.wav [--locale zh-TW] [--out 輸出.json]", code: 2) }
    let src = URL(fileURLWithPath: args[0])

    do {
        let locale = try await AppleTranscriber.resolveLocale(localeID)
        print("語言：\(locale.identifier(.bcp47))；確認模型…")
        try await AppleTranscriber.ensureModel(locale: locale) { p in print(String(format: "  下載模型 %.0f%%", p * 100)) }

        let pcm: [Float]
        if src.pathExtension.lowercased() == "baf" {
            guard let data = FileManager.default.contents(atPath: src.path), let f = BAF.decode(data) else {
                fail("讀不到 .baf：\(src.path)")
            }
            pcm = try OpusDecoder().decodeAll(f.frames)
        } else {
            pcm = try FileSource.load(src)
        }
        print(String(format: "音訊 %.1f 秒，辨識中…", Double(pcm.count) / AudioFormat.sampleRate))

        let last = LastPercent()
        let t = try await AppleTranscriber.transcribe(pcm: pcm, localeID: localeID) { p in
            let pct = Int(p * 100) / 10 * 10
            if last.swap(pct) != pct { print("  餵入 \(pct)%") }
        }

        let out = outPath.map { URL(fileURLWithPath: $0) } ?? Transcript.url(forRecording: src)
        try t.write(to: out)
        let txt = src.deletingPathExtension().appendingPathExtension("apple.txt")
        try t.text.write(to: txt, atomically: true, encoding: .utf8)

        print(String(format: "完成：%d 句、%d 字，花 %.1f 秒（錄音 %.1f 秒的 %.2f 倍速）",
                     t.segments.count, t.text.count, t.elapsed, t.audioDuration, t.audioDuration / max(t.elapsed, 0.001)))
        print("→ \(out.path)\n→ \(txt.path)\n")
        print(t.plainText())
    } catch {
        fail("失敗：\(error.localizedDescription)")
    }
}

func summarize(_ argv: [String]) async {
    var args = argv
    let markers = (option("--markers", in: &args) ?? "").split(separator: ",").compactMap { UInt32($0.trimmingCharacters(in: .whitespaces)) }
    let model = option("--model", in: &args) ?? Summarizer.defaultModel
    let dryRun = args.contains("--dry-run")
    args.removeAll { $0 == "--dry-run" }
    guard args.count == 1 else { fail("用法：NotesCLI summarize 逐字稿.transcript.json [--markers 250,9000] [--model m] [--dry-run]", code: 2) }
    let src = URL(fileURLWithPath: args[0])

    do {
        let t = try Transcript.read(from: src)
        let key = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] ?? ""
        let s = Summarizer(apiKey: dryRun ? "dry-run" : key, model: model)
        if dryRun {
            let r = try s.makeRequest(transcript: t, markerFrames: markers)
            print(String(decoding: r.httpBody ?? Data(), as: UTF8.self))
            return
        }
        guard !key.isEmpty else { fail("請先設定環境變數 ANTHROPIC_API_KEY") }
        print("送出 \(t.segments.count) 句、\(t.text.count) 字給 \(model)…")
        let began = Date()
        let summary = try await s.summarize(t, markerFrames: markers)
        // name.transcript.json → name.summary.json
        let base = src.deletingPathExtension().deletingPathExtension()
        let out = base.appendingPathExtension("summary.json")
        try summary.write(to: out)
        print(String(format: "完成：%@，%.1f 秒，輸入 %d / 輸出 %d tokens", summary.model,
                     Date().timeIntervalSince(began), summary.inputTokens, summary.outputTokens))
        print("→ \(out.path)\n")
        print(summary.markdown)
    } catch {
        fail("失敗：\(error.localizedDescription)")
    }
}

let argv = Array(CommandLine.arguments.dropFirst())
switch argv.first {
case "locales": await locales()
case "transcribe": await transcribe(Array(argv.dropFirst()))
case "summarize": await summarize(Array(argv.dropFirst()))
default:
    fail("用法：NotesCLI locales | transcribe 檔案 [--locale zh-TW] [--out 輸出.json] | summarize 逐字稿.json [--markers …] [--dry-run]", code: 2)
}
