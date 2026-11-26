import Foundation
#if canImport(MetricKit)
import MetricKit

/// Build 5, review fix 1 (MetricKit part) — exit-cause evidence.
///
/// The file-based `RunInProgressRecorder` says WHERE a run died; the
/// `MXAppExitMetric` in these payloads says WHY at the OS level
/// (background memory pressure vs crash vs normal exit), which is the
/// distinction the review asked for (jetsam vs trap). Payloads are
/// delivered by iOS roughly once a day, so this is a complement to —
/// never a replacement for — the in-progress file.
///
/// Each delivered payload's JSON is appended to
/// `Documents/metrickit-payloads.jsonl` (one payload per line) for
/// later export alongside runs.csv / runs.json.
final class MetricKitReporter: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = MetricKitReporter()

    private let lock = NSLock()

    func register() {
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            append(payload.jsonRepresentation())
        }
    }

    private func append(_ data: Data) {
        guard let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = documents.appendingPathComponent("metrickit-payloads.jsonl")
        lock.lock()
        defer { lock.unlock() }
        var line = data
        line.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url, options: [.atomic])
        }
    }
}
#endif
