// swift-tools-version:5.10
import PackageDescription

// 共用套件：協定、統計、傳輸層抽象（DeviceLink）、虛擬裝置。
// mac-sim、iOS App 與單元測試都用這一份。架構見 docs/decisions/0002-virtual-device-architecture.md
// NotesKit：轉文字與摘要（ADR 0016）。用到 iOS 26 / macOS 26 的 API 只標在那些型別上，
// 套件最低版本不變，mac-sim 等工具不受影響。
let package = Package(
    name: "BLEAudioKit",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        .library(name: "BLEAudioKit", targets: ["BLEAudioKit"]),
        .library(name: "NotesKit", targets: ["NotesKit"]),
    ],
    targets: [
        .target(name: "BLEAudioKit"),
        .target(name: "NotesKit", dependencies: ["BLEAudioKit"]),
        .testTarget(name: "BLEAudioKitTests", dependencies: ["BLEAudioKit"]),
        .testTarget(name: "NotesKitTests", dependencies: ["NotesKit"]),
    ]
)
