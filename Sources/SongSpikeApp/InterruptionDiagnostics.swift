import Foundation

/// Build 21: the interruption record — the counterpart of
/// Build 18's FailureRecord for runs that were STOPPED rather
/// than failed. Build 18 deliberately recorded no record for a
/// cancel ("cancels are excluded — the user's own act"), and
/// Build 20's run #4 showed the cost of that choice: the run
/// stopped at 57 s, the measurement row said "Cancelled from
/// the UI", André stated "It was not me that cancelled it" —
/// and nothing anywhere in the app could say what HAD stopped
/// it, because no code recorded who set the cancellation flag.
///
/// The investigation (Build 21) closed the enumeration: the
/// shared flag has exactly two setters — `cancel(source:)`
/// (reached only from the two Cancel buttons, via
/// `GenerationViewModel.cancelGeneration`) and
/// `requestBackgroundStop()` (the didEnterBackground observer).
/// The engine's CancellationError can only come from the
/// adapter's checkpoint polling that flag: the vendored
/// pipeline is synchronous, the engine task is detached with a
/// discarded handle, the run's own Tasks are unstructured and
/// owned by the root view model (no view lifecycle — no
/// onDisappear, no .task — can cancel them), the BGContinued
/// expiration handler only detaches the download pill, and no
/// memory/thermal/watchdog observer touches the flag. But the
/// Build 20 note was assigned by ELIMINATION (not-background ⇒
/// "UI"), with no provenance recorded — so WHICH setter fired
/// at 57 s is unprovable from Build 20's evidence.
///
/// From this build the flag records its source atomically
/// (RunStopSource, first stop wins), the Cancel buttons ask
/// for confirmation before they can set it, and every stopped
/// run — writing or performing stage — persists ONE of these
/// records the moment it tears down: stage, stage label
/// reached, the recorded source, memory, device. Shown in
/// Diagnostics next to the last failure, included in Copy
/// diagnostics, and shareable as interruption-diagnostics
/// .jsonl — so the next "wasn't me" is decidable from the
/// paste alone.
///
/// Pure Foundation (like FailureDiagnostics) so the host tests
/// compile it standalone.

/// The concrete record of one stopped run.
struct InterruptionRecord: Codable, Equatable, Sendable {
    /// ISO-8601 timestamp of the teardown that recorded it.
    var date: String
    /// The chain stage that was stopped ("writing", "performing").
    var stage: String
    /// The stage label on screen when the stop landed (the
    /// engine's phase name, e.g. a DiT step readout).
    var stageLabel: String
    /// Who or what asked for the stop, as recorded by the
    /// cancellation flag at request time (RunStopSource).
    var source: RunStopSource
    var peakMemoryMB: Double
    var availableMemoryMB: Double
    var deviceModel: String
    var osVersion: String
    var appBuild: String

    /// One line for the Diagnostics section's summary row.
    var oneLine: String {
        "\(stage.capitalized) · \(source.kindLabel) — stopped at \u{201C}\(stageLabel)\u{201D}"
    }

    /// The full record as plain text — the Diagnostics detail
    /// disclosure and the copy payload carry the same words.
    var detailText: String {
        let lines: [String] = [
            "When: \(date)",
            "Stage: \(stage) — stopped at: \(stageLabel)",
            "Stop source: \(source.kindLabel) — \(source.detailLabel)",
            String(
                format: "Memory at stop: peak %.0f MB, available %.0f MB",
                peakMemoryMB, availableMemoryMB),
            "Device: \(deviceModel), \(osVersion); app build \(appBuild)",
        ]
        return lines.joined(separator: "\n")
    }
}

enum InterruptionDiagnostics {
    static let logFileName = "interruption-diagnostics.jsonl"
    static let latestFileName = "last-interruption.json"

    /// Persists the record: appended to the JSONL log and
    /// written as the latest-record file the Diagnostics
    /// section reads back (including after a relaunch).
    /// Same pattern as FailureDiagnostics.record.
    static func record(_ record: InterruptionRecord, documentsDirectory: URL) {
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

    /// The most recent interruption, read back from disk — nil
    /// when no run has ever been stopped.
    static func latest(documentsDirectory: URL) -> InterruptionRecord? {
        let url = documentsDirectory.appendingPathComponent(latestFileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return decode(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func encode(_ record: InterruptionRecord) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(record) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(_ text: String) -> InterruptionRecord? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(InterruptionRecord.self, from: data)
    }
}
