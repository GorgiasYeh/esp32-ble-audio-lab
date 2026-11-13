// 電子紙點陣字型產生器（docs/research/device-ux.md「中文字型」、ADR 0009）。
// 從畫面原始碼的字串常值抽出用到的字（加上 ASCII 可列印字元），用 macOS CoreText 轉成 1-bit 點陣 C 陣列。
// 字型是系統字型，產物只放 build 目錄、不進版控。
//
//   swift scripts/make-epd-font.swift <輸出 .c> <原始碼 .c>...
//
// 輸出格式見 firmware/ble_audio/main/epd_font.h：每個字高度固定，寬度 = advance；
// 每列 ceil(w/8) bytes、MSB 在左、1 = 墨。
import CoreGraphics
import CoreText
import Foundation

// 像素高度（ascent + descent）、字重、門檻（覆蓋率超過多少算墨）。
// 最小字的筆畫密（電、標、離）：門檻太低會糊、太高細橫線會斷（- 會消失），0.5 最平衡。
let sizes: [(height: Int, font: String, threshold: Double)] = [
    (24, "PingFangTC-Medium", 0.5),
    (32, "PingFangTC-Medium", 0.45),
    (48, "PingFangTC-Medium", 0.45),
    (72, "PingFangTC-Medium", 0.45),
]

let args = CommandLine.arguments
guard args.count >= 3 else {
    FileHandle.standardError.write("用法：make-epd-font.swift <out.c> <src.c>...\n".data(using: .utf8)!)
    exit(2)
}

// ---------------------------------------------------------------- 抽字

func stringLiterals(_ src: String) -> [String] {
    // 先去掉註解，再抓 "..." 常值
    var s = src.replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
    s = s.replacingOccurrences(of: #"//[^\n]*"#, with: "", options: .regularExpression)
    let re = try! NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*)""#)
    return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).map { String(s[Range($0.range(at: 1), in: s)!]) }
}

var scalars = Set<UInt32>((0x20...0x7E).map { UInt32($0) })
for path in args.dropFirst(2) {
    guard let src = try? String(contentsOfFile: path, encoding: .utf8) else {
        FileHandle.standardError.write("讀不到 \(path)\n".data(using: .utf8)!)
        exit(1)
    }
    for lit in stringLiterals(src) { for u in lit.unicodeScalars where u.value > 0x7E { scalars.insert(u.value) } }
}
let codepoints = scalars.sorted()

// ---------------------------------------------------------------- 點陣化

struct Glyph { let cp: UInt32; let width: Int; let offset: Int }

func rasterize(height: Int, name: String, threshold: Double) -> (glyphs: [Glyph], bits: [UInt8]) {
    let fontName = name as CFString
    let probe = CTFontCreateWithName(fontName, 100, nil)
    guard CTFontCopyPostScriptName(probe) as String == name else { fatalError("找不到字型 \(name)") }  // 找不到會默默換成 Helvetica
    let unit = (CTFontGetAscent(probe) + CTFontGetDescent(probe)) / 100
    let font = CTFontCreateWithName(fontName, CGFloat(height) / unit, nil)
    let descent = CTFontGetDescent(font)
    var glyphs: [Glyph] = []
    var bits: [UInt8] = []
    for cp in codepoints {
        let str = String(Character(Unicode.Scalar(cp)!))
        let attr = NSAttributedString(string: str, attributes: [kCTFontAttributeName as NSAttributedString.Key: font])
        let line = CTLineCreateWithAttributedString(attr)  // 缺字時 CoreText 自動換備用字型（✓ ✕ ●）
        let advance = CTLineGetTypographicBounds(line, nil, nil, nil)
        let w = max(1, Int(advance.rounded()))
        let ctx = CGContext(data: nil, width: w, height: height, bitsPerComponent: 8, bytesPerRow: w,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: height))
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.textPosition = CGPoint(x: 0, y: descent)
        CTLineDraw(line, ctx)
        let px = ctx.data!.bindMemory(to: UInt8.self, capacity: w * height)
        let rowBytes = (w + 7) / 8
        glyphs.append(Glyph(cp: cp, width: w, offset: bits.count))
        for y in 0..<height {  // CGContext 的記憶體第 0 列就是影像最上面
            var row = [UInt8](repeating: 0, count: rowBytes)
            for x in 0..<w where Double(255 - px[y * w + x]) / 255 > threshold { row[x >> 3] |= 0x80 >> UInt8(x & 7) }
            bits += row
        }
    }
    return (glyphs, bits)
}

// ---------------------------------------------------------------- 輸出

var out = """
// 由 scripts/make-epd-font.swift 產生，請勿手改。字型：PingFang TC；\(codepoints.count) 個字。
#include "epd_font.h"


"""
for (h, name, th) in sizes {
    let (glyphs, bits) = rasterize(height: h, name: name, threshold: th)
    out += "static const uint8_t bits_\(h)[\(bits.count)] = {\n"
    for chunk in stride(from: 0, to: bits.count, by: 24) {
        out += "    " + bits[chunk..<min(chunk + 24, bits.count)].map { String(format: "0x%02x,", $0) }.joined() + "\n"
    }
    out += "};\n\nstatic const epd_glyph_t glyphs_\(h)[\(glyphs.count)] = {\n"
    for g in glyphs { out += "    {0x\(String(g.cp, radix: 16)), \(g.width), \(g.offset)},\n" }
    out += "};\n\nconst epd_font_t epd_font_\(h) = {\(h), \(glyphs.count), glyphs_\(h), bits_\(h)};\n\n"
}
try! out.write(toFile: args[1], atomically: true, encoding: .utf8)
print("epd_font：\(codepoints.count) 個字 × \(sizes.count) 種大小 → \(args[1])")
