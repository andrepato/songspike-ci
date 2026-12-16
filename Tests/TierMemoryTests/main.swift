// TierMemoryTests — host tests for the Build 22 per-tier MLX cache
// ceiling (PlannerTier.mlxCacheLimitBytes), the Build 23 tier →
// DiT selection (PlannerTier.ditBits / turboRepoID / turboFolderName),
// and the Build 24 catalogue guarantees (engine/downloader path
// agreement + plan-coverage, against the REAL ModelBundles —
// extracted to ModelBundles.swift in Build 24 so this suite
// compiles it, following the Build 20 GemmaBundle precedent).
// Build 29 extends the catalogue pins: the int4 DiT is the split
// pair (ditRepoIDs / ditConditionsFolderName / ditDecoderFolderName),
// its planner is the bf16 0.6B lite (plannerBits nil, pin
// a79448e9…), and a Build 23–28 plan must NOT cover the new set.
//
// Why this exists: through Build 21 the engine adapter capped the
// MLX buffer cache at 1 GiB on every tier. The cache holds freed
// buffers that still count in the footprint; on the int4 phone
// tier (per-app limit ≈2,462 MB on the 4 GB iPhone 13) that
// allowance alone was ~40% of the budget, and a Build 20 run was
// jetsam-killed at the plan stage at 2,384 MB. Build 22 caps the
// phone tier at 128 MiB and keeps the measured 1 GiB on int8.
//
// Run:
//   swiftc Sources/SongSpikeApp/MusicEngine.swift \
//          Sources/SongSpikeApp/ModelBundles.swift \
//          Tests/TierMemoryTests/main.swift -o /tmp/TierMemoryTests \
//     && /tmp/TierMemoryTests

import Foundation

var failures = 0
var checks = 0
func expect(_ condition: Bool, _ label: String) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL: \(label)")
    }
}

// The phone tier's ceiling: 128 MiB, and provably a small fraction
// of the 4 GB phone's ≈2,462 MB per-app limit.
expect(PlannerTier.int4.mlxCacheLimitBytes == 128 << 20,
       "int4 cache limit is 128 MiB")
expect(Double(PlannerTier.int4.mlxCacheLimitBytes) < 0.06 * 2_462_000_000,
       "int4 cache limit is under 6% of the phone's per-app limit")

// The iPad tier keeps the value every engine measurement used.
expect(PlannerTier.int8.mlxCacheLimitBytes == 1 << 30,
       "int8 cache limit stays 1 GiB")

// The phone ceiling is strictly below the iPad one.
expect(PlannerTier.int4.mlxCacheLimitBytes < PlannerTier.int8.mlxCacheLimitBytes,
       "int4 limit < int8 limit")

// The quantisation contract the ceiling rides along with.
// Build 29: the int4 tier's planner is the bf16 0.6B lite bundle
// (no quantization block in its config), so its ask is nil — the
// engine loads it exactly as gated, no at-load conversion. The
// int8 tier's pre-quantised 1.7B still validates against 8.
expect(PlannerTier.int4.plannerBits == nil && PlannerTier.int8.plannerBits == 8,
       "planner bits (int4=nil for the bf16 lite planner, int8=8)")
expect(PlannerTier.int4.plannerRepoID == "mlx-community/ACE-Step-1.5-planner-0.6B-bf16",
       "int4 planner repo is the 0.6B lite planner")
expect(PlannerTier.int4.plannerFolderName == "ACE-Step-1.5-planner-0.6B-bf16",
       "int4 planner folder is the lite repo's last component (= ACEStepBundles.plannerLiteName)")
expect(PlannerTier.int8.plannerRepoID == "mlx-community/ACE-Step-1.5-planner-1.7B-8bit",
       "int8 planner repo stays the 1.7B int8")

// Build 23: tier → DiT selection. The phone tier asks for 4 bits
// and downloads the pre-quantised 4-bit DiT bundle produced for it;
// the iPad tier asks for nothing (nil) and keeps the upstream bf16
// turbo untouched. The folder is the repo ID's last component (the
// downloader's folder rule), which is what the engine adapter
// resolves under the models directory.
expect(PlannerTier.int4.ditBits == 4,
       "int4 tier asks the engine for a 4-bit DiT")
expect(PlannerTier.int8.ditBits == nil,
       "int8 tier asks for no DiT quantisation (bf16 as measured)")
expect(PlannerTier.int4.turboRepoID == "andrepato/ACE-Step-1.5-turbo-dit-4bit",
       "int4 turbo repo is the pre-quantised 4-bit DiT")
expect(PlannerTier.int4.turboFolderName == "ACE-Step-1.5-turbo-dit-4bit",
       "int4 turbo folder is its repo's last component")
expect(PlannerTier.int8.turboRepoID == "mlx-community/ACE-Step-1.5-turbo-bf16",
       "int8 turbo repo stays the upstream bf16")
expect(PlannerTier.int8.turboFolderName == "ACE-Step-1.5-turbo-bf16",
       "int8 turbo folder stays the bf16 repo's last component")
expect(PlannerTier.int4.turboFolderName != PlannerTier.int8.turboFolderName,
       "the two tiers' turbo bundles sit side by side, never aliased")

// Build 29: the int4 DiT is the SPLIT bundle. ditRepoIDs is the
// catalogue/engine source of truth: int4 carries the two halves
// (conditions + decoder, in download order), int8 the one whole
// bundle. The retired whole-bundle repo stays pinned as history
// (turboRepoID above) but must NOT be in the int4 catalogue.
expect(PlannerTier.int4.ditRepoIDs == [
    "andrepato/ACE-Step-1.5-turbo-dit-4bit-conditions",
    "andrepato/ACE-Step-1.5-turbo-dit-4bit-decoder",
], "int4 DiT repos are the split halves, conditions first")
expect(PlannerTier.int8.ditRepoIDs == ["mlx-community/ACE-Step-1.5-turbo-bf16"],
       "int8 DiT repos stay the one whole bf16 bundle")
expect(PlannerTier.int4.ditConditionsFolderName == "ACE-Step-1.5-turbo-dit-4bit-conditions",
       "conditions folder is its repo's last component")
expect(PlannerTier.int4.ditDecoderFolderName == "ACE-Step-1.5-turbo-dit-4bit-decoder",
       "decoder folder is its repo's last component")
expect(PlannerTier.ditConditionsRepoID == "andrepato/ACE-Step-1.5-turbo-dit-4bit-conditions"
       && PlannerTier.ditDecoderRepoID == "andrepato/ACE-Step-1.5-turbo-dit-4bit-decoder",
       "the split repo IDs are the pinned constants the catalogue and adapter share")

// Build 29: the lite planner pin — HEAD verified live against the
// HF API on 2026-12-17, asserted against the compiled catalogue.
expect(ModelBundles.revision(for: "mlx-community/ACE-Step-1.5-planner-0.6B-bf16")
        == "a79448e90aac930467b2626d694f18d7eef73d64",
       "the lite planner pin is the verified HEAD a79448e9…")

// Build 23 pin, updated in Build 24: ModelBundles moved to
// ModelBundles.swift, which this suite now compiles for real
// (below) — but revision(for:) is a switch over string literals,
// so the pin is still asserted against the REAL shipped source:
// the 4-bit repo's case must return the exact uploaded commit —
// the revision whose blobs were verified live against the
// staged bundle (model.safetensors 2,617,333,955 B, sha256
// f482564d…a4081fa). Run from the tree root, per the header's
// Run command.
let bundlesSource = (try? String(contentsOfFile:
    "Sources/SongSpikeApp/ModelBundles.swift", encoding: .utf8)) ?? ""
expect(bundlesSource.contains(
    "case \"andrepato/ACE-Step-1.5-turbo-dit-4bit\""),
    "ModelBundles has a pin case for the 4-bit DiT repo")
expect(bundlesSource.contains(
    "return \"93d7a28d274f8638435a94bceeec8470dd88839b\""),
    "the 4-bit DiT pin is the uploaded commit 93d7a28d…")
expect(ModelBundles.revision(for: "andrepato/ACE-Step-1.5-turbo-dit-4bit")
        == "93d7a28d274f8638435a94bceeec8470dd88839b",
    "the compiled catalogue returns the pinned 4-bit DiT commit")

// Build 24: path agreement. The engine adapter opens
// modelsDirectory/<tier folder>; the downloader writes
// ModelBundles.repoDirectory(repo). Through Build 23 the tier
// folder names were hand-maintained literals that happened to
// agree with the downloader's rule; Build 24 derives them from
// the repo IDs by that same rule. These checks pin the agreement
// for BOTH tiers and BOTH per-tier bundles, against the real
// compiled catalogue.
for tier in PlannerTier.allCases {
    // Build 29: the DiT side iterates ditRepoIDs (one whole bundle
    // or the two split halves); each catalogue entry's folder must
    // equal the name the engine adapter derives for it.
    let engineDiTFolders: [String] = tier == .int8
        ? [tier.turboFolderName]
        : [tier.ditConditionsFolderName, tier.ditDecoderFolderName]
    for (index, repoID) in tier.ditRepoIDs.enumerated() {
        let repo = ModelBundles.repos(for: tier).first { $0.repoID == repoID }!
        expect(repo.folderName == engineDiTFolders[index],
               "\(tier.rawValue) DiT repo \(repoID): catalogue folder == engine name")
        expect(ModelBundles.repoDirectory(repo).path
                == ModelBundles.modelsDirectory
                    .appendingPathComponent(engineDiTFolders[index]).path,
               "\(tier.rawValue) DiT repo \(repoID): downloader writes where the engine opens")
    }
    let plannerRepo = ModelBundles.repos(for: tier).first { $0.repoID == tier.plannerRepoID }!
    expect(plannerRepo.folderName == tier.plannerFolderName,
           "\(tier.rawValue) planner folder: catalogue rule == engine name")
    expect(ModelBundles.repoDirectory(plannerRepo).path
            == ModelBundles.modelsDirectory
                .appendingPathComponent(tier.plannerFolderName).path,
           "\(tier.rawValue) planner path: downloader writes where the engine opens")
}

// Build 24: catalogue coverage — the Build 23 death, pinned. A
// plan persisted by Build ≤22 names the OLD int4 repo set (bf16
// turbo); every file in it can be complete while the current
// catalogue's 4-bit turbo was never downloaded. Coverage must
// say so; the full current set must cover; the int8 catalogue is
// byte-for-byte the set every iPad measurement used.
let int4RepoIDs = ModelBundles.repos(for: .int4).map(\.repoID)
let int8RepoIDs = ModelBundles.repos(for: .int8).map(\.repoID)
// Build 29: the int4 catalogue is exactly the five repos — the
// two split halves, the lite planner, and the shared text
// encoder / VAE. The retired whole-bundle repo is NOT among them.
expect(int4RepoIDs == [
    "andrepato/ACE-Step-1.5-turbo-dit-4bit-conditions",
    "andrepato/ACE-Step-1.5-turbo-dit-4bit-decoder",
    "mlx-community/ACE-Step-1.5-planner-0.6B-bf16",
    "mlx-community/ACE-Step-1.5-text-encoder-bf16",
    "mlx-community/ACE-Step-1.5-vae-fp32",
], "int4 catalogue is the Build 29 set (split halves + lite planner)")
expect(int8RepoIDs == [
    "mlx-community/ACE-Step-1.5-turbo-bf16",
    "mlx-community/ACE-Step-1.5-planner-1.7B-8bit",
    "mlx-community/ACE-Step-1.5-text-encoder-bf16",
    "mlx-community/ACE-Step-1.5-vae-fp32",
], "int8 catalogue unchanged (the measured iPad set)")
let staleInt4Plan = [
    "mlx-community/ACE-Step-1.5-turbo-bf16",
    "mlx-community/ACE-Step-1.5-planner-1.7B-4bit",
    "mlx-community/ACE-Step-1.5-text-encoder-bf16",
    "mlx-community/ACE-Step-1.5-vae-fp32",
]
expect(!ModelBundles.planCoversCatalogue(plannedRepoIDs: staleInt4Plan, for: .int4),
       "a Build ≤22 int4 plan does NOT cover the Build 23+ catalogue")
expect(ModelBundles.planCoversCatalogue(plannedRepoIDs: int4RepoIDs, for: .int4),
       "the full int4 catalogue set covers int4")
// Build 29's own stale-plan pin (the Build 24 lesson, applied to
// this build): a plan persisted by Builds 23–28 names the whole
// 4-bit bundle + the 1.7B-4bit planner — every file complete —
// yet covers NOTHING of the split catalogue's DiT/planner, so
// completeness must say not-ready until the new set downloads.
let build28Int4Plan = [
    "andrepato/ACE-Step-1.5-turbo-dit-4bit",
    "mlx-community/ACE-Step-1.5-planner-1.7B-4bit",
    "mlx-community/ACE-Step-1.5-text-encoder-bf16",
    "mlx-community/ACE-Step-1.5-vae-fp32",
]
expect(!ModelBundles.planCoversCatalogue(plannedRepoIDs: build28Int4Plan, for: .int4),
       "a Build 23–28 int4 plan does NOT cover the Build 29 catalogue")
expect(ModelBundles.planCoversCatalogue(plannedRepoIDs: int8RepoIDs, for: .int8),
       "the full int8 catalogue set covers int8")
expect(!ModelBundles.planCoversCatalogue(plannedRepoIDs: int8RepoIDs, for: .int4),
       "the int8 plan does not cover int4 (different turbo + planner)")
expect(!ModelBundles.planCoversCatalogue(plannedRepoIDs: [], for: .int4),
       "an empty plan covers nothing")

print(failures == 0 ? "TierMemoryTests: ALL PASS (\(checks) checks)" : "TierMemoryTests: \(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
