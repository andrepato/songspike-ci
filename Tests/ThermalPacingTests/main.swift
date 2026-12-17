import Foundation

// Build 31 host tests: thermal pacing decisions, the decode
// footprint recorder, and the VAE decode window geometry.
//
// The evidence these answer: André's Build 30 iPhone 13 run died
// at DECODE after 199 s at thermal serious→serious, last recorded
// footprint 1,060 MB against a ≈2,462 MB limit. Build 31 treats
// (pacing) and measures (the decode curve) in one build; these
// tests pin the rules that keep both honest:
//
//  - pacing fires ONLY at ≥ serious, with the documented pause
//    lengths, the work floor between pauses, and sliced sleeps
//    that honour a stop — and a cool run is never delayed at all;
//  - pacing bookkeeping (events, totals, timeline) records what
//    actually slept, and a pacing pause is not an interruption
//    (nothing here touches the cancellation flag — the pacer has
//    no reference to it; the abort path is a return value the
//    adapter turns into the flag's own CancellationError);
//  - the decode recorder keeps the last 256 samples, closes
//    per-window peaks on beats, drops pre-decode samples, and
//    never fabricates a peak for a window it did not sample;
//  - the 128/32 decode windows keep the historical 192/64 core
//    stride and coverage — the geometry the output-equivalence
//    argument stands on.
//
// Run:
//   swiftc Sources/SongSpikeApp/ThermalPacing.swift \
//          vendor/mlx-ace-step-swift/Sources/ACEStepCore/VAE/DecodeWindowGeometry.swift \
//          Tests/ThermalPacingTests/main.swift -o /tmp/ThermalPacingTests \
//     && /tmp/ThermalPacingTests

var failures = 0
var checks = 0
func expect(_ condition: Bool, _ label: String) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL: \(label)")
    }
}

// MARK: - Fake clock + level for the pacer

final class FakeClock {
    var t = Date(timeIntervalSince1970: 1_000_000)
    func advance(_ seconds: TimeInterval) { t = t.addingTimeInterval(seconds) }
}

let clock = FakeClock()
var level: ThermalLevel = .nominal
var providerCalls = 0
let pacer = ThermalPacer(
    now: { clock.t },
    levelProvider: { providerCalls += 1; return level },
    sleeper: { clock.advance($0) })

// MARK: - A cool run is never delayed (the iPad contract)

pacer.noteStage("denoise")
expect(pacer.checkpoint(shouldAbort: { false }) == false,
       "nominal: checkpoint does not abort")
expect(pacer.pauseCount == 0 && pacer.totalPacedSeconds == 0,
       "nominal: no pause, no paced time")
level = .fair
clock.advance(1)
expect(pacer.checkpoint(shouldAbort: { false }) == false,
       "fair: still no pacing (below serious adds zero delay)")
expect(pacer.pauseCount == 0, "fair: no pause recorded")
expect(pacer.notesSummary == nil,
       "a run that never rose above fair has no thermal notes line (old notes byte-for-byte)")

// MARK: - Serious paces 2 s; the work floor spaces the pauses

level = .serious
clock.advance(1)  // expire the level cache
pacer.noteStage("denoise")
expect(pacer.checkpoint(shouldAbort: { false }) == false,
       "serious: a completed pause does not abort the run")
expect(pacer.pauseCount == 1, "serious: one pause recorded")
expect(pacer.events.first?.seconds == ThermalPacer.seriousPauseSeconds,
       "serious pause is the documented 2 s")
expect(pacer.events.first?.stage == "denoise",
       "the pause is attributed to the current stage")
expect(pacer.totalPacedSeconds == 2.0, "paced total = the slept 2 s")

// An immediate second checkpoint must NOT pace again — the
// engine checkpoints fire per token/step; without the floor a
// hot plan stage would stall on every call.
_ = pacer.checkpoint(shouldAbort: { false })
expect(pacer.pauseCount == 1,
       "the work floor (4 s) blocks an immediate second pause")

clock.advance(ThermalPacer.minimumWorkSecondsBetweenPauses)
_ = pacer.checkpoint(shouldAbort: { false })
expect(pacer.pauseCount == 2 && pacer.totalPacedSeconds == 4.0,
       "after 4 s of work the next serious checkpoint paces again")

// MARK: - Critical paces 5 s

level = .critical
clock.advance(ThermalPacer.minimumWorkSecondsBetweenPauses + 1)
_ = pacer.checkpoint(shouldAbort: { false })
expect(pacer.pauseCount == 3, "critical: a third pause")
expect(pacer.events.last?.seconds == ThermalPacer.criticalPauseSeconds,
       "critical pause is the documented 5 s")
expect(pacer.totalPacedSeconds == 9.0, "paced total accumulates 2 + 2 + 5")

// MARK: - The timeline records the run's thermal story

let timeline = pacer.timelineSummary
expect(timeline.hasPrefix("nominal"), "timeline starts at the first observed level")
expect(timeline.contains("→serious@"), "timeline records the rise to serious with its second")
expect(timeline.contains("→critical@"), "timeline records the rise to critical")
expect(timeline.contains("paced 9.0s in 3 pauses"), "timeline carries the pacing totals")
expect(pacer.notesSummary?.contains("peaked at critical") == true,
       "notes summary names the peak level")
expect(pacer.notesSummary?.contains("paced 9.0s in 3 pauses") == true,
       "notes summary carries the pacing totals")

// MARK: - A stop landing mid-pause aborts the sleep, sliced

let abortClock = FakeClock()
var abortLevel: ThermalLevel = .serious
let abortPacer = ThermalPacer(
    now: { abortClock.t },
    levelProvider: { abortLevel },
    sleeper: { abortClock.advance($0) })
var abortChecks = 0
let aborted = abortPacer.checkpoint(shouldAbort: {
    abortChecks += 1
    return abortChecks >= 2  // the stop lands during the first slice
})
expect(aborted, "a stop during a pause aborts the checkpoint (adapter throws)")
expect(abortPacer.totalPacedSeconds == ThermalPacer.sleepSliceSeconds,
       "the aborted pause slept only up to the slice boundary (0.25 s), not the full 2 s")
expect(abortPacer.pauseCount == 1,
       "the aborted pause is still a recorded pacing event (it shed the heat it shed)")

// MARK: - Level reads are cached (the checkpoint fires per token)

let cacheClock = FakeClock()
var cacheCalls = 0
let cachePacer = ThermalPacer(
    now: { cacheClock.t },
    levelProvider: { cacheCalls += 1; return ThermalLevel.nominal },
    sleeper: { cacheClock.advance($0) })
for _ in 0 ..< 20 {
    _ = cachePacer.checkpoint(shouldAbort: { false })
    cacheClock.advance(0.1)
}
expect(cacheCalls <= 6,
       "20 checkpoints over 2 s read the level a handful of times, not per token (got \(cacheCalls))")

// An unknown level (no Darwin reading) never paces.
let unknownPacer = ThermalPacer(
    now: { Date() },
    levelProvider: { .unknown },
    sleeper: { _ in })
expect(unknownPacer.checkpoint(shouldAbort: { false }) == false
       && unknownPacer.pauseCount == 0,
       "unknown level: never paces (fail-safe = old behaviour)")

// MARK: - Decode recorder: ring, windows, no fabrication

var script: [Double?] = []
var scriptIndex = 0
let recorder = DecodeCurveRecorder(footprintMB: {
    guard scriptIndex < script.count else { return nil }
    defer { scriptIndex += 1 }
    return script[scriptIndex]
})
func feed(_ values: [Double?]) {
    script = values
    scriptIndex = 0
    for _ in values { recorder.sampleOnce() }
}

// Samples before decode opens are the VAE load's tail — dropped.
feed([500, 600])
expect(recorder.snapshot().curveMB.isEmpty,
       "pre-decode samples are not recorded")

recorder.beginDecode()
feed([820, 905, 990])
recorder.noteWindowCompleted()
feed([1310, 1105])
var snap = recorder.snapshot()
expect(snap.curveMB == [820, 905, 990, 1310, 1105],
       "the curve accumulates across windows in order")
expect(snap.windowPeaksMB == [990],
       "the first window's peak closed on its beat")
expect(snap.peakMB == 1310, "the curve peak is the max sample")

// beginDecode while a window is open must NOT reset (the
// pipeline's first-window checkpoint fires before its beat).
recorder.beginDecode()
feed([700])
expect(recorder.snapshot().curveMB.count == 6,
       "a repeated beginDecode mid-decode keeps the curve")

// A window with no samples closes nothing — peaks are
// measurements, not interpolations.
recorder.noteWindowCompleted()          // closes window 2 (1310 peak)
let before = recorder.snapshot().windowPeaksMB
expect(before == [990, 1310], "window 2 closed with its own peak")
feed([700])
recorder.noteWindowCompleted()          // closes window 3 (700 peak)
expect(recorder.snapshot().windowPeaksMB == before + [700],
       "a sampled window closes with its own peak")
let emptyBefore = recorder.snapshot().windowPeaksMB
recorder.noteWindowCompleted()          // nothing sampled since
expect(recorder.snapshot().windowPeaksMB == emptyBefore,
       "a window with no samples fabricates no peak")

// Nil readings (sampler failure) are skipped, not zeroed in.
feed([nil, 640])
expect(recorder.snapshot().curveMB.last == 640,
       "nil footprint readings are skipped")

// Stop closes the open window and reports the record.
let stopped = recorder.stop()
expect(stopped.windowPeaksMB.last == 640,
       "stop() closes the final window's peak")
expect(stopped.peakMB == 1310, "the stopped record's peak is the run's decode peak")

// The ring holds the LAST 256 samples (≈51 s at 200 ms).
let big = DecodeCurveRecorder(footprintMB: { 42 })
big.beginDecode()
for _ in 0 ..< 300 { big.sampleOnce() }
expect(big.snapshot().curveMB.count == DecodeCurveRecorder.capacity,
       "the ring caps at its capacity")
_ = big.stop()

// MARK: - Decode window geometry (the equivalence contract)

let old = DecodeWindowGeometry.windows(frames: 1500, chunk: 192, overlap: 64)
let new = DecodeWindowGeometry.windows(frames: 1500, chunk: 128, overlap: 32)
expect(old.count == new.count,
       "128/32 and 192/64 give the same window count at 1,500 frames (same 64-frame stride)")
expect(zip(old, new).allSatisfy { $0.coreStart == $1.coreStart && $0.coreEnd == $1.coreEnd },
       "the kept cores are identical — only the window width shrank")
expect(new.allSatisfy { ($0.winEnd - $0.winStart) <= 128 },
       "no window exceeds the 128-frame ask")
expect(new.allSatisfy { $0.trimStartFrames == min(32, $0.coreStart) },
       "every window carries the full 32 frames of left context (or the true edge, when closer)")
expect(new.allSatisfy { $0.trimEndFrames == min(32, 1500 - $0.coreEnd) },
       "every window carries the full 32 frames of right context (or the true edge, when closer)")
expect(new.first?.trimStartFrames == 0 && new.last?.trimEndFrames == 0,
       "the sequence edges trim nothing (the true edge, as unchunked)")

// Coverage: cores tile [0, frames) exactly, for awkward lengths.
for frames in [1, 63, 64, 65, 128, 129, 1500, 1501, 4321] {
    let ws = DecodeWindowGeometry.windows(frames: frames, chunk: 128, overlap: 32)
    var covered = 0
    var ok = ws.first?.coreStart == 0 && ws.last?.coreEnd == frames
    for w in ws {
        ok = ok && w.coreStart == covered && w.coreEnd > w.coreStart
        ok = ok && w.winStart <= w.coreStart && w.winEnd >= w.coreEnd
        ok = ok && w.winStart >= 0 && w.winEnd <= frames
        covered = w.coreEnd
    }
    expect(ok && covered == frames, "cores tile \(frames) frames exactly")
}

// The stride floor and the single-shot case.
expect(DecodeWindowGeometry.effectiveChunk(chunk: 64, overlap: 32) == 65,
       "chunk ≤ 2·overlap is raised to a positive stride")
expect(DecodeWindowGeometry.windows(frames: 100, chunk: 128, overlap: 32).count == 1,
       "a sequence under one chunk is a single window")
expect(DecodeWindowGeometry.windows(frames: 0, chunk: 128, overlap: 32).isEmpty,
       "zero frames, zero windows")

print(failures == 0 ? "ALL PASS (\(checks) checks)" : "\(failures) FAILURES of \(checks)")
exit(failures == 0 ? 0 : 1)
