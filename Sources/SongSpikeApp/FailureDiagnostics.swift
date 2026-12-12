import Foundation

/// Build 18: the failure record André asked for — "If there is
/// not enough add diagnostics feature" (2026-12-12, over a
/// screenshot whose Diagnostics section showed only Stage =
/// Failed and three memory numbers, with the actual reason
/// nowhere on screen and nowhere on disk).
///
/// Why the reason was missing, in the code as shipped through
/// Build 17: the writing engine DID know it —
/// `GemmaSongwriter.loadContainer` wraps the real factory error
/// into `GemmaWriterError.writingFailed("load: …")`, and that
/// text survives in the error's `description`. But
/// `GemmaWriterError.userMessage` collapses every case except
/// the memory refusal to the one generic sentence ("The writing
/// step failed — tap to try again."), the view model showed
/// exactly that, `GemmaWritingLog` recorded only
/// `outcome: "failed"` with no error field, and the writing log
/// was not even among the Diagnostics share files. A load or
/// parse failure on the new 270M was therefore undiagnosable
/// from anything the app kept.
///
/// This file is the fix, pure Foundation so the host tests can
/// compile it standalone: ONE record per failure, written the
/// moment the failing step catches, persisted across relaunch
/// (an append-only JSONL log + a latest-record file), shown in
/// the Create screen's Diagnostics section, and shareable from
/// there like every other diagnostics file.

/// One model file's state at failure time, against the pinned
/// catalogue entry it was verified against at download.
struct FailureFileState: Codable, Equatable, Sendable {
    var name: String
    /// Bytes on disk; -1 when the file is absent.
    var size: Int64
    var expectedSize: Int64

    var present: Bool { size >= 0 }
    var sizeMatches: Bool { present && size == expectedSize }
}

/// The concrete record of one failed step.
struct FailureRecord: Codable, Equatable, Sendable {
    /// ISO-8601 timestamp of the failure.
    var date: String
    /// The chain stage that failed ("writing", "performing").
    var stage: String
    /// The sub-step reached inside the stage ("load",
    /// "generate", "parse", "preflight", "memory", …).
    var substep: String
    /// `String(reflecting:)` of the thrown error's type.
    var errorType: String
    /// NSError-bridged domain/code — for pure-Swift errors the
    /// domain is the type name and the code is synthetic; the
    /// description below is the load-bearing field.
    var errorDomain: String
    var errorCode: Int
    /// The error's full description — the text Build 17 dropped.
    var errorDescription: String
    var localizedDescription: String
    var modelRepoID: String
    var modelDisplayName: String
    var modelFolder: String
    /// The writing model's `.complete` marker (written only
    /// after every file's SHA-256 passed at download). Nil for
    /// stages with no such marker.
    var downloadMarkerPresent: Bool?
    var files: [FailureFileState]
    /// First MLX error of the run, when the phase's recorder
    /// captured one (Documents/mlx-last-error.txt contents).
    var mlxError: String?
    /// File name of the saved raw model output, when the
    /// failure was an unparseable answer.
    var rawOutputFile: String?
    var peakMemoryMB: Double
    var availableMemoryMB: Double
    var deviceModel: String
    var osVersion: String
    var appBuild: String

    /// "9/9 files present, sizes match the verified catalogue"
    /// — or the names that don't.
    var filesSummary: String {
        guard !files.isEmpty else { return "no file inventory for this stage" }
        let presentCount = files.filter(\.present).count
        let mismatched = files.filter { !$0.sizeMatches }.map(\.name)
        if mismatched.isEmpty {
            return "\(presentCount)/\(files.count) files present, sizes match the verified catalogue"
        }
        return "\(presentCount)/\(files.count) files present; size mismatch or missing: "
            + mismatched.joined(separator: ", ")
    }

    /// One line for the Diagnostics section's summary row.
    var oneLine: String {
        "\(stage.capitalized) · \(substep) — \(errorDescription)"
    }

    /// The full record as plain text — the Diagnostics detail
    /// disclosure and the share file carry the same words.
    var detailText: String {
        var lines: [String] = [
            "When: \(date)",
            "Stage: \(stage) — reached sub-step: \(substep)",
            "Error: \(errorDescription)",
            "Error type: \(errorType) (domain \(errorDomain), code \(errorCode))",
            "Model: \(modelDisplayName) (\(modelRepoID))",
            "Model folder: \(modelFolder)",
        ]
        if let downloadMarkerPresent {
            lines.append("Download marker (.complete): \(downloadMarkerPresent ? "present" : "MISSING")")
        }
        lines.append("Files: \(filesSummary)")
        for file in files where !file.sizeMatches {
            lines.append("  - \(file.name): on disk \(file.present ? "\(file.size) B" : "absent"), expected \(file.expectedSize) B")
        }
        if let mlxError, !mlxError.isEmpty {
            lines.append("First engine (MLX) error: \(mlxError)")
        }
        if let rawOutputFile {
            lines.append("Raw model output saved as \(rawOutputFile) — share it with this record.")
        }
        lines.append(String(
            format: "Memory at failure: peak %.0f MB, available %.0f MB",
            peakMemoryMB, availableMemoryMB))
        lines.append("Device: \(deviceModel), \(osVersion); app build \(appBuild)")
        return lines.joined(separator: "\n")
    }
}

enum FailureDiagnostics {
    static let logFileName = "failure-diagnostics.jsonl"
    static let latestFileName = "last-failure.json"

    /// The on-disk state of every expected file in `directory`.
    static func fileStates(
        directory: URL,
        expected: [(name: String, size: Int64)]
    ) -> [FailureFileState] {
        let fm = FileManager.default
        return expected.map { entry in
            let url = directory.appendingPathComponent(entry.name)
            let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int64
            return FailureFileState(
                name: entry.name, size: size ?? -1, expectedSize: entry.size)
        }
    }

    /// Persists the record: appended to the JSONL log and
    /// written as the latest-record file the Diagnostics
    /// section reads back (including after a relaunch).
    static func record(_ record: FailureRecord, documentsDirectory: URL) {
        guard let line = encode(record) else { return }
        let latestURL = documentsDirectory.appendingPathComponent(latestFileName)
        try? (line + "\n").write(to: latestURL, atomically: true, encoding: .utf8)
        let logURL = documentsDirectory.appendingPathComponent(logFileName)
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: logURL, options: [.atomic])
        }
    }

    /// The most recent failure, read back from disk — nil when
    /// no failure has ever been recorded.
    static func latest(documentsDirectory: URL) -> FailureRecord? {
        let url = documentsDirectory.appendingPathComponent(latestFileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return decode(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func encode(_ record: FailureRecord) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(record) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(_ text: String) -> FailureRecord? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(FailureRecord.self, from: data)
    }
}
