// 產生「耳語」App icon（方向 D：電子紙波形，ADR 0020）。
// 用法：swift tools/make-app-icon.swift ios/BLEAudioRx/Assets.xcassets/AppIcon.appiconset/AppIcon.png
// 設計稿座標是 128×128，輸出時放大 8 倍成 1024×1024；iOS 會自己裁圓角，所以這裡畫滿版方形、不留透明。
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.png"
let size = 1024
let k = CGFloat(size) / 128

func rgb(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}

let ink = rgb(0x2C2C2A)      // 電子紙的黑
let paper = rgb(0xF1EFE8)    // 電子紙的白（偏暖）
let body = rgb(0xD3D1C7)     // 外殼灰

let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
// 設計稿 y 往下，CoreGraphics y 往上：翻轉一次就能直接用設計稿座標。
ctx.translateBy(x: 0, y: CGFloat(size))
ctx.scaleBy(x: k, y: -k)

ctx.setFillColor(body)
ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 128))

// 螢幕：200×200 電子紙的比例是正方形
let screen = CGRect(x: 24, y: 24, width: 80, height: 80)
ctx.addPath(CGPath(roundedRect: screen, cornerWidth: 4, cornerHeight: 4, transform: nil))
ctx.setFillColor(paper)
ctx.setStrokeColor(ink)
ctx.setLineWidth(3)
ctx.drawPath(using: .fillStroke)

// 波形：中線 y=64，左高右低，像說話聲慢慢變小（耳語）
let bars: [(x: CGFloat, h: CGFloat)] = [(34, 8), (42, 24), (50, 40), (58, 20), (66, 32), (74, 16), (82, 8), (90, 4)]
ctx.setFillColor(ink)
for b in bars {
    ctx.fill(CGRect(x: b.x, y: 64 - b.h / 2, width: 4, height: b.h))
}

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out) (\(size)×\(size))")
