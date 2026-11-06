// 用 macOS 內建 PDFKit 把 PDF 每頁轉成 PNG，並輸出文字層（不需安裝 poppler）。
// 用法：swift scripts/pdf-render.swift <input.pdf> <輸出資料夾> [倍率，預設 4]
import AppKit
import PDFKit

let args = CommandLine.arguments
guard args.count >= 3, let doc = PDFDocument(url: URL(fileURLWithPath: args[1])) else {
    print("用法：swift scripts/pdf-render.swift <input.pdf> <out_dir> [scale]")
    exit(1)
}
let outDir = args[2]
let scale = CGFloat(Double(args.count > 3 ? args[3] : "4") ?? 4)
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

for i in 0..<doc.pageCount {
    guard let page = doc.page(at: i) else { continue }
    let box = page.bounds(for: .mediaBox)
    let w = Int(box.width * scale), h = Int(box.height * scale)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0),
          let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { continue }
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.scaleBy(x: scale, y: scale)
    page.draw(with: .mediaBox, to: ctx)
    let base = "\(outDir)/page\(i + 1)"
    try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: base + ".png"))
    try (page.string ?? "").write(toFile: base + ".txt", atomically: true, encoding: .utf8)
    print("\(base).png  \(w)x\(h)")
}
