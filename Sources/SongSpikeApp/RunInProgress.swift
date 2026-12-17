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
    /// Build 27: peak-hold footprint across the whole run — the
    /// highest 250 ms sample the view model ever took, merged into
    /// the snapshot at every write. Through Build 26 the persisted
    /// record carried only the values seen at the 1 Hz write ticks:
    /// a sub-second load spike (the load-planner death, sampled
    /// 1,834 MB against a ≈2,462 MB limit) could rise and kill
    /// between writes and leave no trace in the record. Optional so
    /// a Build ≤26 leftover still decodes (nil = not recorded).
    var peakFootprintMB: Double? = nil
    /// Build 29: the kernel's lifetime peak footprint
    /// (`ri_lifetime_max_phys_footprint`) at snapshot time — the
    /// exact high-water mark the 250 ms sampler cannot see between
    /// ticks (the reviewers' `ledger_phys_footprint_peak` point,
    /// REVIEW-SYNTHESIS 2026-12-13 item 5). Refreshed at every
    /// write from the sampler, so a killed run's leftover carries
    /// the closest-to-death exact peak the process ever recorded.
    /// Optional so a Build ≤28 leftover still decodes.
    var kernelPeakMB: Double? = nil
    /// Build 29: bytes remaining to the per-app limit at snapshot
    /// time (`os_proc_available_memory`, MB) — the synthesis item 5
    /// `limit_bytes_remaining`, persisted beside the peak so a
    /// death record shows the headroom the kernel saw, not only
    /// the footprint + available the limit is inferred from.
    var limitRemainingMB: Double? = nil
    /// Build 31: the decode footprint curve (200 ms samples, MB,
    /// oldest → newest) and the completed decode windows' peaks,
    /// merged from the engine beats at every write from the first
    /// decode beat on. This is the fatal-window evidence: the
    /// Build 30 iPhone 13 run died at decode with the last write
    /// at 1,060 MB — whether a window spiked between writes was
    /// unknowable. A leftover snapshot now carries the curve
    /// inside the window that killed it, or proves none rose.
    /// Optional so Build ≤30 leftovers still decode.
    var decodeCurveMB: [Double]? = nil
    var decodeWindowPeaksMB: [Double]? = nil
    /// Build 31: the decode curve's maximum — the decode stage's
    /// true sampled peak, distinct from the 250 ms stage peaks
    /// (the curve samples at 200 ms on the engine's own thread
    /// cadence and only during decode).
    var decodePeakMB: Double? = nil
    /// Build 31: thermal pacing so far — seconds slept by the
    /// pacer and the timeline line (start level, changes, pacing
    /// totals). A killed run's leftover shows whether it died hot
    /// and paced, or hot and unpaced, or cool.
    var thermalPacedSeconds: Double? = nil
    var thermalTimeline: String? = nil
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
            thermalState: Self.thermalStateName(),
            appState: Self.appStateName(), stagePeakMB: [stage: footprint],
            kernelPeakMB: MemorySampler.kernelPeakFootprintBytes().map(MemorySampler.megabytes),
            limitRemainingMB: available
        )
        lock.unlock()
        persist()
    }

    /// `stagePeaks` is the view model's in-memory per-stage peak
    /// map, sampled every 250 ms (Build 27): merging it here means
    /// the PERSISTED record holds the highest sample ever taken,
    /// not just the values that happened to coincide with a write
    /// tick — a spike caught at 250 ms survives in the record even
    /// when the process dies before the next scheduled write.
    /// Build 31: the decode/thermal merge bundle — the view
    /// model's latest engine-beat values, passed at writes that
    /// carry them. Nil fields keep the snapshot's previous values
    /// (a 1 Hz ticker write between decode beats must not erase
    /// the curve the last beat delivered).
    struct DecodeThermalState {
        var curveMB: [Double]? = nil
        var windowPeaksMB: [Double]? = nil
        var thermalPacedSeconds: Double? = nil
        var thermalTimeline: String? = nil
    }

    func update(stage: String, footprintMB: Double, availableMB: Double,
                stagePeaks: [String: Double] = [:],
                decodeThermal: DecodeThermalState? = nil) {
        lock.lock()
        guard var s = snapshot else { lock.unlock(); return }
        s.updatedAt = Date()
        s.stage = stage
        s.footprintMB = footprintMB
        s.availableMB = availableMB
        s.memoryLimitMB = footprintMB + availableMB
        s.thermalState = Self.thermalStateName()
        s.appState = Self.appStateName()
        s.stagePeakMB[stage] = max(s.stagePeakMB[stage] ?? 0, footprintMB)
        for (peakStage, peak) in stagePeaks {
            s.stagePeakMB[peakStage] = max(s.stagePeakMB[peakStage] ?? 0, peak)
        }
        s.peakFootprintMB = max(s.peakFootprintMB ?? 0, footprintMB,
                                s.stagePeakMB.values.max() ?? 0)
        // Build 29: the kernel peak + remaining headroom ride every
        // write (the kernel value is monotone, so the latest read
        // is the run's exact high-water mark so far).
        s.kernelPeakMB = MemorySampler.kernelPeakFootprintBytes().map(MemorySampler.megabytes)
        s.limitRemainingMB = availableMB
        // Build 31: decode curve + pacing merge (latest wins; the
        // peak is derived from the curve so the two never disagree).
        if let decodeThermal {
            if let curve = decodeThermal.curveMB {
                s.decodeCurveMB = curve
                s.decodePeakMB = curve.max()
            }
            if let windows = decodeThermal.windowPeaksMB {
                s.decodeWindowPeaksMB = windows
            }
            if let paced = decodeThermal.thermalPacedSeconds {
                s.thermalPacedSeconds = paced
            }
            if let timeline = decodeThermal.thermalTimeline {
                s.thermalTimeline = timeline
            }
        }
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

    /// The thermal read, routed through one helper (Build 27) so
    /// this file compiles on the Linux host for SnapshotPeakTests —
    /// `ProcessInfo.thermalState` is Darwin-only. On device the
    /// value is exactly what it always was.
    private static func thermalStateName() -> String {
        #if canImport(Darwin)
        return DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState)
        #else
        return "unknown"
        #endif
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
