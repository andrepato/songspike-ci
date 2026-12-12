import Foundation

// Build 18 host tests for the failure-diagnostics store: the
// record André asked for when Build 17's writing failure showed
// him "Stage: Failed" and three memory numbers but no reason.
// Covers the encode/decode round-trip, the on-disk file-state
// inventory against the pinned catalogue, persistence (JSONL
// append + latest read-back, i.e. survival across a relaunch),
// and the human-readable summaries the Diagnostics section
// renders.
// Compiled on the host against the app source
// (FailureDiagnostics.swift — pure Foundation).
// Run: swiftc Sources/SongSpikeApp/FailureDiagnostics.swift \
//        Tests/FailureDiagnosticsTests/main.swift -o /tmp/failure-tests && /tmp/failure-tests

var failures = 0
func check(_ condition: Bool, _ label: String) {
    if condition {
        print("PASS: \(label)")
    } else {
        print("FAIL: \(label)")
        failures += 1
    }
}

func makeRecord(substep: String = "load", description: String = "Gemma writing failed: load: boom") -> FailureRecord {
    FailureRecord(
        date: "2026-12-12T11:42:00Z",
        stage: "writing",
        substep: substep,
        errorType: "SongSpikeApp.GemmaWriterError",
        errorDomain: "SongSpikeApp.GemmaWriterError",
        errorCode: 0,
        errorDescription: description,
        localizedDescription: description,
        modelRepoID: "mlx-community/gemma-3-270m-it-4bit",
        modelDisplayName: "Gemma 3 270M IT (MLX 4-bit)",
        modelFolder: "gemma-3-270m-it-4bit",
        downloadMarkerPresent: true,
        files: [
            FailureFileState(name: "config.json", size: 1_653, expectedSize: 1_653),
            FailureFileState(name: "model.safetensors", size: -1, expectedSize: 150_939_130),
        ],
        mlxError: nil,
        rawOutputFile: nil,
        peakMemoryMB: 226,
        availableMemoryMB: 2_237,
        deviceModel: "iPhone14,5",
        osVersion: "27.0.1",
        appBuild: "18")
}

// MARK: - Round-trip

let record = makeRecord()
let encoded = FailureDiagnostics.encode(record)
check(encoded != nil, "encode: record encodes")
check(encoded.flatMap(FailureDiagnostics.decode) == record,
      "round-trip: decode(encode(record)) == record")

// MARK: - Summaries carry the reason (the Build 17 gap)

check(record.oneLine.contains("load"), "oneLine: names the sub-step reached")
check(record.oneLine.contains("boom"), "oneLine: carries the concrete error text")
check(record.filesSummary.contains("model.safetensors"),
      "filesSummary: names the missing/mismatched file")
check(record.detailText.contains("Gemma 3 270M IT"), "detailText: names the model")
check(record.detailText.contains("Download marker (.complete): present"),
      "detailText: reports the download marker")
check(record.detailText.contains("peak 226 MB"), "detailText: reports memory at failure")

let cleanRecord = FailureRecord(
    date: record.date, stage: "writing", substep: "generate",
    errorType: "MLX.MLXError", errorDomain: "MLX", errorCode: 1,
    errorDescription: "metal command buffer failed", localizedDescription: "metal command buffer failed",
    modelRepoID: record.modelRepoID, modelDisplayName: record.modelDisplayName,
    modelFolder: record.modelFolder, downloadMarkerPresent: true,
    files: [FailureFileState(name: "config.json", size: 1_653, expectedSize: 1_653)],
    mlxError: "2026-12-12 MLX error: gpu timeout", rawOutputFile: nil,
    peakMemoryMB: 900, availableMemoryMB: 1_200,
    deviceModel: "iPhone14,5", osVersion: "27.0.1", appBuild: "18")
check(cleanRecord.filesSummary.contains("sizes match the verified catalogue"),
      "filesSummary: clean inventory reads as verified")
check(cleanRecord.detailText.contains("gpu timeout"),
      "detailText: includes the first MLX error when one was recorded")

// MARK: - File-state inventory against a real directory

let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent("failure-diag-tests-\(UUID().uuidString)")
let modelDir = root.appendingPathComponent("model", isDirectory: true)
try! fm.createDirectory(at: modelDir, withIntermediateDirectories: true)
try! Data(count: 100).write(to: modelDir.appendingPathComponent("a.bin"))
try! Data(count: 50).write(to: modelDir.appendingPathComponent("b.bin"))
let states = FailureDiagnostics.fileStates(
    directory: modelDir,
    expected: [(name: "a.bin", size: 100), (name: "b.bin", size: 60), (name: "c.bin", size: 10)])
check(states.count == 3, "fileStates: one entry per expected file")
check(states[0].present && states[0].sizeMatches, "fileStates: exact-size file matches")
check(states[1].present && !states[1].sizeMatches, "fileStates: wrong-size file flagged")
check(!states[2].present && states[2].size == -1, "fileStates: missing file is -1/absent")

// MARK: - Persistence: append + latest read-back (relaunch survival)

check(FailureDiagnostics.latest(documentsDirectory: root) == nil,
      "latest: nil before any failure is recorded")
FailureDiagnostics.record(record, documentsDirectory: root)
check(FailureDiagnostics.latest(documentsDirectory: root) == record,
      "latest: first record reads back")
let second = makeRecord(substep: "parse", description: "Gemma's answer could not be read as a song.")
FailureDiagnostics.record(second, documentsDirectory: root)
check(FailureDiagnostics.latest(documentsDirectory: root) == second,
      "latest: the newest record wins")
let logText = try! String(
    contentsOf: root.appendingPathComponent(FailureDiagnostics.logFileName), encoding: .utf8)
let logLines = logText.split(separator: "\n").filter { !$0.isEmpty }
check(logLines.count == 2, "log: both failures appended to the JSONL")
check(logLines.allSatisfy { FailureDiagnostics.decode(String($0)) != nil },
      "log: every line decodes")

try? fm.removeItem(at: root)

print(failures == 0 ? "ALL PASS" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
