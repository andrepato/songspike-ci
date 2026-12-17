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
// Build 30 adds the plan-reconciliation pins at the bottom: the
// plan-state structs + the pure plan logic moved to
// ModelBundles.swift, so André's exact Build 29 wedged state
// (39-file Build 23–28 plan, retired folders deleted) is exercised
// against the REAL reconciledPlan / nextIncompleteFile /
// remainingBytes the downloader now delegates to.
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

// MARK: - Build 30: plan reconciliation (André's exact Build 29 state)
//
// Build 29's wedge, pinned end to end. André's phone launched
// Build 29 with a plan persisted by Builds 23–28 — the retired
// whole-bundle turbo (7 files) + 1.7B-4bit planner (13) + text
// encoder (13) + VAE (6), every file marked complete — and
// ModelCleanup deleted the two retired folders. The repair scan
// invalidated the 20 retired files and started a repair run whose
// advance could never begin any of them. The fixtures below are
// the REAL file lists (names + byte sizes from the HF blobs API
// at the pinned revisions, 2026-12-17): the old plan sums to the
// screenshot's 39 files / 6,232,962,752 B exactly, and the kept
// text encoder + VAE to its 1.88 GB completed side.

func b30File(_ name: String, _ size: Int64, _ completed: Bool) -> FileDownloadState {
    var file = FileDownloadState(name: name, size: size)
    file.completed = completed
    if completed { file.bytesDownloaded = size }
    return file
}
func b30Repo(_ repoID: String, _ files: [(String, Int64)], _ completed: Bool) -> RepoDownloadState {
    RepoDownloadState(repoID: repoID, files: files.map { b30File($0.0, $0.1, completed) })
}
func b30Bytes(_ plan: TierDownloadState) -> Int64 {
    plan.repos.reduce(Int64(0)) { $0 + $1.files.reduce(Int64(0)) { $0 + $1.size } }
}
func b30Files(_ plan: TierDownloadState) -> Int {
    plan.repos.reduce(0) { $0 + $1.files.count }
}

let b30TurboFiles: [(String, Int64)] = [
    (".gitattributes", 1519), ("LICENSE", 1064), ("NOTICE", 1091),
    ("README.md", 2290), ("config.json", 2240),
    ("model.safetensors", 2_617_333_955), ("silence_latent.safetensors", 3_840_120),
]
let b30Planner17Files: [(String, Int64)] = [
    (".gitattributes", 1628), ("LICENSE", 1064), ("NOTICE", 1112),
    ("README.md", 4476), ("added_tokens.json", 2_217_787),
    ("chat_template.jinja", 4168), ("config.json", 1837),
    ("merges.txt", 1_671_853), ("model.safetensors", 1_682_718_701),
    ("special_tokens_map.json", 1_824_199), ("tokenizer.json", 24_321_939),
    ("tokenizer_config.json", 14_072_925), ("vocab.json", 2_776_833),
]
let b30TEFiles: [(String, Int64)] = [
    (".gitattributes", 1570), ("LICENSE", 1064), ("NOTICE", 1073),
    ("README.md", 3399), ("added_tokens.json", 707),
    ("chat_template.jinja", 4116), ("config.json", 1507),
    ("merges.txt", 1_671_853), ("model.safetensors", 1_191_588_280),
    ("special_tokens_map.json", 613), ("tokenizer.json", 11_423_705),
    ("tokenizer_config.json", 5404), ("vocab.json", 2_776_833),
]
let b30VAEFiles: [(String, Int64)] = [
    (".gitattributes", 1519), ("LICENSE", 1064), ("NOTICE", 1082),
    ("README.md", 3878), ("config.json", 668),
    ("model.safetensors", 674_673_616),
]
let b30ConditionsFiles: [(String, Int64)] = [
    (".gitattributes", 1519), ("LICENSE", 1064), ("NOTICE", 1091),
    ("README.md", 2290), ("config.json", 2240),
    ("model.safetensors", 1_426_833_681), ("silence_latent.safetensors", 3_840_120),
]
let b30DecoderFiles: [(String, Int64)] = [
    (".gitattributes", 1519), ("LICENSE", 1064), ("NOTICE", 1091),
    ("README.md", 1982), ("config.json", 2240),
    ("model.safetensors", 980_483_999),
]
let b30Planner06Files: [(String, Int64)] = [
    (".gitattributes", 1628), ("LICENSE", 1064), ("NOTICE", 1174),
    ("README.md", 3537), ("added_tokens.json", 2_217_787),
    ("chat_template.jinja", 4168), ("config.json", 1532),
    ("merges.txt", 1_671_853), ("model.safetensors", 1_325_804_056),
    ("special_tokens_map.json", 1_824_199), ("tokenizer.json", 24_321_939),
    ("tokenizer_config.json", 14_072_925), ("vocab.json", 2_776_833),
]

// The plan as Build 29 found it on André's phone: the Build 23–28
// catalogue, every file complete (that is why restore() resumed
// nothing and the scan was the only actor).
let b30AndrePlan = TierDownloadState(repos: [
    b30Repo("andrepato/ACE-Step-1.5-turbo-dit-4bit", b30TurboFiles, true),
    b30Repo("mlx-community/ACE-Step-1.5-planner-1.7B-4bit", b30Planner17Files, true),
    b30Repo("mlx-community/ACE-Step-1.5-text-encoder-bf16", b30TEFiles, true),
    b30Repo("mlx-community/ACE-Step-1.5-vae-fp32", b30VAEFiles, true),
])
expect(b30Files(b30AndrePlan) == 39 && b30Bytes(b30AndrePlan) == 6_232_962_752,
       "Build 30 fixture: André's plan is the screenshot's 39 files / 6.23 GB")

// Reconciliation: the retired repos are dropped; the two catalogue
// repos that survive — text encoder + VAE, his good 1.88 GB — are
// kept exactly as persisted.
let b30Reconciled = ModelBundles.reconciledPlan(b30AndrePlan, for: .int4)
expect(b30Reconciled.repos.map(\.repoID) == [
    "mlx-community/ACE-Step-1.5-text-encoder-bf16",
    "mlx-community/ACE-Step-1.5-vae-fp32",
], "Build 30: reconcile drops the retired turbo + 1.7B planner, keeps TE + VAE")
expect(b30Files(b30Reconciled) == 19 && b30Bytes(b30Reconciled) == 1_882_161_951,
       "Build 30: the kept side is his 19 files / 1.88 GB, untouched")
expect(b30Reconciled.repos.allSatisfy { $0.files.allSatisfy { $0.completed } },
       "Build 30: TE + VAE stay complete through reconciliation")
expect(ModelBundles.reconciledPlan(b30Reconciled, for: .int4).repos.map(\.repoID)
        == b30Reconciled.repos.map(\.repoID),
       "Build 30: reconciliation is idempotent")

// The advance classification over the merely-reconciled plan is
// the GAP — no next file, no hash outstanding, no coverage — the
// state Build 29 idled in and Build 30's advance/watchdog now
// resolve by name (refresh, else planOutOfDate). It must NOT
// classify as finished.
expect(ModelBundles.nextIncompleteFile(in: b30Reconciled, for: .int4) == nil
       && !ModelBundles.planHasPendingValidation(b30Reconciled, for: .int4)
       && !ModelBundles.planCoversCatalogue(
            plannedRepoIDs: b30Reconciled.repos.map(\.repoID), for: .int4),
       "Build 30: reconciled-only plan classifies as the plan gap, never as finished")
expect(ModelBundles.remainingBytes(in: b30Reconciled, for: .int4) == 0,
       "Build 30: nothing remains over the kept repos")

// The phantom budget, pinned: even WITHOUT pruning, the post-scan
// shape (retired files invalidated → incomplete) can never be
// budgeted again — remainingBytes reads catalogue repos only.
var b30PostScan = b30AndrePlan
for repoIndex in b30PostScan.repos.indices
where b30PostScan.repos[repoIndex].repoID.contains("turbo-dit-4bit")
    || b30PostScan.repos[repoIndex].repoID.contains("planner-1.7B") {
    for fileIndex in b30PostScan.repos[repoIndex].files.indices {
        b30PostScan.repos[repoIndex].files[fileIndex].completed = false
        b30PostScan.repos[repoIndex].files[fileIndex].bytesDownloaded = 0
    }
}
expect(ModelBundles.remainingBytes(in: b30PostScan, for: .int4) == 0,
       "Build 30: a retired repo's invalidated files budget 0 bytes, pruned or not")

// The refresh merge (what buildPlan stores after fetching the new
// repos' file lists): the plan now covers the catalogue, totals
// are the real Build 29 set, and the gate passes on André's
// 5.78 GB free with the app's 512 MiB safety margin
// (ModelDownloader.spaceSafetyMargin, mirrored here — the
// downloader itself does not compile on the host).
var b30Merged = b30Reconciled
b30Merged.repos.append(b30Repo(
    "andrepato/ACE-Step-1.5-turbo-dit-4bit-conditions", b30ConditionsFiles, false))
b30Merged.repos.append(b30Repo(
    "andrepato/ACE-Step-1.5-turbo-dit-4bit-decoder", b30DecoderFiles, false))
b30Merged.repos.append(b30Repo(
    "mlx-community/ACE-Step-1.5-planner-0.6B-bf16", b30Planner06Files, false))
expect(ModelBundles.planCoversCatalogue(
        plannedRepoIDs: b30Merged.repos.map(\.repoID), for: .int4),
       "Build 30: the refreshed plan covers the Build 29 catalogue")
expect(b30Files(b30Merged) == 45 && b30Bytes(b30Merged) == 5_666_038_546,
       "Build 30: refreshed totals are the real 45 files / 5.67 GB catalogue")
let b30Remaining = ModelBundles.remainingBytes(in: b30Merged, for: .int4)
expect(b30Remaining == 3_783_876_595,
       "Build 30: remaining after reconciliation is the real ≈3.78 GB of new bundles")
expect(b30Remaining + 512 * 1024 * 1024 <= 5_780_000_000,
       "Build 30: the space gate passes against André's 5.78 GB free")

// The wedge regression: a repair run's advance over the
// reconciled + refreshed plan ALWAYS has a next file or finishes.
// Simulate the advance faithfully — take the pure next file, mark
// it landed-complete, repeat — and require a file at every step
// until the plan classifies as finished.
var b30RunPlan = b30Merged
var b30Steps = 0
while let next = ModelBundles.nextIncompleteFile(in: b30RunPlan, for: .int4) {
    b30Steps += 1
    let repoIndex = b30RunPlan.repos.firstIndex { $0.repoID == next.repoID }!
    let fileIndex = b30RunPlan.repos[repoIndex].files.firstIndex { $0.name == next.fileName }!
    b30RunPlan.repos[repoIndex].files[fileIndex].completed = true
    b30RunPlan.repos[repoIndex].files[fileIndex].bytesDownloaded =
        b30RunPlan.repos[repoIndex].files[fileIndex].size
    expect(b30Steps <= 26, "Build 30: the simulated advance terminates")
}
expect(b30Steps == 26,
       "Build 30: the advance finds all 26 new files, one by one (7 + 6 + 13)")
expect(ModelBundles.nextIncompleteFile(in: b30RunPlan, for: .int4) == nil
       && ModelBundles.planCoversCatalogue(
            plannedRepoIDs: b30RunPlan.repos.map(\.repoID), for: .int4)
       && !ModelBundles.planHasPendingValidation(b30RunPlan, for: .int4)
       && ModelBundles.remainingBytes(in: b30RunPlan, for: .int4) == 0,
       "Build 30: after the last file the plan classifies as finished — no third state")

// The first file the advance picks is the conditions half's first
// file — the run André's phone could never start in Build 29.
let b30First = ModelBundles.nextIncompleteFile(in: b30Merged, for: .int4)
expect(b30First?.repoID == "andrepato/ACE-Step-1.5-turbo-dit-4bit-conditions"
       && b30First?.fileName == ".gitattributes",
       "Build 30: the advance's first pick is the conditions repo's first file")

// Partial progress in a kept repo survives reconciliation
// byte-for-byte (flags and byte counts), not just completeness.
var b30Partial = TierDownloadState(repos: [
    b30Repo("mlx-community/ACE-Step-1.5-vae-fp32", b30VAEFiles, true),
    b30Repo("andrepato/ACE-Step-1.5-turbo-dit-4bit", b30TurboFiles, true),
])
b30Partial.repos[0].files[5].completed = false
b30Partial.repos[0].files[5].bytesDownloaded = 123_456_789
let b30PartialReconciled = ModelBundles.reconciledPlan(b30Partial, for: .int4)
expect(b30PartialReconciled.repos.count == 1
       && b30PartialReconciled.repos[0].files[5].completed == false
       && b30PartialReconciled.repos[0].files[5].bytesDownloaded == 123_456_789
       && ModelBundles.remainingBytes(in: b30PartialReconciled, for: .int4)
            == 674_673_616 - 123_456_789,
       "Build 30: a kept repo's partial file keeps its exact state and remaining bytes")

// iPad regression: an int8 plan naming exactly the int8 catalogue
// reconciles to itself — same repos, same order, still complete,
// classified finished. (Synthetic small file lists: only the repo
// set and states are under test here.)
let b30Int8Plan = TierDownloadState(repos: [
    b30Repo("mlx-community/ACE-Step-1.5-turbo-bf16",
            [("config.json", 2240), ("model.safetensors", 4_787_825_596)], true),
    b30Repo("mlx-community/ACE-Step-1.5-planner-1.7B-8bit",
            [("config.json", 1837), ("model.safetensors", 3_380_000_000)], true),
    b30Repo("mlx-community/ACE-Step-1.5-text-encoder-bf16", b30TEFiles, true),
    b30Repo("mlx-community/ACE-Step-1.5-vae-fp32", b30VAEFiles, true),
])
let b30Int8Reconciled = ModelBundles.reconciledPlan(b30Int8Plan, for: .int8)
expect(b30Int8Reconciled.repos.map(\.repoID) == b30Int8Plan.repos.map(\.repoID)
       && ModelBundles.planCoversCatalogue(
            plannedRepoIDs: b30Int8Reconciled.repos.map(\.repoID), for: .int8)
       && ModelBundles.nextIncompleteFile(in: b30Int8Reconciled, for: .int8) == nil
       && ModelBundles.remainingBytes(in: b30Int8Reconciled, for: .int8) == 0,
       "Build 30: the int8 (iPad) plan reconciles to itself, complete")

print(failures == 0 ? "TierMemoryTests: ALL PASS (\(checks) checks)" : "TierMemoryTests: \(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
