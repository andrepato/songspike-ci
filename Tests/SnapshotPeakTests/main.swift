import Foundation

// Build 27 host tests for the run-in-progress snapshot's
// peak-hold record (RunInProgress.swift): the persisted snapshot
// must carry the highest 250 ms sample ever taken — merged from
// the view model's in-memory stage peaks at every write — not
// just the values that coincided with the old 1 Hz write ticks.
// The Build 26 iPhone 13 death at load-planner (sampled 1,834 MB
// against a ≈2,462 MB limit, 628 MB of apparent headroom) is the
// case this closes: a sub-second spike between writes left no
// trace, so the kill could only be inferred, never measured.
//
// RunInProgress.swift references MemorySampler (Darwin-only in
// the app), so this suite supplies a Foundation stand-in with
// the same API — the GemmaCatalogue stand-in precedent. The
// recorder itself is exercised end to end against a temp
// directory.
//
// Run:
//   swiftc Sources/SongSpikeApp/RunInProgress.swift \
//          Tests/SnapshotPeakTests/main.swift -o /tmp/SnapshotPeakTests \
//     && /tmp/SnapshotPeakTests

// MARK: - Stand-ins for the Darwin-only readouts

enum MemorySampler {
    static func footprintBytes() -> UInt64? { 500_000_000 }
    static func availableBytes() -> UInt64 { 1_962_000_000 }
    static func megabytes(_ bytes: UInt64) -> Double { Double(bytes) / 1_000_000 }
    /// Build 29 stand-in: the kernel peak the recorder persists at
    /// every write (the real one reads getrusage's ru_maxrss).
    static func kernelPeakFootprintBytes() -> UInt64? { 2_440_000_000 }
}

// MARK: - Harness

var failures = 0
var checks = 0
func expect(_ condition: Bool, _ label: String) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL: \(label)")
    }
}

func readSnapshot(_ url: URL) -> RunInProgressSnapshot? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(RunInProgressSnapshot.self, from: data)
}

let dir = FileManager.default.temporaryDirectory
    .appendingPathComponent("snapshot-peak-tests-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }

// MARK: - The merge: a 250 ms peak survives into the record

let recorder = RunInProgressRecorder(documentsDirectory: dir)
recorder.begin(tier: "int4", durationSeconds: 60, stage: "Writing song…")

// A load-stage write whose CURRENT footprint is unremarkable but
// whose in-memory stage peak caught the spike (the Build 26
// load-planner shape: last sample 1,834, spike above it).
recorder.update(stage: "load-planner", footprintMB: 1834, availableMB: 628,
                stagePeaks: ["load-planner": 2430, "Writing song…": 1500])
var snap = readSnapshot(recorder.url)
expect(snap != nil, "snapshot persisted and decodes")
expect(snap?.stage == "load-planner", "stage recorded")
expect(snap?.footprintMB == 1834, "current footprint is the last sample, not the peak")
expect(snap?.stagePeakMB["load-planner"] == 2430,
       "stage peak holds the 250 ms spike, not the write-tick value")
expect(snap?.stagePeakMB["Writing song…"] == 1500,
       "earlier stage peaks merge in too")
expect(snap?.peakFootprintMB == 2430,
       "peak-hold is the highest sample ever taken")

// MARK: - Build 29: the kernel peak + remaining headroom ride every write

expect(snap?.kernelPeakMB == 2440,
       "kernel peak persisted from the sampler (2,440 MB stand-in)")
expect(snap?.limitRemainingMB == 628,
       "limit-remaining persisted = the write's available memory")

// MARK: - Peak-hold never retreats

recorder.update(stage: "load-planner", footprintMB: 1200, availableMB: 1262,
                stagePeaks: ["load-planner": 1900])
snap = readSnapshot(recorder.url)
expect(snap?.footprintMB == 1200, "current footprint follows the latest sample down")
expect(snap?.stagePeakMB["load-planner"] == 2430,
       "a lower later peak never lowers the recorded stage peak")
expect(snap?.peakFootprintMB == 2430,
       "a lower later sample never lowers the peak-hold")

// A later, higher sample in a NEW stage raises the hold.
recorder.update(stage: "prefill", footprintMB: 2450, availableMB: 12)
snap = readSnapshot(recorder.url)
expect(snap?.peakFootprintMB == 2450, "a higher later sample raises the peak-hold")
expect(snap?.stagePeakMB["prefill"] == 2450, "the new stage's peak is recorded")

// MARK: - Default argument: old call sites keep working

recorder.update(stage: "plan", footprintMB: 2000, availableMB: 462)
snap = readSnapshot(recorder.url)
expect(snap?.stagePeakMB["plan"] == 2000,
       "update without stagePeaks still records the current stage's peak")
expect(snap?.peakFootprintMB == 2450, "peak-hold unchanged by a lower no-peaks update")

// MARK: - Build ≤26 leftovers still decode (no peak-hold field)

let legacyJSON = """
{
  "appState": "active",
  "availableMB": 628,
  "durationSeconds": 60,
  "footprintMB": 1834,
  "memoryLimitMB": 2462,
  "stage": "load-planner",
  "stagePeakMB": {"load-planner": 1834},
  "startedAt": "2026-12-13T20:47:18Z",
  "thermalState": "nominal",
  "tier": "int4",
  "updatedAt": "2026-12-13T20:47:54Z"
}
"""
let legacyDecoder = JSONDecoder()
legacyDecoder.dateDecodingStrategy = .iso8601
let legacy = try? legacyDecoder.decode(
    RunInProgressSnapshot.self, from: Data(legacyJSON.utf8))
expect(legacy != nil, "a Build 26 leftover (no peakFootprintMB) still decodes")
expect(legacy?.peakFootprintMB == nil,
       "a legacy leftover reports no peak-hold (nil, not a fabricated value)")
expect(legacy?.kernelPeakMB == nil && legacy?.limitRemainingMB == nil,
       "a legacy leftover reports no kernel peak / limit-remaining (nil, not fabricated)")
expect(legacy?.stagePeakMB["load-planner"] == 1834,
       "legacy per-stage peaks survive the decode")

// MARK: - Build 31: the decode curve + pacing merge into the snapshot
//
// The Build 30 decode death is the case: the process died inside a
// decode window and the leftover's last write (1,060 MB) could not
// say whether a window had spiked. From Build 31 the curve the
// engine beats delivered is merged at every write and persisted —
// the leftover carries the fatal window's own samples.

recorder.begin(tier: "int4", durationSeconds: 60, stage: "load-vae")
var merge = RunInProgressRecorder.DecodeThermalState()
merge.curveMB = [820, 905, 1310, 990]
merge.windowPeaksMB = [905]
merge.thermalPacedSeconds = 4.0
merge.thermalTimeline = "now serious; paced 4.0s so far"
recorder.update(stage: "decode", footprintMB: 990, availableMB: 1472,
                stagePeaks: ["decode": 1310], decodeThermal: merge)
snap = readSnapshot(recorder.url)
expect(snap?.decodeCurveMB == [820, 905, 1310, 990],
       "the decode curve persists into the snapshot")
expect(snap?.decodePeakMB == 1310,
       "the snapshot's decode peak derives from the curve")
expect(snap?.decodeWindowPeaksMB == [905],
       "completed window peaks persist")
expect(snap?.thermalPacedSeconds == 4.0 && snap?.thermalTimeline == "now serious; paced 4.0s so far",
       "pacing totals + timeline persist")

// A later write WITHOUT the bundle (the 1 Hz ticker between beats)
// must not erase the curve.
recorder.update(stage: "decode", footprintMB: 1000, availableMB: 1462)
snap = readSnapshot(recorder.url)
expect(snap?.decodeCurveMB == [820, 905, 1310, 990],
       "a bundle-less write keeps the persisted curve")
expect(snap?.thermalPacedSeconds == 4.0,
       "a bundle-less write keeps the pacing totals")

// A later beat with a longer curve replaces it (latest wins), and
// the peak follows the curve's maximum down OR up — it is the
// curve's own max, not a second peak-hold.
var merge2 = RunInProgressRecorder.DecodeThermalState()
merge2.curveMB = [820, 905, 1310, 990, 1105, 2460]
merge2.windowPeaksMB = [905, 1310]
recorder.update(stage: "decode", footprintMB: 1105, availableMB: 1357,
                decodeThermal: merge2)
snap = readSnapshot(recorder.url)
expect(snap?.decodeCurveMB?.count == 6 && snap?.decodePeakMB == 2460,
       "a longer later curve replaces and re-peaks (the transient shape)")
expect(snap?.decodeWindowPeaksMB == [905, 1310],
       "window peaks replace with the beat's list")
expect(legacy?.decodeCurveMB == nil && legacy?.thermalPacedSeconds == nil,
       "a legacy leftover reports no decode curve / pacing (nil, not fabricated)")

// MARK: - finish() removes the file (a clean end leaves no leftover)

recorder.finish()
expect(!FileManager.default.fileExists(atPath: recorder.url.path),
       "finish() deletes the snapshot file")

print(failures == 0 ? "ALL PASS (\(checks) checks)" : "\(failures) FAILURES of \(checks)")
exit(failures == 0 ? 0 : 1)
