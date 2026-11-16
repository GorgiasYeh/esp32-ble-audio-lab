// 比較兩個 16 kHz / 16-bit 單聲道 WAV（板子 SD 的原始 PCM vs. 同一段的 Opus 解碼）：
// 先用互相關找對齊（Opus 解碼有固定延遲），再算 SNR 與分段 SNR（20 ms 一段、只算有聲音的段）。
// 用法：swift tools/compare-wav.swift 參考.wav 待測.wav
import Accelerate
import Foundation

func load(_ p: String) -> [Float] {
    let d = FileManager.default.contents(atPath: p)!
    // 找 "data" chunk
    var i = 12
    while i + 8 <= d.count {
        let id = String(decoding: d[i..<i + 4], as: UTF8.self)
        let n = Int(d[i + 4]) | Int(d[i + 5]) << 8 | Int(d[i + 6]) << 16 | Int(d[i + 7]) << 24
        if id == "data" {
            let end = min(d.count, i + 8 + (n == 0 ? d.count : n))
            return d[(i + 8)..<end].withUnsafeBytes { raw in
                raw.bindMemory(to: Int16.self).map { Float($0) / 32768 }
            }
        }
        i += 8 + n
    }
    fatalError("no data chunk: \(p)")
}

let a = load(CommandLine.arguments[1]), b = load(CommandLine.arguments[2])
// 對齊：在 20 s 起的 10 s 視窗，找 b 相對 a 的延遲（-4000…4000 samples）
let w0 = 16000 * 20, wn = 16000 * 10
var best = (lag: 0, c: -Float.infinity)
for lag in -4000...4000 {
    let s = w0 + lag
    guard s >= 0, s + wn <= b.count, w0 + wn <= a.count else { continue }
    var c: Float = 0
    a.withUnsafeBufferPointer { pa in b.withUnsafeBufferPointer { pb in
        vDSP_dotpr(pa.baseAddress! + w0, 1, pb.baseAddress! + s, 1, &c, vDSP_Length(wn))
    } }
    if c > best.c { best = (lag, c) }
}
let lag = best.lag
let start = max(0, -lag), end = min(a.count, b.count - lag)
var num: Double = 0, den: Double = 0, ab: Double = 0, bb: Double = 0
for i in start..<end { ab += Double(a[i] * b[i + lag]); bb += Double(b[i + lag] * b[i + lag]) }
let g = bb > 0 ? ab / bb : 1
var seg: [Double] = []
var peak: Float = 0
for f in stride(from: start, to: end - 320, by: 320) {
    var s: Double = 0, e: Double = 0
    for i in f..<f + 320 {
        let r = Double(a[i]), d = r - g * Double(b[i + lag])
        s += r * r; e += d * d
        peak = max(peak, abs(a[i]))
    }
    num += s; den += e
    if s / 320 > 1e-5 { seg.append(10 * log10(max(s, 1e-12) / max(e, 1e-12))) }  // 約 -50 dBFS 以上才算
}
print(String(format: "延遲 %d samples（%.1f ms）、重疊 %.1f s、增益 %.3f、SNR %.1f dB、分段 SNR %.1f dB（%d 段有聲）、參考峰值 %.1f dBFS",
             lag, Double(lag) / 16, Double(end - start) / 16000, g, 10 * log10(num / den),
             seg.reduce(0, +) / Double(max(1, seg.count)), seg.count, 20 * log10(Double(peak))))
