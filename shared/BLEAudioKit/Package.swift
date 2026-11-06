// swift-tools-version:5.10
import PackageDescription

// 共用套件：協定、統計、傳輸層抽象（DeviceLink）、虛擬裝置。
// mac-sim、iOS App 與單元測試都用這一份。架構見 docs/decisions/0002-virtual-device-architecture.md
let package = Package(
    name: "BLEAudioKit",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        .library(name: "BLEAudioKit", targets: ["BLEAudioKit"]),
    ],
    targets: [
        .target(name: "BLEAudioKit"),
        .testTarget(name: "BLEAudioKitTests", dependencies: ["BLEAudioKit"]),
    ]
)
