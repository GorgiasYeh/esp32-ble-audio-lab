// swift-tools-version:5.10
import PackageDescription

// notes-cli：在 Mac 上跑「轉文字 →（之後）摘要」，App 用的是同一份 NotesKit（ADR 0016）。
let package = Package(
    name: "NotesCLI",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(path: "../../shared/BLEAudioKit"),
    ],
    targets: [
        .executableTarget(
            name: "NotesCLI",
            dependencies: [
                .product(name: "NotesKit", package: "BLEAudioKit"),
                .product(name: "BLEAudioKit", package: "BLEAudioKit"),
            ],
            path: "Sources/NotesCLI"
        ),
    ]
)
