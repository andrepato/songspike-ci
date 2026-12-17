import Foundation

/// Build 31: thermal pacing + decode footprint instrumentation.
///
/// WHY: André's Build 30 iPhone 13 run survived writing, planning,
/// conditions and denoise for the first time (the split bundle
/// cleared the load wall) and died at DECODE after 199 s at thermal
/// serious→serious, with the last recorded footprint at 1,060 MB
/// against a ≈2,462 MB limit — a death at LOW memory on a phone
/// that had run hot for over three minutes. Two suspects: a
/// decode-window memory transient between snapshot writes, and a
/// thermal/pressure kill. No JetsamEvent is obtainable on the
/// managed phone, so this build is treatment + measurement in one:
///
///  - `ThermalPacer` — the treatment. Between engine checkpoints
///    (planner tokens, DiT steps, VAE windows, stage boundaries),
///    a device at .serious or worse is given short bounded pauses
///    so the run stops feeding the throttle. Pacing never cancels
///    or fails a run, is never recorded as an interruption, and
///    below .serious adds exactly zero delay — a cool run's timing
///    is byte-for-byte the old behaviour.
///  - `DecodeCurveRecorder` — the measurement. While the VAE
///    decodes, phys_footprint is sampled at 200 ms on a dedicated
///    thread into a ring buffer with per-window peaks; the curve
///    rides the progress beats into the in-progress snapshot and
///    the run record, so if a run dies at decode the leftover
///    record shows the footprint curve inside the fatal window —
///    transient present or absent.
///
/// Both are pure Foundation with injected providers (clock, level,
/// sleeper, footprint), so the Linux host suite
/// (Tests/ThermalPacingTests) pins the decision logic exactly.

/// The pacer's thermal vocabulary — the app's own enum so the
/// logic compiles and tests on the Linux host, where
/// `ProcessInfo.ThermalState` does not exist. The engine adapter
/// maps the Darwin enum onto this on device.
enum ThermalLevel: Int, Codable, Equatable, Sendable, Comparable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3
    /// No reading (non-Darwin host): never paces — the fail-safe
    /// is always the old behaviour.
    case unknown = -1

    static func < (lhs: ThermalLevel, rhs: ThermalLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var name: String {
        switch self {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        case .unknown: return "unknown"
        }
    }
}

final class ThermalPacer: @unchecked Sendable {

    /// Pause at .serious — long enough to shed heat, short enough
    /// that a 25-window decode or an 8-step denoise gains only a
    /// few seconds across the whole song.
    static let seriousPauseSeconds: TimeInterval = 2.0
    /// Pause at .critical — the state one step from the OS's own
    /// thermal shutdown pressure; give it real time to fall back.
    static let criticalPauseSeconds: TimeInterval = 5.0
    /// Minimum engine work between pauses: pacing is a duty cycle,
    /// not a stall. The engine checkpoints fire per token / step /
    /// window, so without this floor a hot plan stage (hundreds of
    /// token checkpoints) would pace on nearly every call.
    static let minimumWorkSecondsBetweenPauses: TimeInterval = 4.0
    /// Level reads are cached for this long — thermalState is a
    /// syscall-grade read and the checkpoint can fire per token.
    static let levelCacheSeconds: TimeInterval = 0.5
    /// Pauses sleep in slices of this length so a cancel landing
    /// mid-pause is honoured at the next slice boundary, not after
    /// the whole pause.
    static let sleepSliceSeconds: TimeInterval = 0.25

    struct PauseEvent: Equatable, Sendable {
        var stage: String
        var level: ThermalLevel
        var seconds: Double
        /// Elapsed run seconds at which the pause began.
        var atElapsed: Double
    }

    private let lock = NSLock()
    private let now: () -> Date
    private let levelProvider: () -> ThermalLevel
    private let sleeper: (TimeInterval) -> Void

    private var startedAt: Date?
    private var currentStage = ""
    private var cachedLevel: ThermalLevel = .unknown
    private var cachedLevelAt: Date?
    private var lastPauseEndedAt: Date?
    private var pauseEvents: [PauseEvent] = []
    /// (elapsed, level) at the run's first read and at every
    /// change after — the thermal timeline the run record carries.
    private var transitions: [(elapsed: Double, level: ThermalLevel)] = []

    /// Production initialiser: real clock, a level provider the
    /// caller supplies (the adapter's Darwin mapping), and a real
    /// thread sleep.
    init(levelProvider: @escaping () -> ThermalLevel) {
        self.now = Date.init
        self.levelProvider = levelProvider
        self.sleeper = { Thread.sleep(forTimeInterval: $0) }
    }

    /// Test initialiser: every external effect injected.
    init(now: @escaping () -> Date,
         levelProvider: @escaping () -> ThermalLevel,
         sleeper: @escaping (TimeInterval) -> Void) {
        self.now = now
        self.levelProvider = levelProvider
        self.sleeper = sleeper
    }

    // MARK: - Engine-facing calls

    /// The progress closure's half: the stage the engine just
    /// entered (pauses are attributed to it) and one more timeline
    /// observation.
    func noteStage(_ stage: String) {
        lock.lock()
        currentStage = stage
        _ = levelLocked()
        lock.unlock()
    }

    /// The checkpoint closure's half. Returns true when the pause
    /// was cut short by `shouldAbort` — the caller (the adapter's
    /// checkpoint) then throws its CancellationError exactly as if
    /// the stop had landed between checkpoints, so the recorded
    /// stop source stays the cancellation flag's own record.
    /// A pause is NOT an interruption: nothing here touches the
    /// cancellation flag or the interruption record.
    func checkpoint(shouldAbort: () -> Bool) -> Bool {
        lock.lock()
        let level = levelLocked()
        guard level >= .serious else { lock.unlock(); return false }
        let t = now()
        if let last = lastPauseEndedAt,
           t.timeIntervalSince(last) < Self.minimumWorkSecondsBetweenPauses {
            lock.unlock()
            return false
        }
        let pause = level == .critical
            ? Self.criticalPauseSeconds : Self.seriousPauseSeconds
        let event = PauseEvent(
            stage: currentStage, level: level, seconds: pause,
            atElapsed: startedAt.map { t.timeIntervalSince($0) } ?? 0)
        pauseEvents.append(event)
        lock.unlock()

        // Sleep OUTSIDE the lock, in slices, honouring an abort
        // the moment it lands. The event keeps the PLANNED pause
        // length; an aborted pause still shed the heat it shed,
        // and the run is ending anyway — the record's total uses
        // the slept time, tracked below.
        var slept: TimeInterval = 0
        var aborted = false
        while slept < pause {
            if shouldAbort() { aborted = true; break }
            let slice = min(Self.sleepSliceSeconds, pause - slept)
            sleeper(slice)
            slept += slice
        }
        if shouldAbort() { aborted = true }

        lock.lock()
        lastPauseEndedAt = now()
        sleptTotal += slept
        lock.unlock()
        return aborted
    }

    // MARK: - Record

    private var sleptTotal: Double = 0

    var totalPacedSeconds: Double {
        lock.lock()
        defer { lock.unlock() }
        return sleptTotal
    }

    var pauseCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pauseEvents.count
    }

    var events: [PauseEvent] {
        lock.lock()
        defer { lock.unlock() }
        return pauseEvents
    }

    var startLevel: ThermalLevel? { transitions.first?.level }
    var currentLevel: ThermalLevel {
        lock.lock()
        defer { lock.unlock() }
        return cachedLevel
    }

    /// The thermal timeline as one compact line for the run
    /// record: the level at the start, each change with its
    /// elapsed second, and the pacing totals. E.g.
    /// "nominal→fair@63s→serious@141s; paced 6.0s in 3 pauses".
    var timelineSummary: String {
        lock.lock()
        defer { lock.unlock() }
        var parts: [String] = []
        if let first = transitions.first {
            parts.append(first.level.name)
            for transition in transitions.dropFirst() {
                parts.append("→\(transition.level.name)@\(Int(transition.elapsed.rounded()))s")
            }
        }
        if !pauseEvents.isEmpty {
            parts.append("; paced \(String(format: "%.1f", sleptTotal))s in \(pauseEvents.count) pause\(pauseEvents.count == 1 ? "" : "s")")
        }
        return parts.joined()
    }

    /// One pacing sentence for the run notes, or nil when nothing
    /// paced and the run never rose above fair (the common cool
    /// run — its notes stay byte-for-byte the old ones).
    var notesSummary: String? {
        lock.lock()
        let paced = sleptTotal
        let count = pauseEvents.count
        let peak = transitions.map(\.level).max() ?? cachedLevel
        lock.unlock()
        guard paced > 0 || peak >= .serious else { return nil }
        var text = "Thermal: peaked at \(peak.name)"
        if paced > 0 {
            text += ", paced \(String(format: "%.1f", paced))s in \(count) pause\(count == 1 ? "" : "s")"
        }
        return text + "."
    }

    // MARK: - Internals

    /// Reads (or returns the cached) thermal level and records a
    /// timeline transition when it changed. Call with the lock held.
    private func levelLocked() -> ThermalLevel {
        let t = now()
        if startedAt == nil { startedAt = t }
        if let at = cachedLevelAt,
           t.timeIntervalSince(at) < Self.levelCacheSeconds {
            return cachedLevel
        }
        let level = levelProvider()
        cachedLevelAt = t
        if level != cachedLevel {
            cachedLevel = level
            transitions.append((
                elapsed: startedAt.map { t.timeIntervalSince($0) } ?? 0,
                level: level))
        }
        return level
    }
}

/// Samples phys_footprint during VAE decode into a ring buffer
/// with per-window peaks. The sampling thread is a thin loop over
/// `sampleOnce()`; the ring/window logic is synchronous and
/// host-tested with a scripted footprint provider.
final class DecodeCurveRecorder: @unchecked Sendable {

    /// Ring capacity: 256 samples at 200 ms ≈ the last 51 s of
    /// decode — several times the longest single window, so the
    /// fatal window's whole curve survives in the record.
    static let capacity = 256
    static let sampleInterval: TimeInterval = 0.2

    private let lock = NSLock()
    private let footprintMB: () -> Double?
    private var curve: [Double] = []
    private var windows: [Double] = []
    private var openWindowPeak: Double = 0
    private var openWindowSamples = 0
    private var windowOpen = false
    private var sampling = false
    private var thread: Thread?

    /// Production: footprints from the app's sampler. Tests: any
    /// scripted source.
    init(footprintMB: @escaping () -> Double?) {
        self.footprintMB = footprintMB
    }

    /// Starts the sampling thread (idempotent). Samples land only
    /// once `beginDecode()` opens the first window — the thread
    /// may be started at the load-vae beat so it is already
    /// ticking when decode begins, without recording the load.
    func startThread() {
        lock.lock()
        guard !sampling else { lock.unlock(); return }
        sampling = true
        lock.unlock()
        let thread = Thread { [weak self] in
            while true {
                guard let self else { return }
                self.lock.lock()
                let live = self.sampling
                self.lock.unlock()
                guard live else { return }
                self.sampleOnce()
                Thread.sleep(forTimeInterval: Self.sampleInterval)
            }
        }
        thread.name = "SongSpikeDecodeSampler"
        lock.lock()
        self.thread = thread
        lock.unlock()
        thread.start()
    }

    /// Decode is about to start (the adapter's pre-decode
    /// checkpoint): reset the record and open window 1. Any
    /// earlier samples (the VAE load's tail) are discarded — the
    /// curve is decode's own. Idempotent while a window is open:
    /// the pipeline's per-window callback runs its checkpoint
    /// BEFORE the window's progress beat, so the checkpoint that
    /// follows the load-vae stage fires once more inside the
    /// first window's callback — that second call must not wipe
    /// the first window's samples.
    func beginDecode() {
        lock.lock()
        guard !windowOpen else { lock.unlock(); return }
        curve = []
        windows = []
        openWindowPeak = 0
        openWindowSamples = 0
        windowOpen = true
        lock.unlock()
    }

    /// One sample tick. Outside an open window the sample is
    /// dropped (the load-vae tail is not decode's curve).
    func sampleOnce() {
        guard let value = footprintMB() else { return }
        lock.lock()
        if windowOpen {
            curve.append(value)
            if curve.count > Self.capacity {
                curve.removeFirst(curve.count - Self.capacity)
            }
            openWindowPeak = max(openWindowPeak, value)
            openWindowSamples += 1
        }
        lock.unlock()
    }

    /// A decode window completed (the engine's per-window
    /// progress beat): close its peak into the window list and
    /// open the next. A window with no samples (faster than the
    /// cadence) records the previous reading's absence as no
    /// entry — peaks are measurements, not interpolations; the
    /// NEXT window's samples still land in the curve.
    func noteWindowCompleted() {
        lock.lock()
        if windowOpen, openWindowSamples > 0 {
            windows.append(openWindowPeak)
            openWindowPeak = 0
            openWindowSamples = 0
        }
        lock.unlock()
    }

    /// Stops the thread and closes the record. The still-open
    /// window's peak is appended — on a completed run the final
    /// window has no following beat to close it.
    func stop() -> (curveMB: [Double], windowPeaksMB: [Double], peakMB: Double?) {
        lock.lock()
        sampling = false
        if windowOpen, openWindowSamples > 0 {
            windows.append(openWindowPeak)
            openWindowPeak = 0
            openWindowSamples = 0
        }
        windowOpen = false
        let result = (curveMB: curve, windowPeaksMB: windows,
                      peakMB: curve.max() ?? windows.max())
        lock.unlock()
        return result
    }

    /// The live record, for progress beats mid-decode: the curve
    /// so far and the completed windows' peaks (the open window's
    /// running peak rides as the last curve value's context, not
    /// as a window entry).
    func snapshot() -> (curveMB: [Double], windowPeaksMB: [Double], peakMB: Double?) {
        lock.lock()
        defer { lock.unlock() }
        return (curveMB: curve, windowPeaksMB: windows,
                peakMB: curve.max() ?? windows.max())
    }
}
