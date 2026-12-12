// TierMemoryTests — host tests for the Build 22 per-tier MLX cache
// ceiling (PlannerTier.mlxCacheLimitBytes).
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

print(failures == 0 ? "TierMemoryTests: ALL PASS (\(checks) checks)" : "TierMemoryTests: \(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
