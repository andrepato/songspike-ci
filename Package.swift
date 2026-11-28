// swift-tools-version: 6.2

import Foundation
import PackageDescription

/// The ACE-Step engine dependency is opt-in via the environment, following
/// the Perotta MLX pattern (PEROTTA_WITH_MLX): without SONGSPIKE_WITH_ACE=1
/// the manifest never resolves the engine package, so the shell builds and
/// the app runs with the engine adapter in its not-integrated state.
/// Verified 2026-11-16 against the cloned engine manifest: the product
/// `ACEStepCore` exists in package `mlx-ace-step-swift` (tools 6.2 —
/// hence this manifest's tools version), and ACEStepCore depends only on
/// mlx-swift products (MLX / MLXNN / MLXFast / MLXRandom).
let withACE = ProcessInfo.processInfo.environment["SONGSPIKE_WITH_ACE"] != nil

var packageDependencies: [Package.Dependency] = []
var appDependencies: [Target.Dependency] = []

if withACE {
    // Local vendored copy (vendor/mlx-ace-step-swift, = upstream v0.3.0
    // @ fc9e4be) instead of the remote package: upstream's manifest
    // declares macOS only, and SwiftPM then floors its targets at an
    // implicit iOS 15.0 — below mlx-swift's iOS 17 minimum, which fails
    // build planning for any iOS consumer. The vendored manifest adds
    // .iOS(.v17); no engine source is modified. (Found at the first
    // engine-linked build, 2026-11-16.)
    packageDependencies.append(
        .package(path: "vendor/mlx-ace-step-swift"))
    appDependencies.append(
        // Product name verified in the engine's Package.swift (2026-11-16).
        .product(name: "ACEStepCore", package: "mlx-ace-step-swift"))
    // Build 9: the Gemma songwriting stack (mlx-swift-lm). Version
    // compatibility verified 2026-11-28 against the 3.32.3 tag's own
    // manifest: mlx-swift-lm 3.32.3 requires mlx-swift
    // .upToNextMinor(from: "0.32.3"), which the vendored engine's
    // EXACT 0.32.3 pin satisfies — the pin is untouched. The trait
    // must be named explicitly (the Perotta/101.ai lesson): without
    // it SwiftPM resolves the package with its Hugging Face macros
    // disabled. swift-transformers is a direct dependency because
    // the #huggingFaceTokenizerLoader() macro expands to Tokenizers
    // code in this target.
    packageDependencies.append(
        .package(
            url: "https://github.com/ml-explore/mlx-swift-lm.git", exact: "3.32.3",
            traits: ["FoundationModelsIntegration"]))
    packageDependencies.append(
        .package(url: "https://github.com/huggingface/swift-transformers.git", from: "1.3.5"))
    // Build 9 CI fix: swift-transformers allows swift-crypto <5.0.0,
    // so resolution picked 4.x — whose CXKCPShims target is
    // platform-conditional (never built for iOS) yet still gets a
    // planned PrivacyInfo resource bundle, and xtool hard-fails
    // opening the missing swift-crypto_CXKCPShims.bundle after
    // linking (CI run 46171213903). The 3.x line has no CXKCPShims
    // target; pin resolution to it.
    packageDependencies.append(
        .package(url: "https://github.com/apple/swift-crypto.git", .upToNextMajor(from: "3.0.0")))
    appDependencies.append(contentsOf: [
        .product(name: "MLXLLM", package: "mlx-swift-lm"),
        .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
        .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
        .product(name: "Tokenizers", package: "swift-transformers"),
    ])
}

let package = Package(
    name: "SongSpike",
    platforms: [
        // The engine manifest declares only .macOS(.v26); it states no
        // iOS floor (ENGINE-NOTES.md #6). MLX Swift's general floor is
        // iOS 17; André's test devices run iOS 26/27.
        // FLOOR RAISED 17 -> 26 after the first upload was rejected with
        // ASC error 90725 ("built with the iOS 17.0 SDK"): xtool/SwiftPM
        // stamps LC_BUILD_VERSION sdk from this declared floor, and
        // Apple requires sdk >= 26 for uploads. The spike only targets
        // André's iOS 27 devices, so the higher floor costs nothing.
        .iOS("26.0"),
    ],
    products: [
        // xtool builds apps from a library product (same layout as
        // Perotta/101.ai): no .executable product; the @main lives in
        // SongSpikeApp.swift inside the library target.
        .library(name: "SongSpikeApp", targets: ["SongSpikeApp"]),
    ],
    dependencies: packageDependencies,
    targets: [
        .target(
            name: "SongSpikeApp",
            dependencies: appDependencies,
            path: "Sources/SongSpikeApp"
        ),
    ]
)
