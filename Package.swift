// swift-tools-version: 6.0
import PackageDescription

// The app's SwiftPM product is `UtterApp`, not `Utter`: macOS volumes are case-insensitive by
// default, so binaries named `Utter` and `utter` would overwrite each other in .build.
// Utter.app ships it as Contents/MacOS/UtterApp (CFBundleExecutable); the display name stays Utter.
let package = Package(
    name: "Utter",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "UtterCore", targets: ["UtterCore"]),
        .executable(name: "UtterApp", targets: ["UtterApp"]),
        .executable(name: "utter", targets: ["utter"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        .package(url: "https://github.com/vapor/postgres-nio", .upToNextMinor(from: "1.33.0")),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk", .upToNextMinor(from: "0.12.1")),
        .package(url: "https://github.com/FluidInference/FluidAudio", .upToNextMinor(from: "0.18.7")),
    ],
    targets: [
        .target(
            name: "UtterCore",
            dependencies: [
                .product(name: "PostgresNIO", package: "postgres-nio"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "UtterApp",
            dependencies: ["UtterCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "utter",
            dependencies: [
                "UtterCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "MCP", package: "swift-sdk"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "UtterCoreTests",
            dependencies: ["UtterCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
