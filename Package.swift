// swift-tools-version: 6.0
import PackageDescription

// The app's SwiftPM product is `UtterApp`, not `Utter`: macOS volumes are case-insensitive by
// default, so binaries named `Utter` and `utter` would overwrite each other in .build.
// Utter.app ships it as Contents/MacOS/UtterApp (CFBundleExecutable); the display name stays Utter.

// whisper.cpp + ggml, vendored in Sources/CWhisper (see its README): CPU, BLAS (Accelerate) and Metal
// backends, Metal kernels embedded as source, so plain `swift build` works without CMake or Xcode.
// The defines mirror whisper.cpp's CMake build for this configuration.
let whisperHeaderPaths = ["ggml/src", "ggml/src/ggml-cpu", "whisper"]
let whisperDefines: [(String, String?)] = [
    ("GGML_USE_CPU", nil), ("GGML_USE_METAL", nil), ("GGML_USE_BLAS", nil), ("GGML_METAL_EMBED_LIBRARY", nil),
    ("GGML_USE_ACCELERATE", nil), ("GGML_BLAS_USE_ACCELERATE", nil), ("ACCELERATE_NEW_LAPACK", nil),
    ("ACCELERATE_LAPACK_ILP64", nil), ("GGML_USE_LLAMAFILE", nil), ("GGML_SCHED_MAX_COPIES", "4"),
    ("_XOPEN_SOURCE", "600"), ("_DARWIN_C_SOURCE", nil), ("NDEBUG", nil), ("WHISPER_VERSION", "\"1.9.6\""),
]
// -O3 in debug builds too (decoding at -O0 is far too slow to use); ggml's Objective-C does manual
// retain/release, so no ARC; -w because upstream warnings are not ours to fix.
let whisperFlags = ["-O3", "-fno-objc-arc", "-w"]
// Built up in steps: one long `+` chain inside Package(...) times out the manifest type-checker.
let whisperHeaders: [CSetting] = whisperHeaderPaths.map { .headerSearchPath($0) }
let whisperDefs: [CSetting] = whisperDefines.map { .define($0.0, to: $0.1) }
let whisperCSettings: [CSetting] = whisperHeaders + whisperDefs + [.unsafeFlags(whisperFlags)]
let whisperCxxHeaders: [CXXSetting] = whisperHeaderPaths.map { .headerSearchPath($0) }
let whisperCxxDefs: [CXXSetting] = whisperDefines.map { .define($0.0, to: $0.1) }
let whisperCxxSettings: [CXXSetting] = whisperCxxHeaders + whisperCxxDefs + [.unsafeFlags(whisperFlags)]

let package = Package(
    name: "Utter",
    platforms: [.macOS(.v15)],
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
        // Phonon-2 on the Neural Engine. Its decoder is a static library (PhononTDT.xcframework),
        // linked into the executables, so there is no framework to embed or sign.
        .package(url: "https://github.com/fermionresearch/phonon-coreml", exact: "1.1.2"),
    ],
    targets: [
        .target(
            name: "CWhisper",
            exclude: ["LICENSE", "README.md", "vendor.py"],
            cSettings: whisperCSettings,
            cxxSettings: whisperCxxSettings,
            linkerSettings: [
                .linkedFramework("Accelerate"), .linkedFramework("Metal"), .linkedFramework("MetalKit"),
                .linkedFramework("Foundation"),
            ]
        ),
        .target(
            name: "UtterCore",
            dependencies: [
                "CWhisper",
                .product(name: "PostgresNIO", package: "postgres-nio"),
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "PhononCoreML", package: "phonon-coreml"),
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
        // CLI argument parsing, --json shapes and an `utter mcp` round trip (cli worker).
        .testTarget(
            name: "UtterCLITests",
            dependencies: ["utter", "UtterCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ],
    cxxLanguageStandard: .cxx17
)
