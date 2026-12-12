import Foundation

// Build 21 host tests for the stop-provenance work: the
// labelling that turns a recorded RunStopSource into the run
// row's outcome + note, the CancellationFlag's provenance
// capture (first stop wins, recorded atomically with the bit),
// and the InterruptionRecord store (round-trip, persistence,
// human-readable summaries).
//
// Why these exist: Build 20's run #4 stopped at 57 s and was
// logged "Cancelled from the UI" although André had not
// cancelled it — the label was assigned by elimination from an
// anonymous flag, so no test and no record could contradict
// it. These tests pin the opposite contract: every label
// derives from a recorded source, and an unrecorded stop is
// NEVER written up as a user cancel.
//
// Compiled on the host against the app sources
// (MusicEngine.swift — pure Foundation, hosts the flag and the
// labelling — and InterruptionDiagnostics.swift).
// Run: swiftc Sources/SongSpikeApp/MusicEngine.swift \
//        Sources/SongSpikeApp/InterruptionDiagnostics.swift \
//        Tests/InterruptionDiagnosticsTests/main.swift \
//        -o /tmp/interruption-tests && /tmp/interruption-tests

var failures = 0
func check(_ condition: Bool, _ label: String) {
    if condition {
        print("PASS: \(label)")
    } else {
        print("FAIL: \(label)")
        failures += 1
    }
}

// MARK: - Labelling: every source maps to its truthful note + outcome

let createNote = RunStopLabelling.measurementNote(for: .userCancelCreate)
check(createNote.contains("Cancelled by the user") && createNote.contains("Create tab"),
      "note: Create-tab cancel names the user and the surface")
check(RunStopLabelling.outcome(for: .userCancelCreate) == "cancelled",
      "outcome: Create-tab cancel is 'cancelled'")

let bannerNote = RunStopLabelling.measurementNote(for: .userCancelBanner)
check(bannerNote.contains("Cancelled by the user") && bannerNote.contains("run banner"),
      "note: banner cancel names the user and the banner")
check(RunStopLabelling.outcome(for: .userCancelBanner) == "cancelled",
      "outcome: banner cancel is 'cancelled'")

let backgroundNote = RunStopLabelling.measurementNote(for: .backgroundStop)
check(backgroundNote.contains("entered background"),
      "note: background stop says the app entered background")
check(!backgroundNote.contains("Cancelled by the user"),
      "note: background stop never claims a user cancel")
check(RunStopLabelling.outcome(for: .backgroundStop) == "interrupted",
      "outcome: background stop is 'interrupted', not 'cancelled'")

let unrecordedNote = RunStopLabelling.measurementNote(for: .unrecorded)
check(unrecordedNote.contains("NOT labelled a user cancel"),
      "note: unrecorded stop explicitly refuses the user-cancel label")
check(!unrecordedNote.contains("Cancelled from the UI"),
      "note: the Build 20 elimination label is gone")
check(RunStopLabelling.outcome(for: .unrecorded) == "interrupted",
      "outcome: unrecorded stop is 'interrupted', not 'cancelled'")

check(RunStopSource.userCancelCreate.kindLabel == "User-cancelled"
      && RunStopSource.userCancelBanner.kindLabel == "User-cancelled",
      "kindLabel: both confirmed buttons are user cancels")
check(RunStopSource.backgroundStop.kindLabel.hasPrefix("Interrupted"),
      "kindLabel: background stop is an interruption")
check(RunStopSource.unrecorded.kindLabel.contains("not recorded"),
      "kindLabel: unrecorded says so")

// MARK: - Flag provenance: recorded with the bit, first stop wins

let flag = CancellationFlag()
check(!flag.isCancelled && flag.recordedStopSource == .unrecorded && flag.recordedStopDate == nil,
      "flag: fresh flag is unset with no recorded stop")
flag.cancel(source: .userCancelCreate)
check(flag.isCancelled, "flag: cancel sets the bit")
check(flag.recordedStopSource == .userCancelCreate && flag.recordedStopDate != nil,
      "flag: cancel records its source and time")
flag.requestBackgroundStop()
check(flag.recordedStopSource == .userCancelCreate,
      "flag: first stop wins — a later background request does not rewrite the source")
flag.reset()
check(!flag.isCancelled && flag.recordedStopSource == .unrecorded && flag.recordedStopDate == nil,
      "flag: reset clears bit, source and time")
flag.requestBackgroundStop()
check(flag.isCancelled && flag.isBackgroundStopRequested,
      "flag: background stop sets the bit")
check(flag.recordedStopSource == .backgroundStop && flag.recordedStopDate != nil,
      "flag: background stop records .backgroundStop")
flag.cancel(source: .userCancelBanner)
check(flag.recordedStopSource == .backgroundStop,
      "flag: first stop wins — a later user cancel does not rewrite a background stop")

// MARK: - The record: round-trip + summaries

func makeRecord(source: RunStopSource) -> InterruptionRecord {
    InterruptionRecord(
        date: "2026-12-12T18:44:59Z",
        stage: "performing",
        stageLabel: "DiT step 31/50",
        source: source,
        peakMemoryMB: 2071,
        availableMemoryMB: 391,
        deviceModel: "iPhone14,5",
        osVersion: "Version 27.0.1",
        appBuild: "21")
}

let record = makeRecord(source: .backgroundStop)
let encoded = InterruptionDiagnostics.encode(record)
check(encoded != nil, "encode: record encodes")
check(encoded.flatMap(InterruptionDiagnostics.decode) == record,
      "round-trip: decode(encode(record)) == record")
check(record.oneLine.contains("Performing") && record.oneLine.contains("Interrupted"),
      "oneLine: names the stage and the interruption kind")
check(record.detailText.contains("app entered background (screen lock / app switch)"),
      "detail: carries the recorded source's provenance")
check(record.detailText.contains("2071") && record.detailText.contains("iPhone14,5"),
      "detail: carries memory and device")
let userRecord = makeRecord(source: .userCancelBanner)
check(userRecord.detailText.contains("User-cancelled")
      && userRecord.detailText.contains("run banner"),
      "detail: a banner cancel reads as the user's, with its surface")
let unrecordedRecord = makeRecord(source: .unrecorded)
check(unrecordedRecord.oneLine.contains("not recorded"),
      "oneLine: an unrecorded stop says so on the summary line")

// MARK: - Persistence: JSONL append + latest read-back (survives relaunch)

let scratch = FileManager.default.temporaryDirectory
    .appendingPathComponent("interruption-tests-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
check(InterruptionDiagnostics.latest(documentsDirectory: scratch) == nil,
      "store: latest is nil before any record")
InterruptionDiagnostics.record(makeRecord(source: .userCancelCreate), documentsDirectory: scratch)
InterruptionDiagnostics.record(record, documentsDirectory: scratch)
check(InterruptionDiagnostics.latest(documentsDirectory: scratch) == record,
      "store: latest returns the most recent record")
let logText = try! String(
    contentsOf: scratch.appendingPathComponent(InterruptionDiagnostics.logFileName),
    encoding: .utf8)
check(logText.split(separator: "\n").count == 2,
      "store: the JSONL log holds one line per stopped run")
try? FileManager.default.removeItem(at: scratch)

print(failures == 0 ? "ALL PASS" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
