// swift-tools-version:5.10
import Foundation
import PackageDescription

// 把 Info.plist 嵌進執行檔（__TEXT,__info_plist），macOS 才會顯示藍牙權限說明。
let infoPlist = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("Info.plist").path

let package = Package(
    name: "MacSim",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(path: "../shared/BLEAudioKit"),
    ],
    targets: [
        .executableTarget(
            name: "MacSim",
            dependencies: [.product(name: "BLEAudioKit", package: "BLEAudioKit")],
            path: "Sources/MacSim",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                              "-Xlinker", "__info_plist", "-Xlinker", infoPlist]),
            ]
        ),
    ]
)
