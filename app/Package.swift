// swift-tools-version:6.0
import Foundation
import PackageDescription

// Rust 引擎由 scripts/build-app.sh 先编译成 core/target/release/libgleam_core.a。
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let rustLib = root.appendingPathComponent("core/target/release").path

let package = Package(
    name: "Gleam",
    platforms: [.macOS(.v15)],
    targets: [
        .systemLibrary(name: "CGleamCore", path: "Sources/CGleamCore"),
        .executableTarget(
            name: "Gleam",
            dependencies: ["CGleamCore"],
            path: "Sources/Gleam",
            linkerSettings: [
                .unsafeFlags(["-L", rustLib]),
                .linkedLibrary("gleam_core"),
            ]
        ),
        // swift test --package-path app：只测不用开窗口的部分（文字、合计、解码），同样要先编译好 Rust 引擎
        .testTarget(name: "GleamTests", dependencies: ["Gleam"], path: "Tests/GleamTests"),
    ],
    swiftLanguageModes: [.v5]
)
