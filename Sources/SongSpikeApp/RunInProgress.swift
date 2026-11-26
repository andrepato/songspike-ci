import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Build 5, review fix 1 — kill/crash instrumentation.
///
/// Build 4 wrote a run row only when a run ENDED, so a jetsam kill or
/// a trap left no trace of the stage or footprint at death — the iPad
/// crash was undiagnosable from the app's own logs. Now, while a run
/// is live, a snapshot is written to `Documents/run-inprogress.json`
/// every second (ticker) and on every stage change:
///
///   stage, footprint, available memory, per-app memory limit,
///   thermal state, app state, per-stage peak footprints, timestamps.
///
/// If the process dies mid-run the file is left behind; on the next
/// launch `GenerationViewModel` converts it into a `"killed"` run row
/// (last stage + last footprint recorded) and deletes the file. A run
/// that ends normally deletes its own file, so a leftover file ALWAYS
/// means the previous process died mid-run.
struct RunInProgressSnapshot: Codable, Sendable {
    var startedAt: Date
    var updatedAt: Date
    var tier: String
    var durationSeconds: Int
    var stage: String
    var footprintMB: Double
    var availableMB: Double
    /// footprint + available at snapshot time ≈ the per-app jetsam
    /// limit iOS is enforcing (the number Build 4 never recorded).
    var memoryLimitMB: Double
    var thermalState: String
    var appState: String
    var stagePeakMB: [String: Double]
}

final class RunInProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let fileURL: URL
    private var snapshot: RunInProgressSnapshot?

    init(documentsDirectory: URL) {
        fileURL = documentsDirectory.appendingPathComponent("run-inprogress.json")
    }

    var url: URL { fileURL }

    func begin(tier: String, durationSeconds: Int, stage: String) {
        let now = Date()
        let footprint = MemorySampler.megabytes(MemorySampler.footprintBytes() ?? 0)
        let available = MemorySampler.megabytes(MemorySampler.availableBytes())
        lock.lock()
        snapshot = RunInProgressSnapshot(
            startedAt: now, updatedAt: now, tier: tier,
            durationSeconds: durationSeconds, stage: stage,
            footprintMB: footprint, availableMB: available,
            memoryLimitMB: footprint + available,
            thermalState: DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState),
            appState: Self.appStateName(), stagePeakMB: [stage: footprint]
        )
        lock.unlock()
        persist()
    }

    func update(stage: String, footprintMB: Double, availableMB: Double) {
        lock.lock()
        guard var s = snapshot else { lock.unlock(); return }
        s.updatedAt = Date()
        s.stage = stage
        s.footprintMB = footprintMB
        s.availableMB = availableMB
        s.memoryLimitMB = footprintMB + availableMB
        s.thermalState = DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState)
        s.appState = Self.appStateName()
        s.stagePeakMB[stage] = max(s.stagePeakMB[stage] ?? 0, footprintMB)
        snapshot = s
        lock.unlock()
        persist()
    }

    /// The run ended inside this process (completed / failed /
    /// cancelled) — no leftover for the next launch to find.
    func finish() {
        lock.lock()
        snapshot = nil
        lock.unlock()
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func persist() {
        lock.lock()
        let current = snapshot
        lock.unlock()
        guard let current else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(current) else { return }
        // Atomic write: a kill mid-write must not leave a torn file
        // the next launch would fail to decode.
        try? data.write(to: fileURL, options: [.atomic])
    }

    /// Reads and deletes a leftover snapshot from a previous process.
    /// Returns nil when there is none (the normal case).
    static func consumeLeftover(documentsDirectory: URL) -> RunInProgressSnapshot? {
        let url = documentsDirectory.appendingPathComponent("run-inprogress.json")
        defer { try? FileManager.default.removeItem(at: url) }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(RunInProgressSnapshot.self, from: data)
    }

    private static func appStateName() -> String {
        #if canImport(UIKit)
        // Every call site (begin / per-second ticker / stage change)
        // is on the main actor, so assuming main-actor isolation for
        // this one read is sound.
        return MainActor.assumeIsolated {
            switch UIApplication.shared.applicationState {
            case .active: return "active"
            case .inactive: return "inactive"
            case .background: return "background"
            @unknown default: return "unknown"
            }
        }
        #else
        return "unknown"
        #endif
    }
}
