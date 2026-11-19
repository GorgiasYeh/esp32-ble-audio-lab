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
//   swift run -c release NotesCLI summarize 逐字稿.transcript.json --engine apple [--budget 4096] [--permissive] [--chunk 800] [--points 8] [--markers …]
//       用 Apple 裝置上模型（Foundation Models）摘要：免費、離線。--budget 限制上下文（模擬 iOS 26 的 4K），
//       預設用裝置上限。--permissive 用 Apple 給摘要用的寬鬆安全過濾（預設過濾會擋情緒勒索這類話題）。
//       --chunk 每段逐字稿最多幾個 tokens（切小段）；--points 每段最多幾個重點（只在 --permissive 有效）。
//       逐字稿太長時會分段整理再合併。輸出 <名稱>.apple-<預算>.summary.json。
//   swift run -c release NotesCLI summarize 逐字稿.transcript.json --engine apple --draft
//       跟 App 草稿同一組設定（ADR 0018：寬鬆、切 800、8 點、不產生決議／待辦）。輸出 <名稱>.summary-apple.json。
//   swift run -c release NotesCLI translate 逐字稿.transcript.json [--to en] [--summary 摘要.json] [--draft 草稿.json]
//       Apple Translation 在裝置上翻譯（ADR 0019）。預設目標：中文 → en、其他 → zh-Hant。語言模型要已下載。
//       輸出 <名稱>.translation.json，並印出前幾句與摘要標題。
import BLEAudioKit
import Foundation
#if canImport(Translation)
import Translation
#endif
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
    let engine = option("--engine", in: &args) ?? "claude"
    let budget = option("--budget", in: &args).flatMap { Int($0) }
    let maxChunk = option("--chunk", in: &args).flatMap { Int($0) }
    let maxPoints = option("--points", in: &args).flatMap { Int($0) } ?? 5
    let permissive = args.contains("--permissive")
    args.removeAll { $0 == "--permissive" }
    let draft = args.contains("--draft")
    args.removeAll { $0 == "--draft" }
    let dryRun = args.contains("--dry-run")
    args.removeAll { $0 == "--dry-run" }
    guard args.count == 1 else { fail("用法：NotesCLI summarize 逐字稿.transcript.json [--markers 250,9000] [--engine claude|apple] [--budget 4096] [--model m] [--dry-run]", code: 2) }
    let src = URL(fileURLWithPath: args[0])
    // name.transcript.json → name.summary.json（apple 另存 name.apple-<預算>.summary.json，方便跟 Claude 比較）
    let base = src.deletingPathExtension().deletingPathExtension()

    do {
        let t = try Transcript.read(from: src)
        if engine == "apple" {
            guard #available(macOS 26.4, *) else { fail("Apple 摘要需要 macOS 26.4 以上") }
            if let why = AppleSummarizer.unavailableReason() { fail(why) }
            let step: @Sendable (Int, Int) -> Void = { i, n in print("  第 \(i)/\(n) 步…") }
            var s = draft ? AppleSummarizer.draft(progress: step)
                : AppleSummarizer(contextBudget: budget, permissiveGuardrails: permissive,
                                  maxChunkTokens: maxChunk, maxPoints: maxPoints, progress: step)
            if draft, let budget { s.contextBudget = budget }
            print("送出 \(t.segments.count) 句、\(t.text.count) 字給 Apple 裝置上模型（預算 \(budget.map(String.init) ?? "裝置上限")）…")
            let (summary, st) = try await s.summarize(t, markerFrames: markers)
            let out = draft ? base.appendingPathExtension("summary-apple.json")
                : URL(fileURLWithPath: base.path + ".apple-\(st.budget)\(permissive ? "-permissive" : "")\(maxChunk.map { "-c\($0)" } ?? "")\(maxPoints != 5 ? "-p\(maxPoints)" : "").summary.json")
            try summary.write(to: out)
            print(String(format: "完成：預算 %d（裝置上限 %d），分 %d 段 %@，%.1f 秒，輸入 %d / 輸出 %d tokens",
                         st.budget, st.deviceContextSize, st.chunks.count, st.chunks.description, st.elapsed,
                         st.promptTokens, st.outputTokens))
            print("→ \(out.path)\n")
            print(summary.markdown)
            return
        }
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
func translate(_ argv: [String]) async {
    var args = argv
    let summaryPath = option("--summary", in: &args)
    let draftPath = option("--draft", in: &args)
    let toOpt = option("--to", in: &args)
    guard args.count == 1 else { fail("用法：NotesCLI translate 逐字稿.transcript.json [--to en] [--summary 摘要.json] [--draft 草稿.json]", code: 2) }
    #if canImport(Translation)
    guard #available(macOS 26, *) else { fail("翻譯需要 macOS 26 以上") }
    let src = URL(fileURLWithPath: args[0])
    do {
        let t = try Transcript.read(from: src)
        let summary = try summaryPath.map { try Summary.read(from: URL(fileURLWithPath: $0)) }
        let draft = try draftPath.map { try Summary.read(from: URL(fileURLWithPath: $0)) }
        let to = toOpt ?? TranslatedNotes.defaultTarget(forSource: t.locale)
        if TranslatedNotes.sameLanguage(t.locale, to) { fail("來源 \(t.locale) 跟目標 \(to) 是同一種語言") }
        switch await NotesTranslator.status(source: t.locale, target: to) {
        case .installed: break
        case .needsDownload: fail("\(t.locale) → \(to) 的語言模型還沒下載（系統設定 → 一般 → 語言與地區 → 翻譯語言）")
        case .unsupported: fail("不支援 \(t.locale) → \(to)")
        }
        let items = TranslatedNotes.items(transcript: t, summary: summary, draft: draft)
        print("翻譯 \(t.locale) → \(to)：\(items.count) 段文字（逐字稿 \(t.segments.count) 句）…")
        let session = TranslationSession(installedSource: Locale.Language(identifier: t.locale),
                                         target: Locale.Language(identifier: to))
        let began = Date()
        let n = try await NotesTranslator.translate(transcript: t, summary: summary, draft: draft, target: to, using: session) {
            print(String(format: "  %.0f%%", $0 * 100))
        }
        let out = src.deletingPathExtension().deletingPathExtension().appendingPathExtension("translation.json")
        try n.write(to: out)
        print(String(format: "完成：%.1f 秒 → %@\n", Date().timeIntervalSince(began), out.path))
        for (a, b) in zip(t.segments, n.segments).prefix(5) { print("原文：\(a.text)\n譯文：\(b)\n") }
        for (name, c) in [("摘要", n.summary), ("草稿", n.draft)] { if let c { print("\(name)標題：\(c.title)\n\(c.overview)\n") } }
    } catch {
        fail("失敗：\(error.localizedDescription)")
    }
    #else
    fail("這個平台沒有 Translation framework")
    #endif
}

switch argv.first {
case "locales": await locales()
case "transcribe": await transcribe(Array(argv.dropFirst()))
case "summarize": await summarize(Array(argv.dropFirst()))
case "translate": await translate(Array(argv.dropFirst()))
default:
    fail("用法：NotesCLI locales | transcribe 檔案 [--locale zh-TW] [--out 輸出.json] | summarize 逐字稿.json [--markers …] [--dry-run] | translate 逐字稿.json [--to en]", code: 2)
}
