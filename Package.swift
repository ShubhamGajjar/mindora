// swift-tools-version: 6.2
// Mindora's Swift package: the four libraries the macOS app (Apps/macOS) is built from.
// docs/PLAN.md §4 says what belongs in each.
import PackageDescription

/// Swift 6 language mode everywhere, plus upcoming features that make
/// concurrency easier to follow and keep imports explicit.
let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
    name: "Mindora",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "MindoraCore", targets: ["MindoraCore"]),
        .library(name: "MindoraPlatform", targets: ["MindoraPlatform"]),
        .library(name: "MindoraEngine", targets: ["MindoraEngine"]),
        .library(name: "MindoraUI", targets: ["MindoraUI"]),
    ],
    dependencies: [
        // On-device speech: Parakeet ASR and Silero VAD on the Neural Engine (Apache-2.0).
        // Pinned exactly because 0.x releases change their API. ASR and VAD, plus the diarizer
        // for speaker names (M1.4); without the TTS and text-normalisation extras.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.7", traits: ["Diarizer"]),
        // SQLite store with migrations and FTS5 (MIT). Builds on Linux too.
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
        // One logging API for every layer (Apache-2.0); MindoraPlatform routes it to os.Logger.
        .package(url: "https://github.com/apple/swift-log.git", from: "1.18.0"),
    ],
    targets: [
        // The brain. Platform-neutral; scripts/check-core-imports.sh keeps it that way.
        .target(
            name: "MindoraCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift"), .product(name: "Logging", package: "swift-log")],
            swiftSettings: swiftSettings
        ),
        // macOS implementations of MindoraCore's Platform protocols.
        .target(
            name: "MindoraPlatform",
            dependencies: [
                "MindoraCore",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "Logging", package: "swift-log"),
            ],
            swiftSettings: swiftSettings
        ),
        // Runs inside the XPC helper: llama.cpp completions from M3.1 (MLX later).
        .target(name: "MindoraEngine", dependencies: ["MindoraCore", "llama"], swiftSettings: swiftSettings),
        // llama.cpp's C API (MIT) for autocomplete, M3.1: the official release xcframework (Metal built in),
        // pinned to b13368, the build behind tag v1.2.0. Only MindoraEngine links it, so it loads in the helper.
        .binaryTarget(
            name: "llama",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b13368/llama-b13368-xcframework.zip",
            checksum: "00ecc2c07b9f3c8fbbc428015e11757b431eec126ef8761b5f67dc18fa40fef6"
        ),
        // One Objective-C helper: catching the exceptions AVFAudio raises, which Swift can't.
        .target(name: "MindoraObjC"),
        // SwiftUI and AppKit surfaces, main-actor by default.
        .target(
            name: "MindoraUI",
            dependencies: ["MindoraCore", "MindoraObjC"],
            // Brand colours (Brand.xcassets) and the About window's wordmark font (OFL).
            resources: [.process("Resources")],
            swiftSettings: swiftSettings + [.defaultIsolation(MainActor.self)]
        ),

        .testTarget(name: "MindoraCoreTests", dependencies: ["MindoraCore"], swiftSettings: swiftSettings),
        .testTarget(
            name: "MindoraEngineTests",
            dependencies: ["MindoraCore", "MindoraEngine"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "MindoraPlatformTests",
            dependencies: ["MindoraCore", "MindoraPlatform"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "MindoraUITests",
            dependencies: ["MindoraCore", "MindoraEngine", "MindoraUI"],
            swiftSettings: swiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
