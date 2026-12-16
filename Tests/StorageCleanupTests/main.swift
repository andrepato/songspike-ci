import Foundation

// Build 25 host tests for the catalogue-relative orphan
// cleanup (ModelCleanup.swift) — André's storage optimisation
// ("It should take less space no?"): Build 23's 4-bit DiT
// switch never deleted the phone's old bf16 turbo, and retired
// Gemma folders (the Build 9 4B, Builds 17–19's 270M) were
// left on disk by design. These checks pin the selection rule
// at its narrowest: known names only, this device's tier
// catalogue always kept, live-download folders protected,
// everything else untouchable.
//
// Run:
//   swiftc Sources/SongSpikeApp/MusicEngine.swift \
//          Sources/SongSpikeApp/ModelBundles.swift \
//          Sources/SongSpikeApp/DownloadSource.swift \
//          Sources/SongSpikeApp/GemmaBundle.swift \
//          Sources/SongSpikeApp/ModelCleanup.swift \
//          Tests/StorageCleanupTests/main.swift -o /tmp/StorageCleanupTests \
//     && /tmp/StorageCleanupTests

var failures = 0
var checks = 0
func expect(_ condition: Bool, _ label: String) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL: \(label)")
    }
}

let turboBF16 = "ACE-Step-1.5-turbo-bf16"
let turbo4bit = "ACE-Step-1.5-turbo-dit-4bit"
let turboConditions = "ACE-Step-1.5-turbo-dit-4bit-conditions"
let turboDecoder = "ACE-Step-1.5-turbo-dit-4bit-decoder"
let planner4 = "ACE-Step-1.5-planner-1.7B-4bit"
let planner8 = "ACE-Step-1.5-planner-1.7B-8bit"
let plannerLite = "ACE-Step-1.5-planner-0.6B-bf16"
let textEncoder = "ACE-Step-1.5-text-encoder-bf16"
let vae = "ACE-Step-1.5-vae-fp32"
let gemma1B = "gemma-3-1b-it-4bit"
let gemma270M = "gemma-3-270m-it-4bit"
let gemma4B = "gemma-3-text-4b-it-4bit"

// The known set is exactly the folders the app has ever used:
// both tiers' catalogues + the three Gemma generations + the
// Build 29 historical ACE folders (the retired whole 4-bit
// bundle and 1.7B-4bit planner stay known via the historical
// list even though no current catalogue names them).
expect(ModelCleanup.knownFolderNames == [
    turboBF16, turbo4bit, turboConditions, turboDecoder,
    planner4, planner8, plannerLite, textEncoder, vae,
    gemma1B, gemma270M, gemma4B,
], "known set == both catalogues + current/historical Gemma + historical ACE")

// A fully-loaded phone (int4) after the Build 29 transition:
// both turbos + the split halves, all three planners, the
// retired Gemmas, plus things that are not ours.
let phoneDisk = [
    turboBF16, turbo4bit, turboConditions, turboDecoder,
    planner4, planner8, plannerLite, textEncoder, vae,
    gemma1B, gemma270M, gemma4B,
    "SomeOtherAppFolder", "random-downloads",
]
let phoneOrphans = ModelCleanup.orphanFolderNames(
    existing: phoneDisk, tier: .int4, protected: [])
// Build 29: the retired whole 4-bit bundle and the 1.7B-4bit
// planner are NOW orphans on the phone too (kept through
// Build 28, reclaimed by the historical list) — ≈4.35 GB back.
expect(phoneOrphans == [turboBF16, turbo4bit, planner4, planner8, gemma270M, gemma4B].sorted(),
       "int4: bf16 turbo + retired whole 4-bit bundle + both 1.7B planners + retired Gemmas are orphans")
expect(!phoneOrphans.contains(turboConditions) && !phoneOrphans.contains(turboDecoder)
        && !phoneOrphans.contains(plannerLite)
        && !phoneOrphans.contains(textEncoder) && !phoneOrphans.contains(vae)
        && !phoneOrphans.contains(gemma1B),
       "int4: the whole Build 29 int4 catalogue + current Gemma are kept")
expect(!phoneOrphans.contains("SomeOtherAppFolder")
        && !phoneOrphans.contains("random-downloads"),
       "unknown/unrelated folders are never selected")

// The same disk on an iPad (int8): the bf16 turbo and the 8bit
// planner are ITS catalogue — kept; everything phone-side
// (whole 4-bit bundle, split halves, 4bit + lite planners)
// becomes the orphans.
let ipadOrphans = ModelCleanup.orphanFolderNames(
    existing: phoneDisk, tier: .int8, protected: [])
expect(ipadOrphans == [turbo4bit, turboConditions, turboDecoder, planner4, plannerLite, gemma270M, gemma4B].sorted(),
       "int8: 4-bit turbo + split halves + 4bit/lite planners + retired Gemmas are orphans")
expect(!ipadOrphans.contains(turboBF16) && !ipadOrphans.contains(planner8),
       "int8: bf16 turbo + 8bit planner are kept")

// A folder in the active download plan is never selected,
// even when it is an orphan for this tier (a cross-tier resume
// in flight must not be deleted from under its run).
let protectedOrphans = ModelCleanup.orphanFolderNames(
    existing: phoneDisk, tier: .int4, protected: [turboBF16])
expect(!protectedOrphans.contains(turboBF16)
        && protectedOrphans.contains(gemma270M),
       "protected folder survives; unprotected orphans still selected")

// Nothing on disk → nothing selected; a clean device stays clean.
expect(ModelCleanup.orphanFolderNames(existing: [], tier: .int4, protected: []).isEmpty,
       "empty disk selects nothing")
expect(ModelCleanup.orphanFolderNames(
        existing: [turboConditions, turboDecoder, plannerLite, textEncoder, vae, gemma1B],
        tier: .int4, protected: []).isEmpty,
       "a device holding only its (Build 29) catalogue selects nothing")

// MARK: - Disk behaviour (scratch Models tree)

let fm = FileManager.default
let scratch = fm.temporaryDirectory
    .appendingPathComponent("storage-cleanup-tests-\(UUID().uuidString)", isDirectory: true)
let modelsDir = scratch.appendingPathComponent("Models", isDirectory: true)
try! fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: scratch) }

func makeFolder(_ name: String, fileBytes: Int) {
    let dir = modelsDir.appendingPathComponent(name, isDirectory: true)
    try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
    try! Data(count: fileBytes).write(to: dir.appendingPathComponent("model.safetensors"))
}
for name in phoneDisk { makeFolder(name, fileBytes: 1_000) }
// A loose file at the Models root (downloader state files live
// there) must survive every pass.
try! Data(count: 10).write(to: modelsDir.appendingPathComponent("gemma-download-state.json"))

let record = ModelCleanup.performCleanup(
    tier: .int4, protected: [], modelsDirectory: modelsDir)
expect(record != nil, "cleanup over a loaded phone disk removes something")
expect(record?.removed.map(\.name) == [turboBF16, turbo4bit, planner4, planner8, gemma270M, gemma4B].sorted(),
       "cleanup removed exactly the int4 orphans")
expect(record?.totalBytes == 6_000, "record totals the removed bytes")
expect(record?.tier == "int4", "record names the tier it cleaned for")
for kept in [turboConditions, turboDecoder, plannerLite, textEncoder, vae, gemma1B,
             "SomeOtherAppFolder", "random-downloads"] {
    expect(fm.fileExists(atPath: modelsDir.appendingPathComponent(kept).path),
           "cleanup kept \(kept)")
}
expect(fm.fileExists(atPath: modelsDir.appendingPathComponent("gemma-download-state.json").path),
       "loose files at the Models root are untouched")

// A second pass finds nothing and writes no record.
expect(ModelCleanup.performCleanup(
        tier: .int4, protected: [], modelsDirectory: modelsDir) == nil,
       "second pass is a no-op (nil record)")

// The record round-trips through CleanupDiagnostics and reads
// back as the latest cleanup.
if let record {
    let docs = scratch.appendingPathComponent("Documents", isDirectory: true)
    try! fm.createDirectory(at: docs, withIntermediateDirectories: true)
    CleanupDiagnostics.record(record, documentsDirectory: docs)
    expect(CleanupDiagnostics.latest(documentsDirectory: docs) == record,
           "cleanup record round-trips via last-cleanup.json")
    let logText = try! String(
        contentsOf: docs.appendingPathComponent(CleanupDiagnostics.logFileName),
        encoding: .utf8)
    expect(logText.contains(turboBF16) && logText.contains(gemma270M),
           "cleanup JSONL log names the removed folders")
    expect(record.detailText.contains(turboBF16)
            && record.oneLine.contains("Cleaned up"),
           "record text names folders + the reclaimed line")
}

// Storage summary: catalogue rows carry real on-disk sizes and
// the total counts everything under Models/.
let summary = ModelStorageSummary.measure(tier: .int4, modelsDirectory: modelsDir)
expect(summary.entries.count == 6, "summary lists 5 bundles + the writing model")
expect(summary.entries.first { $0.folderName == turboConditions }?.bytes == 1_000,
       "summary measures the kept conditions half's bytes")
expect(summary.entries.first { $0.folderName == gemma1B }?.present == true,
       "summary marks the writing model present")
expect(summary.totalBytes > 5_000,
       "summary total counts kept folders + unrelated folders + loose files")

print(failures == 0
    ? "StorageCleanupTests: ALL PASS (\(checks) checks)"
    : "StorageCleanupTests: \(failures) FAILURES / \(checks) checks")
exit(failures == 0 ? 0 : 1)
