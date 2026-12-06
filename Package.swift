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
    // Build 14 (crash review #6): swift-transformers was
    // `from: "1.3.5"` — a floating range — and no app-level
    // Package.resolved was committed, so CI resolved fresh on
    // every build and "identical source" did not guarantee an
    // identical binary. It is now pinned EXACTLY, at 1.4.0 —
    // the version the Build 12 and Build 13 CI runs both
    // actually resolved (verified in their logs) — and the
    // generated Package.resolved is committed alongside.
    packageDependencies.append(
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"))
    // Build 14: mlx-swift as a DIRECT dependency (same URL and
    // exact 0.32.3 pin the vendored engine declares) so the app
    // target may import MLX itself — GemmaSongwriter's Build 14
    // error-protection wrap uses MLX's withError /
    // withErrorHandler, which Builds ≤ 13 only reached
    // transitively through ACEStepCore.
    packageDependencies.append(
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.32.3"))
    // NOTE (Build 9): swift-crypto arrives transitively via
    // swift-transformers' Hub target. Its platform-conditional
    // shim targets make xtool's app fabrication fail on planned-
    // but-unbuilt resource bundles; ci/xtool-build.sh handles that
    // generically, so no version pin is wanted here.
    appDependencies.append(contentsOf: [
        .product(name: "MLXLLM", package: "mlx-swift-lm"),
        .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
        .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
        .product(name: "Tokenizers", package: "swift-transformers"),
        // Build 14: direct MLX product for GemmaSongwriter's
        // error-protection wrap (see the dependency note above).
        .product(name: "MLX", package: "mlx-swift"),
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
