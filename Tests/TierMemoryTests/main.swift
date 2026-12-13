// TierMemoryTests — host tests for the Build 22 per-tier MLX cache
// ceiling (PlannerTier.mlxCacheLimitBytes) and the Build 23 tier →
// DiT selection (PlannerTier.ditBits / turboRepoID / turboFolderName).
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

// The quantisation contract the ceiling rides along with is
// unchanged (Build 22 touches memory policy, not the tiers' models).
expect(PlannerTier.int4.plannerBits == 4 && PlannerTier.int8.plannerBits == 8,
       "planner bits unchanged (int4=4, int8=8)")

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

// Build 23 pin: ModelBundles.revision(for:) lives in
// ModelDownloader.swift, which cannot compile on this host (it
// carries the URLSession machinery — the same reason the
// GemmaCatalogue suite uses a stand-in). So this check reads the
// REAL shipped source and asserts the 4-bit repo's case returns
// the exact uploaded commit — the revision whose blobs were
// verified live against the staged bundle (model.safetensors
// 2,617,333,955 B, sha256 f482564d…a4081fa). Run from the tree
// root, per the header's Run command.
let downloaderSource = (try? String(contentsOfFile:
    "Sources/SongSpikeApp/ModelDownloader.swift", encoding: .utf8)) ?? ""
expect(downloaderSource.contains(
    "case \"andrepato/ACE-Step-1.5-turbo-dit-4bit\""),
    "ModelBundles has a pin case for the 4-bit DiT repo")
expect(downloaderSource.contains(
    "return \"93d7a28d274f8638435a94bceeec8470dd88839b\""),
    "the 4-bit DiT pin is the uploaded commit 93d7a28d…")

print(failures == 0 ? "TierMemoryTests: ALL PASS (\(checks) checks)" : "TierMemoryTests: \(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
