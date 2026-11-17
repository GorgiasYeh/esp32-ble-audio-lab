// 虛擬裝置的音訊來源與 Opus 編解碼（ADR 0005）。
// 全部以 16 kHz 單聲道、20 ms（320 samples）為一個 frame，與韌體相同。
import AVFoundation
import Foundation

public enum AudioFormat {
    public static let sampleRate = 16000.0
    public static let samplesPerFrame = 320
    public static let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                          channels: 1, interleaved: false)!
}

// MARK: - 音訊來源

public protocol AudioSource: AnyObject {
    var name: String { get }
    /// 下一個 20 ms 的 PCM（`AudioFormat.samplesPerFrame` 個 Float，−1…1）。
    func nextFrame() -> [Float]
}

/// 合成訊號：第 n 秒的頻率 = 400 + 20 × (n mod 40) Hz。
/// 解碼後量頻率就能推回是第幾秒，缺口、錯位、重複可以寫成斷言（ADR 0005）。
public final class ToneSource: AudioSource {
    public let name = "合成訊號"
    private var sampleIndex = 0
    private var phase = 0.0

    public init() {}

    public static func frequency(atSecond n: Int) -> Double { 400 + 20 * Double(n % 40) }

    public func nextFrame() -> [Float] {
        var out = [Float](repeating: 0, count: AudioFormat.samplesPerFrame)
        for i in out.indices {
            let second = sampleIndex / Int(AudioFormat.sampleRate)
            phase += 2 * .pi * Self.frequency(atSecond: second) / AudioFormat.sampleRate
            if phase > 2 * .pi { phase -= 2 * .pi }
            out[i] = Float(0.3 * sin(phase))
            sampleIndex += 1
        }
        return out
    }
}

/// 固定音檔（任何 AVAudioFile 讀得到的格式），轉成 16 kHz 單聲道後循環播放。
public final class FileSource: AudioSource {
    public let name: String
    private let samples: [Float]
    private var index = 0

    public init(url: URL) throws {
        name = url.lastPathComponent
        samples = try Self.load(url)
        guard !samples.isEmpty else { throw NSError(domain: "FileSource", code: 1) }
    }

    public func nextFrame() -> [Float] {
        var out = [Float](repeating: 0, count: AudioFormat.samplesPerFrame)
        for i in out.indices {
            out[i] = samples[index]
            index = (index + 1) % samples.count
        }
        return out
    }

    /// 讀任何 AVAudioFile 讀得到的音檔，轉成 16 kHz 單聲道 Float（notes-cli 也用）。
    public static func load(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                           frameCapacity: AVAudioFrameCount(file.length)) else { return [] }
        try file.read(into: input)
        guard let conv = AVAudioConverter(from: file.processingFormat, to: AudioFormat.pcm) else { return [] }
        let ratio = AudioFormat.sampleRate / file.processingFormat.sampleRate
        let cap = AVAudioFrameCount(Double(input.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: AudioFormat.pcm, frameCapacity: cap) else { return [] }
        var given = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if given { status.pointee = .endOfStream; return nil }
            given = true
            status.pointee = .haveData
            return input
        }
        if let err { throw err }
        return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
    }
}

// MARK: - 編碼

public protocol FrameEncoder: AnyObject {
    /// 編碼一個 20 ms frame。編碼器可能延遲輸出，所以回傳 0 個以上的封包。
    func encode(_ pcm: [Float]) -> [Data]
}

public enum CodecError: Error { case unsupported }

/// Apple AudioToolbox 的 Opus 編碼器（macOS / iOS 內建，不需 libopus）。
public final class OpusEncoder: FrameEncoder {
    private let converter: AVAudioConverter
    private let opus: AVAudioFormat
    private let input: AVAudioPCMBuffer

    public init(bitrate: Int = 24000) throws {
        opus = OpusFormat.make()
        guard let c = AVAudioConverter(from: AudioFormat.pcm, to: opus) else { throw CodecError.unsupported }
        c.bitRate = bitrate
        converter = c
        input = AVAudioPCMBuffer(pcmFormat: AudioFormat.pcm, frameCapacity: AVAudioFrameCount(AudioFormat.samplesPerFrame))!
    }

    public func encode(_ pcm: [Float]) -> [Data] {
        let n = min(pcm.count, Int(input.frameCapacity))
        pcm.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
        input.frameLength = AVAudioFrameCount(n)
        let out = AVAudioCompressedBuffer(format: opus, packetCapacity: 4,
                                          maximumPacketSize: max(converter.maximumOutputPacketSize, 512))
        var given = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return self.input
        }
        guard err == nil, let descs = out.packetDescriptions else { return [] }
        return (0 ..< Int(out.packetCount)).map {
            let d = descs[$0]
            return Data(bytes: out.data + Int(d.mStartOffset), count: Int(d.mDataByteSize))
        }
    }
}

/// 測試用：固定大小、內容由序號決定的假 frame（不是有效的 Opus）。
public final class FakeEncoder: FrameEncoder {
    private let size: Int
    private var counter: UInt32 = 0
    public init(size: Int = 60) { self.size = size }
    public func encode(_ pcm: [Float]) -> [Data] {
        defer { counter &+= 1 }
        return [Self.payload(index: counter, size: size)]
    }
    public static func payload(index: UInt32, size: Int) -> Data {
        Data((0 ..< size).map { UInt8(truncatingIfNeeded: Int(index) &+ $0) })
    }
}

// MARK: - 解碼

public final class OpusDecoder {
    private let converter: AVAudioConverter
    private let opus: AVAudioFormat

    public init() throws {
        opus = OpusFormat.make()
        guard let c = AVAudioConverter(from: opus, to: AudioFormat.pcm) else { throw CodecError.unsupported }
        converter = c
    }

    /// 解碼一個 frame。空的 frame（`.baf` 中 len = 0，代表遺失）回傳 20 ms 靜音。
    public func decode(_ frame: Data) -> [Float] {
        guard !frame.isEmpty else { return [Float](repeating: 0, count: AudioFormat.samplesPerFrame) }
        let input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: max(frame.count, 1))
        frame.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: frame.count) }
        input.packetDescriptions![0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                    mDataByteSize: UInt32(frame.count))
        input.packetCount = 1
        input.byteLength = UInt32(frame.count)
        let out = AVAudioPCMBuffer(pcmFormat: AudioFormat.pcm,
                                   frameCapacity: AVAudioFrameCount(AudioFormat.samplesPerFrame * 2))!
        var given = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return input
        }
        guard err == nil else { return [Float](repeating: 0, count: AudioFormat.samplesPerFrame) }
        return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
    }

    /// 解碼整段（`.baf` 的 frames）。
    public func decodeAll(_ frames: [Data]) -> [Float] {
        var pcm: [Float] = []
        pcm.reserveCapacity(frames.count * AudioFormat.samplesPerFrame)
        for f in frames { pcm += decode(f) }
        return pcm
    }
}

enum OpusFormat {
    static func make() -> AVAudioFormat {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: AudioFormat.sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: UInt32(AudioFormat.samplesPerFrame), mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &asbd)!
    }
}

// MARK: - 匯出

public enum AudioExport {
    /// PCM 寫成 16-bit WAV（播放用暫存檔）。
    public static func writeWAV(_ pcm: [Float], to url: URL) throws {
        try write(pcm, to: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: AudioFormat.sampleRate,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ])
    }

    /// PCM 編成 AAC `.m4a`（分享／匯出用，ADR 0005）。
    public static func writeM4A(_ pcm: [Float], to url: URL, bitrate: Int = 48000) throws {
        try write(pcm, to: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: AudioFormat.sampleRate,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: bitrate,
        ])
    }

    private static func write(_ pcm: [Float], to url: URL, settings: [String: Any]) throws {
        try? FileManager.default.removeItem(at: url)
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        let chunk = 16000
        var i = 0
        while i < pcm.count {
            let n = min(chunk, pcm.count - i)
            let buf = AVAudioPCMBuffer(pcmFormat: AudioFormat.pcm, frameCapacity: AVAudioFrameCount(n))!
            pcm.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress! + i, count: n) }
            buf.frameLength = AVAudioFrameCount(n)
            try file.write(from: buf)
            i += n
        }
    }
}
