// 裝置上的語音辨識：Apple SpeechAnalyzer + SpeechTranscriber（ADR 0016）。
// 流程：.baf → OpusDecoder（16 kHz Float）→ 轉成辨識器要的格式 → 分段餵給 SpeechAnalyzer → 收 final 結果。
import AVFoundation
import BLEAudioKit
import Foundation
import Speech

public enum TranscriberError: Error, LocalizedError, Equatable {
    /// 這台裝置的 SpeechTranscriber 不支援這個語言（不會默默換成別的語言）。
    case localeUnsupported(String)
    case notAvailable
    case unreadableRecording
    case noAudioFormat

    public var errorDescription: String? {
        switch self {
        case .localeUnsupported(let id): return "這台裝置的語音辨識不支援 \(id)"
        case .notAvailable: return "這台裝置不能使用 SpeechTranscriber"
        case .unreadableRecording: return "讀不到錄音檔（.baf 格式錯誤）"
        case .noAudioFormat: return "語音辨識沒有可用的音訊格式"
        }
    }
}

@available(iOS 26, macOS 26, *)
public enum AppleTranscriber {
    public static let engine = "apple-speechtranscriber"
    public static let defaultLocale = "zh-TW"

    /// 支援的語言（BCP 47）。
    public static func supportedLocales() async -> [String] {
        await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }.sorted()
    }

    public static func installedLocales() async -> [String] {
        await SpeechTranscriber.installedLocales.map { $0.identifier(.bcp47) }.sorted()
    }

    /// 找出跟 `id` 相同的支援語言；沒有就丟 `localeUnsupported`。
    public static func resolveLocale(_ id: String) async throws -> Locale {
        guard SpeechTranscriber.isAvailable else { throw TranscriberError.notAvailable }
        guard let l = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: id)) else {
            throw TranscriberError.localeUnsupported(id)
        }
        return l
    }

    /// 確保語言模型已下載；`progress` 在需要下載時回報 0…1。
    public static func ensureModel(locale: Locale, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let t = makeModule(locale: locale)
        guard let req = try await AssetInventory.assetInstallationRequest(supporting: [t]) else { return }
        let obs = progress.map { cb in req.progress.observe(\.fractionCompleted) { p, _ in cb(p.fractionCompleted) } }
        defer { obs?.invalidate() }
        try await req.downloadAndInstall()
    }

    /// 辨識一個 `.baf` 檔。
    public static func transcribe(recording url: URL, localeID: String = defaultLocale,
                                  progress: (@Sendable (Double) -> Void)? = nil) async throws -> Transcript {
        let data = try Data(contentsOf: url)
        guard let file = BAF.decode(data) else { throw TranscriberError.unreadableRecording }
        let pcm = try OpusDecoder().decodeAll(file.frames)
        return try await transcribe(pcm: pcm, localeID: localeID, progress: progress)
    }

    /// 辨識 16 kHz 單聲道 Float PCM（`AudioFormat.pcm`）。
    public static func transcribe(pcm: [Float], localeID: String = defaultLocale,
                                  progress: (@Sendable (Double) -> Void)? = nil) async throws -> Transcript {
        let began = Date()
        let locale = try await resolveLocale(localeID)
        try await ensureModel(locale: locale)

        let module = makeModule(locale: locale)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module],
                                                                         considering: AudioFormat.pcm)
        else { throw TranscriberError.noAudioFormat }
        let analyzer = SpeechAnalyzer(modules: [module])
        try await analyzer.prepareToAnalyze(in: format)

        // 結果要在餵資料的同時收，不然辨識器會等。
        let collector = Task { () throws -> [Transcript.Segment] in
            var out: [Transcript.Segment] = []
            for try await r in module.results where r.isFinal {
                let text = String(r.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                out.append(.init(start: r.range.start.seconds, end: r.range.end.seconds, text: text))
            }
            return out
        }

        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        try await analyzer.start(inputSequence: stream)
        let converter = try PCMChunker(to: format)
        let chunk = Int(AudioFormat.sampleRate) * 10   // 每次 10 秒
        var i = 0
        while i < pcm.count {
            let end = min(i + chunk, pcm.count)
            if let buf = try converter.convert(pcm[i ..< end], last: end == pcm.count) {
                input.yield(AnalyzerInput(buffer: buf))
            }
            i = end
            progress?(Double(i) / Double(pcm.count))
        }
        input.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let segments = try await collector.value

        return Transcript(locale: locale.identifier(.bcp47), engine: engine,
                          audioDuration: Double(pcm.count) / AudioFormat.sampleRate,
                          elapsed: Date().timeIntervalSince(began),
                          segments: segments.sorted { $0.start < $1.start })
    }

    /// 只要 final 結果 + 時間範圍（錄完才轉，不需要即時的暫定結果）。
    private static func makeModule(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                          attributeOptions: [.audioTimeRange])
    }
}

/// 把 `AudioFormat.pcm` 的片段轉成辨識器要的格式（取樣率、樣本型別可能不同）。
/// 用同一個 AVAudioConverter 處理全部片段，重新取樣的內部狀態才會連續。
final class PCMChunker {
    private let target: AVAudioFormat
    private let converter: AVAudioConverter?

    init(to target: AVAudioFormat) throws {
        self.target = target
        if target == AudioFormat.pcm {
            converter = nil
        } else {
            guard let c = AVAudioConverter(from: AudioFormat.pcm, to: target) else { throw TranscriberError.noAudioFormat }
            converter = c
        }
    }

    func convert(_ samples: ArraySlice<Float>, last: Bool) throws -> AVAudioPCMBuffer? {
        let src = AVAudioPCMBuffer(pcmFormat: AudioFormat.pcm, frameCapacity: AVAudioFrameCount(samples.count))!
        src.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        guard let converter else { return src }

        let ratio = target.sampleRate / AudioFormat.sampleRate
        let cap = AVAudioFrameCount(Double(samples.count) * ratio) + 1024
        let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap)!
        var given = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if given { status.pointee = last ? .endOfStream : .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return src
        }
        if let err { throw err }
        return out.frameLength > 0 ? out : nil
    }
}
