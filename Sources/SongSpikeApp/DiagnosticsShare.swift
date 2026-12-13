import Foundation

/// Build 19: the shared plumbing behind every share/copy control
/// in the Diagnostics section — one catalogue, one text assembly,
/// one raw-output store, all pure Foundation so the host tests
/// exercise the exact payloads the buttons carry.
///
/// Why this exists (André, on Build 18): "None of the blue
/// buttons to share stuff work" and "The button to copy
/// diagnostics doesn't work doesn't copy any text." What the
/// Build 18 code actually offered, read plainly:
///
///   - NO control copied diagnostics text. The only clipboard
///     writes in the app were the two "Copy measurement row"
///     buttons, which copy a one-line performance table row —
///     and in the writing-failure state that row exists only if
///     an earlier engine run left one, because the writing
///     failure path never sets it.
///   - Every share control was the same single mechanism:
///     `ShareLink(item:)` over a bare sandbox file URL, with the
///     file list computed ONCE into view state when the screen
///     appeared. A bare file URL is shared as a LINK (the URL's
///     own Transferable representation), not as the file's
///     contents — the sheet's actions receive a path inside the
///     app's private sandbox, which is why nothing usable ever
///     arrived anywhere. And a file that changed or vanished
///     after the list was built was never re-checked: a silent
///     dead tap by construction.
///
/// Build 19's controls therefore: assemble TEXT for copy (this
/// file), re-validate each file AT TAP TIME (exists, non-empty),
/// and present the system share sheet explicitly with an item
/// source that vends the file itself. A listed file that is no
/// longer shareable refreshes the list and says so on screen —
/// never a silent tap.

/// One diagnostics record the section can share.
struct DiagnosticsFileEntry: Equatable, Sendable, Identifiable {
    var id: String { fileName }
    var fileName: String
    var label: String
    var caption: String
    var url: URL
    var byteCount: Int64
}

enum DiagnosticsFileCatalog {
    /// The candidate records, in display order — the single
    /// source both the view and the tests read.
    static let candidates: [(file: String, label: String, caption: String)] = [
        ("launch.json", "Share launch record",
         "The launch record: this device's per-app memory limit and the footprint at launch."),
        ("runs.csv", "Share run measurements",
         "One row per generation: stage reached, timings, memory against the limit, and the outcome — the evidence for a failed or killed run."),
        ("metrickit-diagnostics.jsonl", "Share MetricKit diagnostics",
         "The system's own diagnostics payloads (kills, crashes, hangs) as delivered by MetricKit."),
        ("download-deaths.jsonl", "Share download-death record",
         "Processes that died mid-download, with the download state they left behind."),
        ("mlx-last-error.txt", "Share last engine error",
         "The first MLX error of the most recent failed generation, recorded the moment it fired."),
        ("failure-diagnostics.jsonl", "Share failure diagnostics",
         "Every recorded failure with its concrete reason: the stage and sub-step reached, the full error, and the model files' state on disk."),
        ("interruption-diagnostics.jsonl", "Share interruption diagnostics",
         "Every recorded stop that was not a failure: who or what stopped the run (a confirmed Cancel tap and which button, the app leaving the foreground, or a source that was not recorded), the stage reached, and the memory at the stop."),
        ("cleanup-diagnostics.jsonl", "Share cleanup record",
         "Every storage cleanup: which old model folders were removed, how many bytes each held, and the total reclaimed (Build 25)."),
        ("gemma-writing-log.jsonl", "Share writing log",
         "One line per writing run: model, wall time, peak memory, outcome — and, for a failure, the sub-step and error."),
        ("gemma-last-output.txt", "Share last raw writing output",
         "The writing model's raw answers — saved after every writing run since Build 19, parseable or not."),
    ]

    /// A file is shareable only if it exists AND is non-empty
    /// RIGHT NOW — the check the tap handler re-runs, so the
    /// answer never depends on when the list was built.
    static func shareableByteCount(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values?.isRegularFile == true,
              let size = values?.fileSize, size > 0 else { return nil }
        return Int64(size)
    }

    static func isShareable(_ url: URL) -> Bool {
        shareableByteCount(at: url) != nil
    }

    /// The entries that are shareable at call time, in catalogue
    /// order — missing or empty records are excluded by design,
    /// so a listed button always has a real file behind it.
    static func available(in documentsDirectory: URL) -> [DiagnosticsFileEntry] {
        candidates.compactMap { candidate in
            let url = documentsDirectory.appendingPathComponent(candidate.file)
            guard let size = shareableByteCount(at: url) else { return nil }
            return DiagnosticsFileEntry(
                fileName: candidate.file,
                label: candidate.label,
                caption: candidate.caption,
                url: url,
                byteCount: size)
        }
    }
}

/// The writing model's raw words, persisted after EVERY writing
/// run (Build 19 — through Build 18 the file was written only
/// when an answer failed to parse, so a successful run left
/// nothing to compare against its song). Latest run wins, the
/// Build 18 persistence pattern. The on-disk format keeps Build
/// 18's `=== attempt N ===` sections and adds a three-line
/// header; the loader reads both formats.
struct RawWritingOutput: Equatable, Sendable {
    var savedAt: Date?
    var modelDisplayName: String?
    var outcome: String?
    var attempts: [String]

    static let fileName = "gemma-last-output.txt"

    static func save(
        documentsDirectory: URL,
        date: Date,
        modelDisplayName: String,
        outcome: String,
        attempts: [String]
    ) {
        var text = "Saved: \(ISO8601DateFormatter().string(from: date))\n"
        text += "Model: \(modelDisplayName)\n"
        text += "Outcome: \(outcome)\n\n"
        for (index, attempt) in attempts.enumerated() {
            text += "=== attempt \(index + 1) (\(attempt.count) chars) ===\n"
            text += attempt + "\n\n"
        }
        try? text.write(
            to: documentsDirectory.appendingPathComponent(fileName),
            atomically: true, encoding: .utf8)
    }

    /// The latest saved output, or nil when no writing run has
    /// ever saved one (the UI's plain "nothing saved yet" state).
    static func load(documentsDirectory: URL) -> RawWritingOutput? {
        let url = documentsDirectory.appendingPathComponent(fileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }

        var savedAt: Date?
        var modelDisplayName: String?
        var outcome: String?
        var attempts: [String] = []
        var current: [String]?
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("=== attempt") {
                if let current { attempts.append(current.joined(separator: "\n")) }
                current = []
                continue
            }
            if current != nil {
                current?.append(line)
                continue
            }
            if line.hasPrefix("Saved: ") {
                savedAt = ISO8601DateFormatter().date(
                    from: String(line.dropFirst("Saved: ".count)))
            } else if line.hasPrefix("Model: ") {
                modelDisplayName = String(line.dropFirst("Model: ".count))
            } else if line.hasPrefix("Outcome: ") {
                outcome = String(line.dropFirst("Outcome: ".count))
            }
        }
        if let current { attempts.append(current.joined(separator: "\n")) }
        let trimmed = attempts.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        guard !trimmed.isEmpty else { return nil }
        // Build 18 files carry no header: their save time is the
        // file's own modification date.
        if savedAt == nil {
            savedAt = (try? url.resourceValues(
                forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        return RawWritingOutput(
            savedAt: savedAt,
            modelDisplayName: modelDisplayName,
            outcome: outcome,
            attempts: trimmed)
    }

    /// The one-line provenance shown above the attempts.
    var provenanceLine: String {
        var parts: [String] = []
        if let savedAt {
            parts.append("Saved \(Self.displayDateFormatter.string(from: savedAt))")
        }
        if let modelDisplayName { parts.append(modelDisplayName) }
        if let outcome { parts.append(outcome) }
        return parts.isEmpty ? "From an earlier writing run" : parts.joined(separator: " · ")
    }

    /// The full text for display assembly and the copy payload.
    var fullText: String {
        var sections: [String] = []
        for (index, attempt) in attempts.enumerated() {
            sections.append("— Attempt \(index + 1) —\n\(attempt)")
        }
        return sections.joined(separator: "\n\n")
    }

    private static let displayDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}

/// The text the "Copy diagnostics" button puts on the clipboard:
/// the failure record, the live state the Diagnostics section
/// shows, the measurement row when one exists, and the model's
/// raw words — assembled at tap time from current state (the
/// failure record and raw output are disk-loaded at launch, so
/// this is complete from a cold start too). Non-empty by
/// construction: header and state lines are always present.
enum DiagnosticsText {
    static func assemble(
        date: Date,
        appBuild: String,
        deviceModel: String,
        osVersion: String,
        failure: FailureRecord?,
        interruption: InterruptionRecord?,
        stageLabel: String,
        liveMemoryMB: Double,
        peakMemoryMB: Double,
        availableMemoryMB: Double,
        thermalStateName: String,
        measurementRow: String?,
        rawOutput: RawWritingOutput?
    ) -> String {
        var lines: [String] = [
            "SongSpike diagnostics — \(ISO8601DateFormatter().string(from: date))",
            "Device: \(deviceModel), \(osVersion); app build \(appBuild)",
            "",
            "LAST FAILURE",
            failure?.detailText ?? "No failure recorded.",
            "",
            "LAST INTERRUPTION",
            interruption?.detailText ?? "No interruption recorded.",
            "",
            "CURRENT STATE",
            "Stage: \(stageLabel)",
            String(format: "Memory (live): %.0f MB", liveMemoryMB),
            String(format: "Memory (peak): %.0f MB", peakMemoryMB),
            String(format: "Memory (available): %.0f MB", availableMemoryMB),
            "Thermal: \(thermalStateName)",
        ]
        if let measurementRow {
            lines += ["", "LAST RUN MEASUREMENT", measurementRow]
        }
        lines += [
            "",
            "WHAT THE MODEL WROTE",
            rawOutput.map { "\($0.provenanceLine)\n\n\($0.fullText)" }
                ?? "Nothing saved yet.",
        ]
        return lines.joined(separator: "\n")
    }
}
