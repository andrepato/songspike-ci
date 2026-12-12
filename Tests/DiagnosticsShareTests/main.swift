import Foundation

// Host-side tests for the Build 19 share/copy plumbing
// (DiagnosticsShare.swift + FailureDiagnostics.swift).
//
// Run from the repo root:
//   swiftc Sources/SongSpikeApp/FailureDiagnostics.swift \
//          Sources/SongSpikeApp/MusicEngine.swift \
//          Sources/SongSpikeApp/InterruptionDiagnostics.swift \
//          Sources/SongSpikeApp/DiagnosticsShare.swift \
//          Tests/DiagnosticsShareTests/main.swift -o /tmp/diagshare-tests \
//          && /tmp/diagshare-tests
//
// These exist because Build 18's Diagnostics buttons were dead
// in a way no compiler could catch: the copy control copied a
// different field, and the share controls carried bare file
// URLs. The payloads are now pure values — so they are pinned
// here: the copied text must contain the failure record's key
// fields, and every shareable catalogue entry must be backed
// by a real, non-empty file at check time.

var failures = 0
func check(_ name: String, _ condition: Bool) {
    if condition {
        print("PASS \(name)")
    } else {
        print("FAIL \(name)")
        failures += 1
    }
}

let fm = FileManager.default
let scratch = fm.temporaryDirectory
    .appendingPathComponent("diagshare-tests-\(UUID().uuidString)", isDirectory: true)
try! fm.createDirectory(at: scratch, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: scratch) }

func writeFixture(_ name: String, _ text: String) -> URL {
    let url = scratch.appendingPathComponent(name)
    try! text.write(to: url, atomically: true, encoding: .utf8)
    return url
}

// MARK: - The copied text (Copy diagnostics payload)

let record = FailureRecord(
    date: "2026-12-12T12:57:55Z",
    stage: "writing",
    substep: "parse",
    errorType: "SongSpikeApp.GemmaWriterError",
    errorDomain: "SongSpikeApp.GemmaWriterError",
    errorCode: 3,
    errorDescription: "Gemma's answer could not be read as a song.",
    localizedDescription: "Gemma's answer could not be read as a song.",
    modelRepoID: "mlx-community/gemma-3-270m-it-4bit",
    modelDisplayName: "Gemma 3 270M IT (MLX 4-bit)",
    modelFolder: "gemma-3-270m-it-4bit",
    downloadMarkerPresent: true,
    files: [FailureFileState(name: "model.safetensors", size: 150_939_130, expectedSize: 150_939_130)],
    mlxError: nil,
    rawOutputFile: "gemma-last-output.txt",
    peakMemoryMB: 225,
    availableMemoryMB: 2237,
    deviceModel: "iPhone14,5",
    osVersion: "Version 27.0.1",
    appBuild: "19")

let rawFixture = RawWritingOutput(
    savedAt: Date(timeIntervalSince1970: 1_765_000_000),
    modelDisplayName: "Gemma 3 270M IT (MLX 4-bit)",
    outcome: "could not be read as a song",
    attempts: ["TITLE: X\nsome loose lyric lines the parser rejected"])

// Build 21: an interruption fixture — a background stop during
// the performing stage, the shape of André's Build 20 run #4
// had it been recorded truthfully.
let interruptionFixture = InterruptionRecord(
    date: "2026-12-12T18:44:59Z",
    stage: "performing",
    stageLabel: "DiT step 31/50",
    source: .backgroundStop,
    peakMemoryMB: 2071,
    availableMemoryMB: 391,
    deviceModel: "iPhone14,5",
    osVersion: "Version 27.0.1",
    appBuild: "21")

let assembled = DiagnosticsText.assemble(
    date: Date(timeIntervalSince1970: 1_765_000_100),
    appBuild: "19",
    deviceModel: "iPhone14,5",
    osVersion: "Version 27.0.1",
    failure: record,
    interruption: interruptionFixture,
    stageLabel: "Failed",
    liveMemoryMB: 226,
    peakMemoryMB: 225,
    availableMemoryMB: 2237,
    thermalStateName: "Nominal",
    measurementRow: "| 7 | row |",
    rawOutput: rawFixture)

check("copy payload: non-empty", !assembled.isEmpty)
check("copy payload: carries the error description",
      assembled.contains("Gemma's answer could not be read as a song."))
check("copy payload: carries stage + sub-step",
      assembled.contains("writing") && assembled.contains("parse"))
check("copy payload: carries the model identity",
      assembled.contains("gemma-3-270m-it-4bit"))
check("copy payload: carries memory figures",
      assembled.contains("226") && assembled.contains("2237"))
check("copy payload: carries the measurement row",
      assembled.contains("| 7 | row |"))
check("copy payload: carries the raw model words",
      assembled.contains("some loose lyric lines the parser rejected"))
check("copy payload: carries the interruption section",
      assembled.contains("LAST INTERRUPTION")
        && assembled.contains("app entered background (screen lock / app switch)")
        && assembled.contains("DiT step 31/50"))

// No failure, no raw output (a cold launch before any run):
// the payload must still be real text, never an empty string.
let coldAssembled = DiagnosticsText.assemble(
    date: Date(timeIntervalSince1970: 1_765_000_100),
    appBuild: "19",
    deviceModel: "iPhone14,5",
    osVersion: "Version 27.0.1",
    failure: nil,
    interruption: nil,
    stageLabel: "Ready",
    liveMemoryMB: 180,
    peakMemoryMB: 190,
    availableMemoryMB: 2400,
    thermalStateName: "Nominal",
    measurementRow: nil,
    rawOutput: nil)
check("copy payload (cold): non-empty", !coldAssembled.isEmpty)
check("copy payload (cold): says no failure plainly",
      coldAssembled.contains("No failure recorded."))
check("copy payload (cold): says no interruption plainly",
      coldAssembled.contains("No interruption recorded."))
check("copy payload (cold): says nothing saved plainly",
      coldAssembled.contains("Nothing saved yet."))

// MARK: - The share catalogue (per-button payloads)

// Fixtures: two real records, one zero-byte file, the rest absent.
_ = writeFixture("failure-diagnostics.jsonl", "{\"stage\":\"writing\"}\n")
_ = writeFixture("interruption-diagnostics.jsonl", "{\"stage\":\"performing\",\"source\":\"backgroundStop\"}\n")
_ = writeFixture("gemma-last-output.txt", "=== attempt 1 (12 chars) ===\nloose output\n")
_ = writeFixture("launch.json", "")

let available = DiagnosticsFileCatalog.available(in: scratch)
let availableNames = available.map(\.fileName)
check("catalogue: real records are listed",
      availableNames.contains("failure-diagnostics.jsonl")
        && availableNames.contains("interruption-diagnostics.jsonl")
        && availableNames.contains("gemma-last-output.txt"))
check("catalogue: zero-byte file is excluded",
      !availableNames.contains("launch.json"))
check("catalogue: missing files are excluded",
      !availableNames.contains("runs.csv")
        && !availableNames.contains("metrickit-diagnostics.jsonl"))
check("catalogue: every listed entry is shareable at check time",
      available.allSatisfy {
          DiagnosticsFileCatalog.isShareable($0.url) && $0.byteCount > 0
      })
check("catalogue: order follows the catalogue",
      availableNames == availableNames.sorted {
          let order = DiagnosticsFileCatalog.candidates.map(\.file)
          return order.firstIndex(of: $0)! < order.firstIndex(of: $1)!
      })

// Tap-time revalidation: a file deleted after listing must
// flip to not-shareable (the button then explains itself
// instead of dying silently).
let ephemeral = writeFixture("runs.csv", "1,2,3\n")
check("revalidation: present file is shareable",
      DiagnosticsFileCatalog.isShareable(ephemeral))
try! fm.removeItem(at: ephemeral)
check("revalidation: deleted file is not shareable",
      !DiagnosticsFileCatalog.isShareable(ephemeral))

// MARK: - Raw output store (What the model wrote)

// Build 19 format round-trip.
let rawDir = scratch.appendingPathComponent("raw19", isDirectory: true)
try! fm.createDirectory(at: rawDir, withIntermediateDirectories: true)
RawWritingOutput.save(
    documentsDirectory: rawDir,
    date: Date(timeIntervalSince1970: 1_765_000_000),
    modelDisplayName: "Gemma 3 270M IT (MLX 4-bit)",
    outcome: "completed",
    attempts: ["first answer text", "second answer text"])
if let loaded = RawWritingOutput.load(documentsDirectory: rawDir) {
    check("raw store: round-trip attempts match",
          loaded.attempts == ["first answer text", "second answer text"])
    check("raw store: round-trip outcome + model",
          loaded.outcome == "completed"
            && loaded.modelDisplayName == "Gemma 3 270M IT (MLX 4-bit)")
    check("raw store: round-trip has a save date", loaded.savedAt != nil)
    check("raw store: display text carries both attempts",
          loaded.fullText.contains("first answer text")
            && loaded.fullText.contains("second answer text")
            && loaded.fullText.contains("Attempt 2"))
    check("raw store: provenance names the model",
          loaded.provenanceLine.contains("270M"))
} else {
    check("raw store: round-trip loads", false)
}

// Build 18 legacy format (attempt sections only, no header)
// must still load — André's phone holds exactly such a file.
let legacyDir = scratch.appendingPathComponent("raw18", isDirectory: true)
try! fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
try! """
    === attempt 1 (19 chars) ===
    legacy first answer

    === attempt 2 (20 chars) ===
    legacy second answer
    """.write(
        to: legacyDir.appendingPathComponent("gemma-last-output.txt"),
        atomically: true, encoding: .utf8)
if let legacy = RawWritingOutput.load(documentsDirectory: legacyDir) {
    check("raw store: legacy file loads",
          legacy.attempts == ["legacy first answer", "legacy second answer"])
    check("raw store: legacy file gets its mtime as save date",
          legacy.savedAt != nil)
} else {
    check("raw store: legacy file loads", false)
}

// Missing / empty file → nil (the UI's plain empty state).
let emptyDir = scratch.appendingPathComponent("rawnone", isDirectory: true)
try! fm.createDirectory(at: emptyDir, withIntermediateDirectories: true)
check("raw store: missing file loads as nil",
      RawWritingOutput.load(documentsDirectory: emptyDir) == nil)
_ = writeFixture("gemma-last-output.txt", "") // in scratch root, not emptyDir
try! "".write(
    to: emptyDir.appendingPathComponent("gemma-last-output.txt"),
    atomically: true, encoding: .utf8)
check("raw store: empty file loads as nil",
      RawWritingOutput.load(documentsDirectory: emptyDir) == nil)

if failures > 0 {
    print("\(failures) FAILURE(S)")
    exit(1)
}
print("ALL PASS")
