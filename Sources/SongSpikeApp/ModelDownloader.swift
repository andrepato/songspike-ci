import Foundation
#if canImport(UIKit)
import UIKit
#endif

// Build 24: BundleRepo + ModelBundles live in ModelBundles.swift
// (extracted so the catalogue compiles on the host — see that
// file). This file keeps the downloader machinery only.

enum ModelDownloaderError: Error, CustomStringConvertible {
    case fileListFailed(repoID: String, underlying: String)
    case downloadFailed(file: String, underlying: String)
    /// The device cannot hold the rest of the download. A first-class,
    /// user-actionable state — never a silent stall (Build 3).
    case insufficientSpace(neededBytes: Int64, availableBytes: Int64)
    /// No byte progress for over a minute while a file was supposedly
    /// downloading (Build 3 watchdog).
    case stalled(file: String)
    /// A downloaded (or previously trusted) copy failed integrity
    /// validation — safetensors header check or SHA-256 mismatch —
    /// and was discarded (Build 4).
    case corruptFile(file: String)
    /// A run found no file it could begin while its plan did not
    /// cover the catalogue, and the plan refresh could not close
    /// the gap (Build 30). The run ends in this named state instead
    /// of idling in "downloading" forever — the Build 29 wedge,
    /// where a repair run's plan named only retired repos.
    case planOutOfDate

    var description: String {
        switch self {
        case .fileListFailed(let repoID, let why):
            return "Could not list files for \(repoID): \(why)"
        case .downloadFailed(let file, let why):
            return "Download failed for \(file): \(why)"
        case .insufficientSpace(let needed, let available):
            let format = { (bytes: Int64) in
                ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            }
            return "Not enough free space — this download needs \(format(needed)) more, "
                + "but only \(format(available)) is free. Free up space and try again."
        case .stalled(let file):
            return "Download stalled on \(file) — no progress for over a minute. "
                + "Check the connection and tap Resume to continue."
        case .corruptFile(let file):
            return "The copy of \(file) failed its integrity check and was discarded. "
                + "Tap Resume to download it again."
        case .planOutOfDate:
            return "The model list changed and couldn't be refreshed. "
                + "Check the connection and tap Download to update it."
        }
    }
}

// Build 30: the persistent plan-state structs (DownloadStateFile /
// TierDownloadState / RepoDownloadState / FileDownloadState) moved
// to ModelBundles.swift, with the pure plan logic — the Build 24
// extraction pattern, so TierMemoryTests compiles the REAL plan
// reconciliation, not a stand-in.

// MARK: - UI snapshot

/// Truthful run state for the UI (Build 3). The models section renders
/// its headline from this alone, so it can never say "Downloading"
/// while nothing is actually running — the Build 2 screenshot showed
/// "Downloading bundles…" and a Resume button at the same time because
/// the headline ignored whether the run was alive.
enum DownloadStatus: Sendable, Equatable {
    case idle
    case downloading
    /// Stopped with a partial download on disk; Resume continues it.
    case paused
    /// Stopped on an error; the message says why.
    case failed(String)
    /// Stopped before (or during) the download because the device
    /// cannot hold the remaining bytes.
    case insufficientSpace(neededBytes: Int64, availableBytes: Int64)
    case complete
}

/// Immutable progress snapshot for the UI, rebuilt from the persisted
/// state plus the live task counters on every delegate callback.
struct DownloadSnapshot: Sendable, Equatable {
    var tierRawValue: String = ""
    var isActive: Bool = false
    var status: DownloadStatus = .idle
    /// Friendly name of the bundle currently downloading.
    var repoLabel: String?
    var fileName: String?
    var fileFraction: Double = 0
    var overallFraction: Double = 0
    var bytesDownloaded: Int64 = 0
    var bytesTotal: Int64 = 0
    var filesCompleted: Int = 0
    var filesTotal: Int = 0
    /// Free space on the models volume, refreshed while a run is
    /// active (Build 3); -1 while unknown.
    var availableCapacityBytes: Int64 = -1
    /// A partial download exists for this tier and no task is running
    /// (e.g. the last attempt stopped on an error).
    var hasResumableState: Bool = false
    /// A file the repair scan found corrupt and invalidated, still
    /// waiting to be re-downloaded (Build 4). The models section
    /// headlines the active re-download as a repair.
    var repairFileName: String?
    /// A validation scan is running (launch / pre-download): header
    /// checks on every completed safetensors plus one-off SHA-256
    /// verification of never-verified files (Build 4).
    var isValidating: Bool = false
    /// Build 10: the effective download source's label
    /// ("huggingface.co" / "hf-mirror.com") — the race winner, the
    /// persisted winner across relaunches, or the manual override.
    var sourceLabel: String = ""
    /// Build 10: the measured speed of `sourceLabel` in
    /// bytes/second; -1 while unmeasured.
    var sourceBytesPerSecond: Double = -1

    /// True when the run stopped on an error (status carries why).
    var isFailed: Bool {
        if case .failed = status { return true }
        return false
    }

    // Build 10 (download detail): per-file rows, live speed + ETA,
    // both sources' probe speeds, and per-file verification state.
    /// One file's row in the detailed download list.
    struct FileRow: Sendable, Equatable {
        var name: String
        /// What the file is, in plain words ("Turbo model", …).
        var label: String
        var sizeBytes: Int64
        var bytesDownloaded: Int64
        /// downloading / waiting / partial / verifying / verified /
        /// landed (no published hash to verify against).
        var state: String
    }
    var fileRows: [FileRow] = []
    /// Smoothed live download speed in bytes/second from the task
    /// byte counters; -1 while warming up (not enough samples yet).
    var liveBytesPerSecond: Double = -1
    /// Estimated seconds remaining at the live speed; -1 while the
    /// speed is unmeasurable.
    var etaSeconds: Double = -1
    /// The last race's measured probe speeds per source (-1 =
    /// never measured).
    var probeSpeedHF: Double = -1
    var probeSpeedMirror: Double = -1
    /// The file currently being hash-verified, its hash fraction
    /// (0…1) and how long verification has been running.
    var verifyingFileName: String?
    var verifyingFraction: Double = 0
    var verifyingElapsedSeconds: Double = 0
    /// Build 10 (synthesis fix 10): the last state-persistence
    /// failure, shown in the UI instead of swallowed.
    var persistenceError: String?

    static let empty = DownloadSnapshot()
}

// MARK: - Downloader

/// Downloads run on a BACKGROUND URLSession
/// (`com.andrepato.songspike.downloads`), so transfers continue while
/// the app is backgrounded or terminated and their events are delivered
/// on the next launch. Files download one at a time in plan order —
/// every sibling of the four repos — with real byte sizes from the HF
/// blobs API, resume data captured into the persisted state on every
/// interruption, and `restore()` re-attaching / auto-resuming on
/// launch.
///
/// Build 3 adds, after André's iPad ran OUT OF STORAGE mid-download
/// and the stall looked like a hang:
/// - a storage pre-flight gate (before a run starts, before the
///   launch auto-resume proceeds, and before every file): remaining
///   bytes for the tier vs the volume's available capacity for
///   important usage, with a safety margin. Insufficient space stops
///   the run in a dedicated, specific state — it never starts.
/// - out-of-space write/completion errors are classified and routed
///   to that same visible state instead of a generic failure.
/// - a watchdog: no byte progress for ~60 s while a file is in flight
///   cancels the task and stops the run with a visible "stalled"
///   reason instead of hanging forever.
/// - truthful UI state via `DownloadSnapshot.status`, and free-space
///   reporting in the snapshot while downloading.
///
/// Build 4 adds integrity validation, after André's turbo model file
/// turned out to be corrupt at the right size (damaged during the
/// disk-full period, then trusted by every size-only check) and
/// generation died at load with "Invalid json header length":
/// - every safetensors is structurally validated (header length +
///   JSON + dtype/shape/data_offsets) when its download lands, and
///   SHA-256-verified against the HF-published `lfs.sha256` where
///   one exists, before it may be marked complete; a failed copy is
///   discarded and the file retried once, then surfaced.
/// - a repair scan runs before every run (and standalone on launch):
///   completed files are re-validated — header check always, hash
///   check for copies never hash-verified — and corrupt ones are
///   deleted, invalidated and re-downloaded by the normal flow,
///   storage gate included. `repairFile(tier:fileName:)` is the
///   manual single-file repair behind the UI's Repair button.
///
/// Build 10 adds fastest-source racing (André found HF direct
/// super slow): at run start the sources huggingface.co and
/// hf-mirror.com are raced with a real ranged sample download
/// (`DownloadSource.swift`, ported from PersonaSpike); the run's
/// plan fetch and file tasks all use the measured winner, the
/// snapshot shows the winner + its measured speed, and a manual
/// Auto / Hugging Face / Mirror override lives in the models
/// section. Resume data is source-bound: on a source switch the
/// stale data is discarded and the file restarts from the current
/// source — hash-verified files are never re-downloaded over a
/// source change, because the hash, not the source, decides.
///
/// Build 26 adds degraded-source failover, after André's Build 25
/// run sat on hf-mirror.com at a sustained 0.2 MB/s ("about 10.4 h
/// left") for a download the mirror had won with a 2.3 MB/s burst
/// probe: the Build 10 race ran only at run start, its probe
/// measures the first 8 MiB rather than sustained throughput, and
/// the stall watchdog sees only zero progress — a crawling source
/// refreshed it forever. The watchdog now also keeps a byte-counter
/// sample window for the live task; when the pure SourceFailover
/// policy judges the sustained rate degraded, one fresh race runs,
/// and a clearly faster other source takes over the whole run —
/// pending tasks recreated, the live file restarted from the new
/// source (its partial bytes are the priced-in cost), completed
/// files untouched.
///
/// Concurrency: all mutable state is guarded by `lock`; delegate
/// callbacks arrive on a serial queue; the UI handlers are @Sendable
/// closures invoked outside the lock. Delegate callbacks are matched to
/// files state-first (current task, then URL, then — for finishes —
/// the active tier's first incomplete file, which is airtight because
/// the plan is strictly one task at a time), so completions delivered
/// after a relaunch still land their files.
final class ModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {

    static let shared = ModelDownloader()
    static let backgroundSessionIdentifier = "com.andrepato.songspike.downloads"

    /// Headroom kept free beyond the bytes still to download, so a
    /// run that passes the gate can actually finish (temp-file churn,
    /// other apps writing, rounding).
    static let spaceSafetyMargin: Int64 = 512 * 1024 * 1024

    /// Progress updates, invoked whenever anything changes.
    var onSnapshot: (@Sendable (DownloadSnapshot) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return snapshotHandler }
        set {
            lock.lock(); snapshotHandler = newValue; lock.unlock()
            // Build 8: hand the new subscriber the CURRENT truth
            // immediately. After a system relaunch for background
            // download events, the app delegate re-attaches the
            // downloader before any UI exists; when the view model
            // later wires its handler it must not sit on a stale
            // empty snapshot until the next delegate callback.
            if newValue != nil { emitSnapshot() }
        }
    }

    /// Invoked once when a download run finishes or stops on an error.
    var onFinished: (@Sendable (Result<Void, Error>) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return finishedHandler }
        set { lock.lock(); finishedHandler = newValue; lock.unlock() }
    }

    private let lock = NSLock()
    private var snapshotHandler: (@Sendable (DownloadSnapshot) -> Void)?
    private var finishedHandler: (@Sendable (Result<Void, Error>) -> Void)?
    private var session: URLSession?
    private var persisted: DownloadStateFile
    private var running = false
    private var currentTier: PlannerTier?
    private var currentRepoID: String?
    private var currentFileName: String?
    private var currentTaskIdentifier: Int?
    private var currentDownloadTask: URLSessionDownloadTask?
    private var backgroundCompletionHandler: (() -> Void)?
    private var lastPersistAt = Date.distantPast
    // Build 3 state
    private var lastFailureMessage: String?
    private var spaceBlock: (needed: Int64, available: Int64)?
    private var lastProgressAt = Date.distantPast
    private var hasBegunFile = false
    private var watchdogCancelPending = false
    private var watchdogTimer: DispatchSourceTimer?
    private var cachedAvailableCapacity: Int64 = -1
    private var lastCapacityCheckAt = Date.distantPast
    // Build 4 state
    /// Files the repair scan invalidated, in scan order; the snapshot
    /// surfaces the first one still incomplete as the repair target.
    private var repairFileNames: [String] = []
    /// A validation scan is in flight (snapshot display only).
    private var validating = false
    // Build 8 state
    /// Files whose deferred SHA-256 validation is currently running
    /// (key "repoID/name"), claimed under the lock so the completion
    /// path's deferred validation and the repair scan never hash the
    /// same file twice at once.
    private var hashClaims: Set<String> = []
    /// Last byte count the watchdog observed on the current task —
    /// a task whose counter advanced is making progress even if no
    /// delegate callback landed in this process yet (relaunch case).
    private var lastObservedTaskBytes: Int64 = -1
    private var lastObservedTaskIdentifier: Int?
    // Build 10 state
    /// The source this run downloads from: set by the run-start
    /// race (or the manual override), read by every task creation.
    /// Nil until resolved — task creation then falls back to the
    /// persisted winner / override / huggingface.co.
    private var runSource: DownloadSource?
    /// The most recent race run in this process, for the snapshot's
    /// source + measured-speed display.
    private var lastRace: SourceRaceResult?
    // Build 11 state
    /// The source of the run's LIVE task, read from the task's own
    /// request URL — what the snapshot reports (P0.5 / review A4:
    /// the race state can name a source the bytes never came from).
    private var liveTaskSource: DownloadSource?
    /// When the last transfer ended with hash validation still
    /// outstanding — the watchdog's hash-drain grace window (P0.3 /
    /// review A3) is measured from here.
    private var validationDrainSince: Date?
    /// Registry keys of tasks created in THIS process. Only these
    /// may be recreated when the source changes: they have never
    /// been resumed (or have finished), so cancelling one loses no
    /// in-daemon progress; adopted tasks from an earlier process
    /// keep the source they were created with (P0.5).
    private var tasksCreatedThisProcess: Set<String> = []
    // Build 26 state: degraded-source failover (the pure policy
    // is SourceFailover in DownloadSource.swift). Guarded by
    // `lock`.
    /// The live task's byte-counter samples on the watchdog's
    /// 5 s cadence — the sustained-rate window.
    private var rateSamples: [(at: Date, bytes: Int64)] = []
    /// When the live task's file began (set in beginFile) — the
    /// failover minimum-age gate's input.
    private var currentTaskBeganAt: Date?
    private var failoverAttemptsThisRun = 0
    private var lastFailoverAttemptAt: Date?
    private var failoverEvaluationInFlight = false
    // Build 30 state: the plan-gap recovery budget. Set when the
    // advance finds no next file while the plan does not cover the
    // catalogue and kicks off its ONE refresh attempt; reset at
    // run activation and whenever a file begins (progress closes
    // the gap the budget was spent on). Guarded by `lock`.
    private var planGapRecoveryAttempted = false
    /// Set when the live task was cancelled for a source switch;
    /// the error callback then restarts the file from the new
    /// source instead of failing the run (the watchdog's stall
    /// cancel has its own flag, `watchdogCancelPending`).
    private var sourceSwitchCancelPending = false
    /// Build 10 (download detail): live-speed sampling for the
    /// snapshot — last (bytes, time) sample and the smoothed speed
    /// (bytes/second, -1 = warming up). Guarded by `lock`; updated
    /// in snapshotLocked from the state's own byte totals, so the
    /// figure is an honest measurement of bytes landing, never an
    /// invented number.
    private var speedSampleBytes: Int64 = -1
    private var speedSampleAt = Date.distantPast
    private var liveSpeedBytesPerSecond: Double = -1
    /// Build 10 (download detail): the file currently being
    /// SHA-256-verified, its hash fraction and when verification
    /// started — the verification phase is visible per file.
    /// Guarded by `lock`.
    private var validatingFileName: String?
    private var validatingFraction: Double = 0
    private var validatingStartedAt: Date?

    private let watchdogQueue = DispatchQueue(label: "com.andrepato.songspike.watchdog")
    // Build 10 (synthesis fix 1): the Build 8 validation queue is
    // gone — deferred validation and the scan both route through
    // the shared serial .utility HashScheduler now.
    /// Build 10 (synthesis fix 4): tasks created UP FRONT for the
    /// run's remaining files, keyed "repoID/name" — created in the
    /// foreground at run start, resumed one at a time as files
    /// land, so background wakes never create (discretionary)
    /// tasks; they only move/record files and resume the next
    /// pre-created task. Guarded by `lock`.
    private var fileTasks: [String: URLSessionDownloadTask] = [:]
    /// Build 10 (synthesis fix 2): last watchdog tick, for
    /// suspension-gap detection. Guarded by `lock`.
    private var lastWatchdogTickAt = Date.distantPast
    /// Build 10 (synthesis fix 5): progress-snapshot throttle.
    /// Guarded by `lock`.
    private var lastSnapshotEmitAt = Date.distantPast
    /// Build 10 (synthesis fix 10): the last persistence failure,
    /// surfaced in the snapshot instead of being `try?`-swallowed.
    /// Guarded by `lock`.
    private var persistenceError: String?
    /// True while this downloader has marked a transfer active
    /// with TransferActivity (balanced begin/end). Guarded by `lock`.
    private var transferMarked = false

    override init() {
        persisted = Self.loadPersistedState() ?? DownloadStateFile()
        super.init()
        // Build 30: reconcile the loaded plan against the current
        // catalogue BEFORE anything reads it (restore, the repair
        // scan, the death-evidence counts below). This is the one
        // load-time reconcile point; buildPlan reconciles again at
        // every refresh.
        reconcilePersistedPlans()
        capturePreviousDownloadDeath()
    }

    // MARK: - Plan reconciliation (Build 30)

    /// Prunes every persisted tier plan to its tier's catalogue
    /// (ModelBundles.reconciledPlan) and persists when anything was
    /// dropped. Runs at init, before restore / repairScan / any
    /// snapshot: from the first read on, the scan, the totals, the
    /// space gate and the advance all see the same reconciled
    /// plan, so a retired repo's files can never be invalidated
    /// into a repair run that cannot download them (the Build 29
    /// wedge), and ModelCleanup deleting a retired folder can
    /// never strand plan entries again — the cleanup-vs-scan
    /// ordering stops mattering.
    private func reconcilePersistedPlans() {
        lock.lock()
        var changed = false
        for (tierRaw, tierState) in persisted.tiers {
            guard let tier = PlannerTier(rawValue: tierRaw) else { continue }
            let reconciled = ModelBundles.reconciledPlan(tierState, for: tier)
            if reconciled.repos.map(\.repoID) != tierState.repos.map(\.repoID) {
                persisted.tiers[tierRaw] = reconciled
                changed = true
            }
        }
        if changed { persistLocked() }
        lock.unlock()
    }

    /// The same prune for one tier, at the refresh point: the top
    /// of buildPlan, so a plan refresh never merges the current
    /// catalogue into a plan still carrying retired entries.
    /// Call WITHOUT the lock held.
    private func reconcilePlan(tier: PlannerTier) {
        lock.lock()
        if let tierState = persisted.tiers[tier.rawValue] {
            let reconciled = ModelBundles.reconciledPlan(tierState, for: tier)
            if reconciled.repos.map(\.repoID) != tierState.repos.map(\.repoID) {
                persisted.tiers[tier.rawValue] = reconciled
                persistLocked()
            }
        }
        lock.unlock()
    }

    // MARK: - Download-death evidence (Build 10)

    /// UserDefaults flag set while a bundle download run is active
    /// and cleared on EVERY orderly stop path (finish, failure,
    /// space block). If it is still set when a new process loads
    /// the persisted state, the previous process vanished mid-run
    /// — crash, jetsam, force-quit or system termination — with no
    /// error shown, which is exactly André's Build 9 report.
    private static let runActiveDefaultsKey = "bundleDownloadRunActive"

    /// Set at init when the previous process died mid-download;
    /// surfaced in the UI at launch and recorded to
    /// Documents/download-deaths.jsonl. Nil on a clean start.
    private(set) var previousInterruptionNote: String?

    private func capturePreviousDownloadDeath() {
        // Build 17: the launch repair scan also arms the flag +
        // breadcrumb (stage "launch-scan-verifying"), so a death
        // is evidenced in two shapes — mid-download (incomplete
        // files remain) and mid-scan (files all complete, but a
        // bundles breadcrumb was left behind). Either shape with
        // the flag still set means the previous process vanished.
        let crumb = DownloadBreadcrumb.read()
        let tierState = persisted.activeTier.flatMap { persisted.tiers[$0] }
        let hasIncomplete = tierState?.repos.contains(where: {
            $0.files.contains { !$0.completed }
        }) ?? false
        guard UserDefaults.standard.bool(forKey: Self.runActiveDefaultsKey),
              hasIncomplete || crumb?.downloader == "bundles"
        else { return }
        let done = tierState?.repos.reduce(0) {
            $0 + $1.files.filter { $0.completed }.count
        } ?? 0
        let total = tierState?.repos.reduce(0) { $0 + $1.files.count } ?? 0
        var note = hasIncomplete
            ? "The app closed or was killed during the last bundle "
                + "download (\(done) of \(total) files complete). It resumed "
                + "from the saved state — no files were lost."
            : "The app closed or was killed during the launch file check. "
                + "The check runs again at the next launch — no files were lost."
        // Build 10 (synthesis fix 11): the breadcrumb names where
        // it died — stage, file, memory and thermal state — the
        // detail that separates a hash-phase jetsam from a
        // transfer-phase one.
        if let crumb = DownloadBreadcrumb.read(), crumb.downloader == "bundles" {
            note += " Last stage: \(crumb.stage)"
                + (crumb.fileName.map { " (\($0))" } ?? "")
                + ", memory \(crumb.footprintMB) MB, thermal \(crumb.thermal)."
        }
        previousInterruptionNote = note
        DownloadDeathRecorder.record(
            downloader: "ModelDownloader",
            detail: "run-active flag still set at launch; \(note)")
        DownloadBreadcrumb.clear()
    }

    /// Writes this downloader's download-in-progress breadcrumb
    /// (synthesis fix 11). Called at run start and on each file
    /// begin; cleared on every orderly stop.
    private func writeDownloadBreadcrumb(stage: String, fileName: String?) {
        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        let bytes = persisted.tiers[currentTier?.rawValue ?? ""].map { tierState in
            tierState.repos.reduce(Int64(0)) { $0 + $1.files.reduce(Int64(0)) { $0 + $1.bytesDownloaded } }
        } ?? 0
        lock.unlock()
        DownloadBreadcrumb.write(
            downloader: "bundles", stage: stage, fileName: fileName, bytes: bytes)
    }

    private static func setRunActiveFlag(_ active: Bool) {
        UserDefaults.standard.set(active, forKey: runActiveDefaultsKey)
    }

    // MARK: - Public entry points

    /// Starts (or resumes) the download for `tier`. Safe to call while
    /// a download is already running — it just re-emits the snapshot.
    ///
    /// Build 8: when a persisted plan exists, the run resumes from it
    /// IMMEDIATELY — the first background task is created/adopted
    /// before any foreground work happens. Builds ≤7 awaited the
    /// HF plan fetch (a foreground `URLSession.shared` call) and then
    /// the multi-GB validation scan before creating the first task,
    /// so an app backgrounded or terminated during that window had
    /// NO background task at all and the download sat at 0 KB
    /// forever (the SiteSpike failure class). The plan refresh and
    /// the validation scan now run opportunistically in the
    /// background (see `refreshPlanAndValidate`); anything they
    /// invalidate is picked up by the still-running run's advance.
    /// Only a first-ever download (no persisted plan) still builds
    /// the plan first — there is nothing to resume without one, and
    /// that path is a foreground user tap.
    func start(tier: PlannerTier) {
        lock.lock()
        if running {
            lock.unlock()
            emitSnapshot()
            return
        }
        lastFailureMessage = nil
        spaceBlock = nil
        persisted.activeTier = tier.rawValue
        persistLocked()
        lock.unlock()
        activateRun(tier: tier, notify: true, refreshInBackground: hasPersistedPlan(tier: tier))
        #if canImport(UIKit)
        // Build 10: this is the user-initiated entry (Download /
        // Repair taps) — submit the visible continued-processing
        // task. Restore/repair-scan activations deliberately do
        // not submit (no user action, possibly a background wake).
        DownloadVisibility.begin(
            owner: "bundles", title: "SongSpike models", subtitle: "Starting…")
        #endif
    }

    /// Synchronous locked accessor for the BG task's launch
    /// handler: is a bundle download run active right now?
    func isRunActive() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    /// Build 25: the folder names a LIVE run may be writing
    /// into right now — the orphan cleanup's protection set
    /// (ModelCleanup). Empty when no run is active: a persisted
    /// plan alone does NOT protect, because a stale plan's
    /// completed folders are exactly what the cleanup exists to
    /// reclaim (the Build ≤22 turbo on a phone whose catalogue
    /// moved to the 4-bit DiT in Build 23).
    func activeRunFolderNames() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        guard running,
              let activeRaw = persisted.activeTier,
              let tierState = persisted.tiers[activeRaw]
        else { return [] }
        return Set(tierState.repos.map(\.repoID).map {
            $0.split(separator: "/").last.map(String.init) ?? $0
        })
    }

    /// Launch-time restore: re-attaches to the background session and,
    /// if the persisted state shows an incomplete download for the
    /// active tier, resumes it without the user re-tapping Download —
    /// adopting a still-running background task when one exists. The
    /// storage gate applies here too: if the device cannot hold the
    /// remaining bytes, the resume does not start and the snapshot
    /// carries the specific not-enough-space state instead.
    ///
    /// Build 8: called from the app delegate as well as the view
    /// model (see SongSpikeApp.swift), so a background relaunch for
    /// download events re-attaches even when no UI is created; and
    /// the resume itself no longer waits on the foreground plan
    /// fetch / validation scan (see `start`).
    func restore() {
        _ = ensureSession()
        lock.lock()
        guard let activeRaw = persisted.activeTier,
              let tier = PlannerTier(rawValue: activeRaw),
              !running,
              let tierState = persisted.tiers[activeRaw],
              tierState.repos.contains(where: {
                  $0.files.contains { !$0.completed }
              })
        else {
            lock.unlock()
            emitSnapshot()
            return
        }
        lock.unlock()
        activateRun(tier: tier, notify: false, refreshInBackground: true)
    }

    /// Shared run activation (Build 8). Sets the run state, then
    /// either proceeds at once from the persisted plan (refreshing
    /// it opportunistically in the background) or — only when no
    /// plan exists yet — builds the plan first and proceeds after.
    private func activateRun(tier: PlannerTier, notify: Bool, refreshInBackground: Bool) {
        let session = ensureSession()
        lock.lock()
        if running {
            lock.unlock()
            emitSnapshot()
            return
        }
        running = true
        currentTier = tier
        lastProgressAt = Date()
        // Build 26: a fresh run gets a fresh failover budget.
        failoverAttemptsThisRun = 0
        lastFailoverAttemptAt = nil
        failoverEvaluationInFlight = false
        rateSamples = []
        currentTaskBeganAt = nil
        // Build 30: and a fresh plan-gap recovery budget.
        planGapRecoveryAttempted = false
        lock.unlock()
        // Build 10: mark the run active for download-death
        // detection — cleared on every orderly stop path.
        Self.setRunActiveFlag(true)
        writeDownloadBreadcrumb(stage: "downloading", fileName: nil)
        emitSnapshot()
        if refreshInBackground {
            proceedWithRun(session: session, notify: notify)
            Task {
                // Build 10: race the sources first, so the plan
                // refresh below and every task created from here on
                // use the measured winner. The first task was already
                // created/adopted above from the persisted winner —
                // the probe never delays it.
                await self.resolveRunSource()
                await self.refreshPlanAndValidate(tier: tier)
            }
        } else if hasPersistedPlan(tier: tier) {
            proceedWithRun(session: session, notify: notify)
        } else {
            Task {
                // Build 10: race BEFORE the first-ever plan fetch,
                // so the plan and the files come from the same
                // (fastest measured) source.
                await self.resolveRunSource()
                do {
                    try await self.buildPlan(tier: tier, source: self.currentRunSource())
                } catch {
                    self.finishRun(with: .failure(error))
                    return
                }
                _ = await self.validateCompletedFilesOnHashQueue(tier: tier)
                self.proceedWithRun(session: session, notify: notify)
            }
        }
    }

    // MARK: - Source racing (Build 10)

    /// The source new tasks for this run use: the manual override
    /// first, then this run's race winner, then the persisted
    /// winner, then huggingface.co.
    private func currentRunSource() -> DownloadSource {
        if let forced = SourceRacer.preference().forcedSource {
            return forced
        }
        lock.lock()
        let resolved = runSource
        lock.unlock()
        return resolved ?? SourceRacer.activeSource()
    }

    /// Synchronous locked stores (NSLock is unavailable in async
    /// contexts — the Build 7 lesson, applied to the race paths).
    private func setRunSource(_ source: DownloadSource) {
        lock.lock()
        runSource = source
        lock.unlock()
    }

    private func storeRaceResult(_ result: SourceRaceResult) {
        lock.lock()
        runSource = result.source
        lastRace = result
        lock.unlock()
    }

    /// Runs the source race for the active tier and stores the
    /// winner as the run source. With a manual override there is
    /// nothing to measure — the pinned source applies at once.
    private func resolveRunSource() async {
        if let forced = SourceRacer.preference().forcedSource {
            setRunSource(forced)
            recreatePendingTasksFromCurrentSource()
            emitSnapshot()
            return
        }
        #if canImport(UIKit)
        // Build 11 (review A5): never race inside a background
        // wake — probes over a suspended/short-lived process fail
        // or time out, and Build 10 let that all-failed result
        // overwrite a measured winner. The persisted winner (or
        // default) serves this wake; the next foreground run races
        // again.
        let appState = await UIApplication.shared.applicationState
        if appState == .background { return }
        #endif
        guard let sample = probeSample() else { return }
        let result = await SourceRacer.race(sample: sample)
        storeRaceResult(result)
        // Build 11 (P0.5): tasks created before the race finished
        // are bound to the pre-race source — recreate the pending
        // ones from the measured winner so the race actually
        // governs where the bytes come from.
        recreatePendingTasksFromCurrentSource()
        emitSnapshot()
    }

    /// The race's probe sample: the largest file still to download
    /// in the persisted plan. Before any plan exists (first-ever
    /// download), the first repo's weights file stands in — the
    /// probe is a ranged request, and if that name ever stopped
    /// resolving, both probes fail by measurement and the race
    /// keeps the huggingface.co default.
    private func probeSample() -> SourceRacer.SampleFile? {
        lock.lock()
        defer { lock.unlock() }
        guard let tier = currentTier else { return nil }
        var candidates: [SourceRacer.SampleFile] = []
        if let tierState = persisted.tiers[tier.rawValue] {
            for repoState in tierState.repos {
                for file in repoState.files
                where !file.completed && !file.landedPendingValidation {
                    candidates.append(SourceRacer.SampleFile(
                        repoID: repoState.repoID,
                        revision: ModelBundles.revision(for: repoState.repoID),
                        name: file.name, size: file.size))
                }
            }
        }
        if let sample = SourceRacer.probeSample(from: candidates) {
            return sample
        }
        guard let firstRepo = ModelBundles.repos(for: tier).first else { return nil }
        return SourceRacer.SampleFile(
            repoID: firstRepo.repoID, revision: firstRepo.revision,
            name: "model.safetensors", size: -1)
    }

    /// The user changed the source preference (Auto / Hugging Face
    /// / Mirror) in the download UI. A pinned source applies to the
    /// next task created; switching back to Auto re-races while a
    /// run is active. Hash-verified files are never affected, and a
    /// pending file whose resume data belongs to the old source
    /// restarts clean from the new one (see `beginFile`).
    func noteSourcePreferenceChanged() {
        if let forced = SourceRacer.preference().forcedSource {
            lock.lock()
            runSource = forced
            lock.unlock()
            // Build 11 (P0.5): a pinned source applies to pending
            // tasks too, not just to tasks created later.
            recreatePendingTasksFromCurrentSource()
            emitSnapshot()
            return
        }
        lock.lock()
        runSource = nil
        let active = running
        lock.unlock()
        emitSnapshot()
        if active {
            Task { await self.resolveRunSource() }
        }
    }

    /// Build 26: a fresh source race after the watchdog judged
    /// the live source degraded (the pure gates live in
    /// SourceFailover). Foreground only, like the run-start race —
    /// probes attempted inside a background wake fail or time out
    /// and would poison the decision; the attempt is recorded
    /// only when the race actually runs. On a switch the whole
    /// run moves: the race result becomes the run source, the
    /// pending tasks are recreated from it, and the LIVE task is
    /// cancelled by producing resume data — that data is bound
    /// to the old source, so `makeTask` discards it and the file
    /// restarts from the new source (the honest cost the
    /// switch-advantage gate already priced in). Completed,
    /// hash-verified files are never touched.
    private func performFailoverRace(sustainedRate: Double) async {
        #if canImport(UIKit)
        let appState = await UIApplication.shared.applicationState
        if appState == .background {
            setFailoverEvaluationInFlight(false)
            return
        }
        #endif
        recordFailoverAttempt()
        defer { setFailoverEvaluationInFlight(false) }
        guard isRunActive(), let sample = probeSample() else { return }
        let result = await SourceRacer.race(sample: sample)
        let state = failoverStateSnapshot()
        guard state.stillRunning,
              SourceFailover.shouldSwitch(
                raceWinner: result.source, current: state.currentSource,
                raceSpeed: result.bytesPerSecond,
                sustainedRate: sustainedRate)
        else { return }
        storeRaceResult(result)
        switchLiveTaskToCurrentSource()
        recreatePendingTasksFromCurrentSource()
        emitSnapshot()
    }

    /// Synchronous locked helpers for the async failover path —
    /// NSLock is unavailable in async contexts (the Build 7
    /// lesson, relearned by Build 26's first CI compile).
    private func setFailoverEvaluationInFlight(_ value: Bool) {
        lock.lock()
        failoverEvaluationInFlight = value
        lock.unlock()
    }

    /// Records a failover race that is actually running (the
    /// attempt budget + cooldown are spent here, never on a
    /// background-skipped evaluation).
    private func recordFailoverAttempt() {
        lock.lock()
        failoverAttemptsThisRun += 1
        lastFailoverAttemptAt = Date()
        lock.unlock()
    }

    /// The switch decision's inputs, read under the lock: is the
    /// run still alive, and which source is it effectively on.
    private func failoverStateSnapshot() -> (stillRunning: Bool, currentSource: DownloadSource) {
        lock.lock()
        defer { lock.unlock() }
        return (running, liveTaskSource ?? runSource ?? SourceRacer.activeSource())
    }

    /// Cancels the live task so the run restarts its file from
    /// the (new) current source. Mirrors the watchdog's stall
    /// cancel: never a plain cancel — resume data is produced and
    /// stored the moment it arrives — and
    /// `sourceSwitchCancelPending` tells the error callback to
    /// restart the file instead of failing the run with the
    /// cancellation error.
    private func switchLiveTaskToCurrentSource() {
        lock.lock()
        guard running, let task = currentDownloadTask else {
            lock.unlock()
            return
        }
        sourceSwitchCancelPending = true
        let tier = currentTier
        let repoID = currentRepoID
        let fileName = currentFileName
        lock.unlock()
        task.cancel(byProducingResumeData: { [weak self] data in
            guard let self, let data, !data.isEmpty,
                  let tier, let repoID, let fileName else { return }
            self.lock.lock()
            self.updateFileLocked(tier: tier, repoID: repoID, fileName: fileName) { state in
                state.resumeData = data
            }
            self.persistLocked()
            self.lock.unlock()
        })
    }

    /// Opportunistic plan refresh + repair validation (Build 8),
    /// always off the run's critical path: refreshes per-file sizes
    /// and expected hashes from HF (idempotent; offline is fine —
    /// the persisted plan is enough to resume its files), then runs
    /// the Build 4 validation scan. If the scan invalidated files
    /// while a run is active, the run's advance logic is reconciled
    /// so the invalidated files re-download within the same run; if
    /// the run ended meanwhile, a fresh background-capable run is
    /// activated for them.
    private func refreshPlanAndValidate(tier: PlannerTier) async {
        #if canImport(UIKit)
        // Build 10 (synthesis fix 10): no plan-refresh/scan work in
        // background wakes — the wake exists to deliver download
        // events; the refresh runs at the next foreground start.
        let appState = await UIApplication.shared.applicationState
        if appState == .background { return }
        #endif
        // Build 7 (review fix 6): mark validating BEFORE the
        // network buildPlan, so Generate stays gated for the whole
        // window in which the scan could still delete files.
        setValidating(true)
        try? await buildPlan(tier: tier, source: currentRunSource())
        let invalidated = await validateCompletedFilesOnHashQueue(tier: tier)
        if isRunActive(tier: tier) {
            if let session {
                reconcileAndAdvance(session: session)
            }
        } else if !invalidated.isEmpty {
            activateRun(tier: tier, notify: false, refreshInBackground: false)
        }
    }

    /// Synchronous locked accessor (NSLock is unavailable in async
    /// contexts): is a run for this tier currently active?
    private func isRunActive(tier: PlannerTier) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running && currentTier == tier
    }

    /// True when any plan state exists for the tier. Synchronous
    /// locked accessor (NSLock is unavailable in async contexts).
    private func hasPersistedPlan(tier: PlannerTier) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return persisted.tiers[tier.rawValue] != nil
    }

    /// Launch-time repair scan (Build 4): validates the tier's
    /// completed files WITHOUT starting a download for files that are
    /// merely not downloaded yet. Only files the scan itself finds
    /// corrupt are invalidated — and those it re-downloads through
    /// the normal run (storage gate included). This is the path that
    /// repairs André's device: `restore()` early-returns when every
    /// file is marked complete, corrupt turbo file included, so the
    /// scan has to run even when there is nothing "incomplete".
    /// No-op while a run is active — a run validates before it
    /// proceeds anyway.
    func repairScan(tier: PlannerTier) {
        lock.lock()
        let isRunning = running
        lock.unlock()
        guard !isRunning else { return }
        Task {
            #if canImport(UIKit)
            // Build 10 (synthesis fix 10): no scan work in
            // background wakes (see refreshPlanAndValidate).
            let appState = await UIApplication.shared.applicationState
            if appState == .background { return }
            #endif
            // Build 17 (iPhone freeze review, synthesis #1/#4/#5):
            // the launch scan is now LOCAL-ONLY and EVIDENCED.
            // - No network plan fetch: Builds ≤ 16 fetched all
            //   four repos' plans from HF at every launch before
            //   validating; the plan refresh belongs to actual
            //   download runs (refreshPlanAndValidate keeps it).
            //   The persisted plan already carries the expected
            //   sizes/hashes the scan checks against.
            // - No setValidating(true) up front: the flag is
            //   raised by validateCompletedFiles when the hash
            //   job actually RUNS — Builds ≤ 16 raised it before
            //   queueing, and the HashScheduler gate could then
            //   hold "Verifying files…" up for a whole transfer
            //   with no hash running.
            // - The scan arms the download-death evidence (run-
            //   active flag + breadcrumb, stage
            //   "launch-scan-verifying") for its duration:
            //   Builds ≤ 16 ran it with running == false, so a
            //   jetsam/watchdog death mid-scan left no trace —
            //   the scan window was invisible to the app's own
            //   diagnostics (Claude F4).
            Self.setRunActiveFlag(true)
            DownloadBreadcrumb.write(
                downloader: "bundles", stage: "launch-scan-verifying",
                fileName: nil, bytes: 0)
            let invalidated = await self.validateCompletedFilesOnHashQueue(tier: tier)
            // Disarm — unless a real run took over meanwhile
            // (its own evidence lifecycle owns the flag/crumb
            // now), or the crumb is the Gemma downloader's.
            if !self.isRunActive() {
                Self.setRunActiveFlag(false)
                if DownloadBreadcrumb.read()?.downloader == "bundles" {
                    DownloadBreadcrumb.clear()
                }
            }
            guard !invalidated.isEmpty else {
                self.emitSnapshot()
                return
            }
            // Re-download only what the scan invalidated (storage
            // gate included, via the ordinary run path).
            self.activateRun(tier: tier, notify: false, refreshInBackground: false)
        }
    }

    /// Manual single-file repair (Build 4): the file behind the UI's
    /// Repair button after a generation load failure named it. The
    /// on-disk copy is deleted, its state reset (validation failure
    /// count included — a manual repair is a fresh attempt), the
    /// repo's `.complete` marker removed, and a normal run started
    /// to re-download just that file.
    func repairFile(tier: PlannerTier, fileName: String) {
        lock.lock()
        var repoID: String?
        if let tierState = persisted.tiers[tier.rawValue] {
            for repoState in tierState.repos
            where repoState.files.contains(where: { $0.name == fileName }) {
                repoID = repoState.repoID
                break
            }
        }
        lock.unlock()
        guard let repoID else {
            // Not in the stored plan (shouldn't happen) — a plain
            // start still re-plans and downloads what's missing.
            start(tier: tier)
            return
        }
        let repo = BundleRepo(repoID: repoID, approxMegabytes: 0)
        let directory = ModelBundles.repoDirectory(repo)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(fileName))
        deleteMarker(for: repo)
        lock.lock()
        updateFileLocked(tier: tier, repoID: repoID, fileName: fileName) { state in
            state.completed = false
            state.landedPendingValidation = false
            state.bytesDownloaded = 0
            state.resumeData = nil
            state.hashVerified = false
            state.integrityFailures = 0
        }
        if !repairFileNames.contains(fileName) {
            repairFileNames.append(fileName)
        }
        persistLocked()
        lock.unlock()
        emitSnapshot()
        start(tier: tier)
    }

    /// Build 7: locked validating-flag setter with snapshot emit, so
    /// callers can mark the scan active before their first await.
    private func setValidating(_ value: Bool) {
        lock.lock()
        validating = value
        lock.unlock()
        emitSnapshot()
    }

    /// Validates every file the state calls complete for the tier
    /// (Build 4 repair scan): size truth first, the safetensors
    /// header check for `*.safetensors`, and SHA-256 for copies that
    /// carry an expected hash but were never hash-verified. A file
    /// that fails is deleted and invalidated (returned, in scan
    /// order) so the normal flow re-downloads only it — unless it
    /// has already failed validation twice, in which case automatic
    /// repair stops and the file waits for the manual Repair action
    /// instead of looping. Synchronous file work; callers run it off
    /// the main thread (the start/restore/repairScan tasks).
    /// Build 10 (synthesis fix 1): the scan, routed through the
    /// one serial `.utility` hash queue like every other hash —
    /// the Build 9 scan hashed inline on its caller's thread,
    /// concurrently with the deferred validations.
    private func validateCompletedFilesOnHashQueue(tier: PlannerTier) async -> [String] {
        await withCheckedContinuation { continuation in
            HashScheduler.submit { [weak self] in
                guard let self else {
                    continuation.resume(returning: [])
                    return
                }
                continuation.resume(returning: self.validateCompletedFiles(tier: tier))
            }
        }
    }

    @discardableResult
    private func validateCompletedFiles(tier: PlannerTier) -> [String] {
        lock.lock()
        let tierState = persisted.tiers[tier.rawValue]
        lock.unlock()
        guard let tierState else { return [] }

        lock.lock()
        validating = true
        lock.unlock()
        emitSnapshot()
        defer {
            lock.lock()
            validating = false
            lock.unlock()
            emitSnapshot()
        }

        var invalidated: [String] = []
        // Build 30 (defence in depth): iterate the tier's
        // CATALOGUE repos and look each up in the plan — never the
        // plan's own repo list. The plan is pruned at load and at
        // every refresh, so the two agree; if a stale entry ever
        // survived anyway, it can no longer be scanned, invalidated
        // or turned into a repair candidate here.
        for repo in ModelBundles.repos(for: tier) {
            guard let repoState = tierState.repos.first(where: { $0.repoID == repo.repoID })
            else { continue }
            let directory = ModelBundles.repoDirectory(repo)
            var repoInvalidated = false
            // Build 11 (A14): a capped (twice-failed) file was
            // invalidated without joining the auto-repair list —
            // the repo marker is still stale and must go.
            var repoMarkerStale = false
            for file in repoState.files where file.completed || file.landedPendingValidation {
                let url = directory.appendingPathComponent(file.name)
                var valid = true
                // Size truth: missing or wrong-sized is corrupt.
                if let diskSize = Self.fileSize(at: url) {
                    if file.size > 0 && diskSize != file.size { valid = false }
                } else {
                    valid = false
                }
                if valid && file.name.hasSuffix(".safetensors") {
                    valid = ModelIntegrity.validateSafetensorsHeader(at: url)
                }
                // Hash check: for completed files, copies never
                // hash-verified; for Build 8 pending files, always —
                // the hash is exactly what their completion waits on.
                if valid, let expected = file.sha256,
                   !file.hashVerified || file.landedPendingValidation {
                    // Claim the file so the deferred validation (and
                    // any concurrent scan) doesn't hash it twice. If
                    // another path holds the claim, it settles the
                    // file — leave it alone here.
                    let claimKey = "\(repoState.repoID)/\(file.name)"
                    lock.lock()
                    let claimed = hashClaims.insert(claimKey).inserted
                    lock.unlock()
                    if claimed {
                        beginValidatingDisplay(fileName: file.name)
                        let hashOK = ModelIntegrity.sha256Hex(
                            ofFileAt: url, progress: validatingProgressHandler()) == expected
                        endValidatingDisplay()
                        lock.lock()
                        hashClaims.remove(claimKey)
                        if hashOK {
                            updateFileLocked(tier: tier, repoID: repoState.repoID, fileName: file.name) { state in
                                state.hashVerified = true
                                if state.landedPendingValidation {
                                    state.landedPendingValidation = false
                                    state.completed = true
                                }
                            }
                            persistLocked()
                        }
                        lock.unlock()
                        valid = hashOK
                    }
                }
                guard !valid else { continue }

                if file.integrityFailures >= 2 {
                    // Build 11 (review A14): a twice-failed file is
                    // NEVER left "completed". Build 10 left the
                    // state untouched for a completed file, the
                    // .complete status outranked the failure
                    // message, modelsReady stayed true, and the
                    // corrupt copy reached the engine — the Build 4
                    // failure mode. Now: the copy is DELETED (so no
                    // size-only path — plan merge, disk adoption —
                    // can resurrect it), the state is plainly
                    // incomplete, the failure is named, and the
                    // repo marker goes. The file is NOT returned as
                    // auto-repairable: automatic repair has stopped
                    // (no scan-triggered loop); the manual Repair —
                    // which resets the failure count — or a fresh
                    // user-started download is the way back.
                    try? FileManager.default.removeItem(at: url)
                    lock.lock()
                    updateFileLocked(tier: tier, repoID: repoState.repoID, fileName: file.name) { state in
                        state.completed = false
                        state.landedPendingValidation = false
                        state.bytesDownloaded = 0
                        state.resumeData = nil
                        state.hashVerified = false
                    }
                    if lastFailureMessage == nil {
                        lastFailureMessage = "A model file is corrupted: \(file.name). "
                            + "Automatic repair has stopped — use Repair to re-download it."
                    }
                    persistLocked()
                    lock.unlock()
                    repoMarkerStale = true
                    continue
                }

                try? FileManager.default.removeItem(at: url)
                lock.lock()
                updateFileLocked(tier: tier, repoID: repoState.repoID, fileName: file.name) { state in
                    state.completed = false
                    state.landedPendingValidation = false
                    state.bytesDownloaded = 0
                    state.resumeData = nil
                    state.hashVerified = false
                    state.integrityFailures += 1
                }
                if !repairFileNames.contains(file.name) {
                    repairFileNames.append(file.name)
                }
                persistLocked()
                lock.unlock()
                repoInvalidated = true
                invalidated.append(file.name)
            }
            if repoInvalidated || repoMarkerStale {
                deleteMarker(for: repo)
            } else {
                // A pending file the scan just settled may have
                // completed the repo.
                writeMarkerIfRepoComplete(tier: tier, repo: repo)
            }
        }
        return invalidated
    }

    // MARK: - Deferred hash validation (Build 8)

    /// Enqueues the deferred SHA-256 validation of a landed file on
    /// the serial validation queue. Called from the completion path
    /// AFTER the next background task has been created, so the hash
    /// never blocks chaining — least of all inside a background
    /// relaunch wake, which iOS keeps short.
    private func enqueueHashValidation(tier: PlannerTier, repoID: String, fileName: String) {
        let claimKey = "\(repoID)/\(fileName)"
        lock.lock()
        guard hashClaims.insert(claimKey).inserted else {
            lock.unlock()
            return
        }
        lock.unlock()
        // Build 10 (synthesis fix 1): ALL hashes route through the
        // one serial .utility hash queue — never concurrent with
        // each other, and gated while a transfer is active unless
        // a BGContinued grant covers the work.
        HashScheduler.submit { [weak self] in
            self?.resolvePendingValidation(
                tier: tier, repoID: repoID, fileName: fileName, claimKey: claimKey)
        }
    }

    // MARK: - Verification display (Build 10 detail)

    private func beginValidatingDisplay(fileName: String) {
        lock.lock()
        validatingFileName = fileName
        validatingFraction = 0
        validatingStartedAt = Date()
        lock.unlock()
        // Breadcrumb follows the phase (synthesis fix 11): a death
        // during hashing reads "verifying", not "downloading".
        writeDownloadBreadcrumb(stage: "verifying", fileName: fileName)
    }

    private func endValidatingDisplay() {
        lock.lock()
        validatingFileName = nil
        validatingFraction = 0
        validatingStartedAt = nil
        lock.unlock()
    }

    /// Hash-progress closure for one file: updates the snapshot's
    /// verifying fields and re-emits at most ~1×/s (or per 2% step),
    /// so the verification phase is visibly alive without flooding
    /// the UI.
    private func validatingProgressHandler() -> (Double) -> Void {
        var lastEmit = Date.distantPast
        var lastFraction = -1.0
        return { [weak self] fraction in
            guard let self else { return }
            self.lock.lock()
            self.validatingFraction = fraction
            self.lock.unlock()
            if fraction - lastFraction >= 0.02
                || Date().timeIntervalSince(lastEmit) >= 1 {
                lastFraction = fraction
                lastEmit = Date()
                self.emitSnapshot()
            }
        }
    }

    /// Settles one pending file: SHA-256 against the HF-published
    /// hash where one exists (files without one were already
    /// size- and header-checked at landing). Pass → the file is
    /// marked complete and its repo marker refreshed. Fail → the
    /// copy is deleted, the failure counted, and the file is
    /// re-downloaded through the normal flow (within the active run
    /// when there is one, otherwise via a fresh background-capable
    /// activation) — unless it has already failed twice, in which
    /// case it waits for the manual Repair like the scan's failures.
    private func resolvePendingValidation(
        tier: PlannerTier, repoID: String, fileName: String, claimKey: String
    ) {
        defer {
            lock.lock()
            hashClaims.remove(claimKey)
            lock.unlock()
            emitSnapshot()
        }
        let repo = BundleRepo(repoID: repoID, approxMegabytes: 0)
        let url = ModelBundles.repoDirectory(repo).appendingPathComponent(fileName)
        let expected = storedSHA256(tier: tier, repoID: repoID, fileName: fileName)
        var valid = true
        if let expected {
            beginValidatingDisplay(fileName: fileName)
            valid = ModelIntegrity.sha256Hex(
                ofFileAt: url, progress: validatingProgressHandler()) == expected
            endValidatingDisplay()
        }

        lock.lock()
        // The scan (or a manual repair) may have settled or reset
        // this file while the hash ran — only settle a file that is
        // still pending.
        let stillPending = persisted.tiers[tier.rawValue]?
            .repos.first { $0.repoID == repoID }?
            .files.first { $0.name == fileName }?
            .landedPendingValidation ?? false
        guard stillPending else {
            // Build 10 (synthesis fix 7): a hash MISMATCH is
            // recorded even when the file is no longer pending —
            // the Build 9 code discarded the result here, so a
            // scan/plan path that had (wrongly) settled the file
            // first made the corrupt copy permanent. If the file
            // currently reads complete but the bytes on disk fail
            // their hash, invalidate it for re-download.
            if !valid {
                var wasCompleted = false
                updateFileLocked(tier: tier, repoID: repoID, fileName: fileName) { state in
                    wasCompleted = state.completed
                    if state.completed {
                        state.completed = false
                        state.hashVerified = false
                        state.bytesDownloaded = 0
                        state.resumeData = nil
                        state.integrityFailures += 1
                    }
                }
                if wasCompleted {
                    if !repairFileNames.contains(fileName) {
                        repairFileNames.append(fileName)
                    }
                    persistLocked()
                    lock.unlock()
                    try? FileManager.default.removeItem(at: url)
                    deleteMarker(for: repo)
                    emitSnapshot()
                    return
                }
            }
            lock.unlock()
            return
        }
        var failures = 0
        if valid {
            updateFileLocked(tier: tier, repoID: repoID, fileName: fileName) { state in
                state.completed = true
                state.landedPendingValidation = false
                if expected != nil {
                    state.hashVerified = true
                }
            }
        } else {
            updateFileLocked(tier: tier, repoID: repoID, fileName: fileName) { state in
                state.completed = false
                state.landedPendingValidation = false
                state.bytesDownloaded = 0
                state.resumeData = nil
                state.hashVerified = false
                state.integrityFailures += 1
                failures = state.integrityFailures
            }
            if !repairFileNames.contains(fileName) {
                repairFileNames.append(fileName)
            }
        }
        // Build 11 (P0.3): the drain ends when the last pending
        // hash settles — close the watchdog's grace window.
        if !hasPendingValidationLocked(tier: tier) {
            validationDrainSince = nil
        }
        persistLocked()
        let isRunning = running && currentTier == tier
        let hasCurrentTask = currentDownloadTask != nil
        lock.unlock()

        if !valid {
            try? FileManager.default.removeItem(at: url)
            deleteMarker(for: repo)
        } else {
            writeMarkerIfRepoComplete(tier: tier, repo: repo)
        }
        emitSnapshot()

        if valid {
            // If this was the last outstanding piece of an active
            // run, the advance logic now finishes it (its finish
            // checks waited for pending validations to settle).
            if isRunning && !hasCurrentTask, let session {
                reconcileAndAdvance(session: session)
            }
        } else if failures < 2 {
            if isRunning && !hasCurrentTask, let session {
                reconcileAndAdvance(session: session)
            } else if !isRunning {
                activateRun(tier: tier, notify: false, refreshInBackground: false)
            }
        } else {
            lock.lock()
            if lastFailureMessage == nil {
                lastFailureMessage = "A model file looks corrupted: \(fileName). "
                    + "It could not be repaired automatically — use Repair to re-download it."
            }
            lock.unlock()
            emitSnapshot()
            // Build 11 (review A15): end the run NOW, with the
            // true reason. Build 10 left it "running" with no task
            // and no way forward until the watchdog stopped it a
            // minute later and mislabelled the corruption a
            // "stall".
            if isRunning && !hasCurrentTask {
                finishRun(with: .failure(ModelDownloaderError.corruptFile(file: fileName)))
            }
        }
    }

    /// Removes a repo's `.complete` marker — the counterpart of
    /// `writeMarkerIfRepoComplete` for when a file is invalidated
    /// (Build 4): while the marker stands, `isTierReady` keeps
    /// reporting the bundle ready and `buildPlan` keeps trusting it.
    private func deleteMarker(for repo: BundleRepo) {
        try? FileManager.default.removeItem(
            at: ModelBundles.repoDirectory(repo).appendingPathComponent(".complete"))
    }

    /// Stores the handler iOS passes to
    /// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`;
    /// `urlSessionDidFinishEvents` invokes it once the system has
    /// delivered every pending event for the background session.
    func setBackgroundCompletionHandler(_ handler: @escaping () -> Void, for identifier: String) {
        guard identifier == Self.backgroundSessionIdentifier else {
            handler()
            return
        }
        _ = ensureSession()
        lock.lock()
        backgroundCompletionHandler = handler
        lock.unlock()
    }

    // MARK: - Session

    private func ensureSession() -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let session { return session }
        let configuration: URLSessionConfiguration
        #if os(iOS)
        configuration = URLSessionConfiguration.background(
            withIdentifier: Self.backgroundSessionIdentifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        #else
        configuration = URLSessionConfiguration.default
        #endif
        #if os(iOS)
        // Read-write in the Apple SDK; swift-corelibs-foundation exposes
        // it get-only, and this session only means anything on iOS.
        configuration.waitsForConnectivity = true
        #endif
        // Build 10 (synthesis fix 4): transfers run one file at a
        // time by design, but cap host connections anyway so a
        // future concurrency change can never stampede the host.
        configuration.httpMaximumConnectionsPerHost = 3
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "com.andrepato.songspike.downloads.delegate"
        let created = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        session = created
        return created
    }

    // MARK: - Storage gate (Build 3)

    /// Free space on the models volume as iOS reports it for important
    /// usage — this counts purgeable space the system can reclaim,
    /// which is the number that decides whether writes will succeed.
    static func availableCapacity() -> Int64? {
        let directory = ModelBundles.modelsDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        if let values = try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        #endif
        if let values = try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityKey]),
           let capacity = values.volumeAvailableCapacity {
            return Int64(capacity)
        }
        return nil
    }

    /// Bytes still to fetch for the tier. Call with lock held.
    /// Build 30: the arithmetic is ModelBundles' pure
    /// `remainingBytes` — summed over CATALOGUE repos only, so the
    /// space gate can never again budget a retired repo's phantom
    /// bytes (Build 29: 4.35 GB of work no run could start).
    private func remainingBytesLocked(tier: PlannerTier) -> Int64 {
        guard let tierState = persisted.tiers[tier.rawValue] else { return 0 }
        return ModelBundles.remainingBytes(in: tierState, for: tier)
    }

    /// Self-locking variant for callers that don't hold the lock.
    private func remainingBytes(tier: PlannerTier) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return remainingBytesLocked(tier: tier)
    }

    /// The pre-flight check. Returns true when the run may proceed.
    /// On insufficient space the run is stopped in the dedicated
    /// space-blocked state (visible, specific, resumable after the
    /// user frees space) and false is returned. When capacity cannot
    /// be measured at all, the run is allowed through — the write
    /// errors, if any, are classified when they happen.
    private func checkSpaceGate(tier: PlannerTier, notify: Bool) -> Bool {
        guard let available = Self.availableCapacity() else { return true }
        let remaining = remainingBytes(tier: tier)
        if available >= remaining + Self.spaceSafetyMargin {
            lock.lock()
            spaceBlock = nil
            lock.unlock()
            return true
        }
        blockRunForInsufficientSpace(neededBytes: remaining, availableBytes: available, notify: notify)
        return false
    }

    /// Stops the run in the insufficient-space state. `notify` also
    /// fires `onFinished` with the specific error (user-initiated
    /// attempts); the launch auto-resume passes false so the message
    /// lives in the models section without an extra error banner.
    private func blockRunForInsufficientSpace(neededBytes: Int64, availableBytes: Int64, notify: Bool) {
        lock.lock()
        let wasRunning = running
        running = false
        currentTaskIdentifier = nil
        currentDownloadTask = nil
        currentRepoID = nil
        currentFileName = nil
        liveTaskSource = nil
        validationDrainSince = nil
        hasBegunFile = false
        // Build 26: no failover state outlives the run.
        sourceSwitchCancelPending = false
        failoverEvaluationInFlight = false
        rateSamples = []
        currentTaskBeganAt = nil
        markTransferInactiveLocked()
        spaceBlock = (needed: neededBytes, available: availableBytes)
        lastFailureMessage = nil
        cachedAvailableCapacity = availableBytes
        lastCapacityCheckAt = Date()
        let handler = finishedHandler
        lock.unlock()
        Self.setRunActiveFlag(false)
        DownloadBreadcrumb.clear()
        stopWatchdog()
        emitSnapshot()
        #if canImport(UIKit)
        if wasRunning {
            DownloadVisibility.end(owner: "bundles", success: false)
        }
        #endif
        if notify && wasRunning {
            handler?(.failure(ModelDownloaderError.insufficientSpace(
                neededBytes: neededBytes, availableBytes: availableBytes)))
        }
    }

    /// After the plan is built: storage gate first, then advance.
    private func proceedWithRun(session: URLSession, notify: Bool) {
        lock.lock()
        guard running, let tier = currentTier else {
            lock.unlock()
            return
        }
        lock.unlock()
        guard checkSpaceGate(tier: tier, notify: notify) else { return }
        startWatchdog()
        // Build 10 (synthesis fix 4): adopt any live tasks FIRST
        // (so nothing is duplicated), then create every remaining
        // file's task NOW, in this process — background wakes
        // later only move/record files and resume these.
        adoptLiveTasks(session: session) { [weak self] in
            guard let self, self.isRunActive() else { return }
            self.createRemainingTasks(session: session, tier: tier)
            self.advanceToNextFile(session: session)
        }
    }

    /// True when an error is a write that failed for lack of space —
    /// POSIX ENOSPC under Cocoa/URL error wrappers (Build 3 routing:
    /// these become the insufficient-space state, not a generic
    /// failure and never a silent stall).
    static func isOutOfSpaceError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == 28 { // ENOSPC
            return true
        }
        if nsError.domain == NSCocoaErrorDomain
            && nsError.code == CocoaError.Code.fileWriteOutOfSpace.rawValue {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isOutOfSpaceError(underlying)
        }
        return false
    }

    // MARK: - Watchdog (Build 3)

    private func startWatchdog() {
        lock.lock()
        lastWatchdogTickAt = Date()
        if watchdogTimer != nil {
            lock.unlock()
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 5, repeating: .seconds(5))
        timer.setEventHandler { [weak self] in
            self?.watchdogTick()
        }
        watchdogTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func stopWatchdog() {
        lock.lock()
        let timer = watchdogTimer
        watchdogTimer = nil
        watchdogCancelPending = false
        lock.unlock()
        timer?.cancel()
    }

    /// Every 5 s while a run is active: if a file has been in flight
    /// for over a minute with zero byte progress, the transfer is
    /// dead — cancel it and stop the run with a visible "stalled"
    /// reason (the cancellation's error callback completes the stop).
    /// If no file is in flight but the run has made no progress for
    /// over a minute after files were begun (a dropped callback),
    /// stop the same way. Either way the UI never sits on a fake
    /// "Downloading" forever.
    private func watchdogTick() {
        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        // Build 10 (synthesis fix 2): suspension detection. The
        // timer cannot fire while the process is suspended, so a
        // tick gap ≫ 5 s means the process was asleep — bytes may
        // legitimately not have moved *in this process's view*
        // while nsurlsessiond kept working, and the Build 8 guard
        // below only covers the case where the counter HAS
        // advanced by the first post-resume tick. On a gap, reset
        // the idle clock and give the transfer a full window.
        let tickGap = Date().timeIntervalSince(lastWatchdogTickAt)
        lastWatchdogTickAt = Date()
        if tickGap > 20 {
            lastProgressAt = Date()
            // Build 26: rate samples spanning a suspension say
            // nothing about the source — start the window over.
            rateSamples = []
            lock.unlock()
            return
        }
        // Build 8: sample the live task's own byte counter first.
        // After a relaunch (or while this process was suspended —
        // a dispatch timer cannot fire in a suspended process, and
        // must not fire spuriously on the first tick after resume),
        // bytes may have advanced without any delegate callback
        // landing here yet; that IS progress, so refresh the idle
        // clock instead of cancelling a healthy transfer.
        if let task = currentDownloadTask {
            let received = task.countOfBytesReceived
            if lastObservedTaskIdentifier != task.taskIdentifier {
                lastObservedTaskIdentifier = task.taskIdentifier
                lastObservedTaskBytes = received
                lastProgressAt = Date()
            } else if received > lastObservedTaskBytes {
                lastObservedTaskBytes = received
                lastProgressAt = Date()
            }
        }
        // Build 26: feed the failover's sustained-rate window —
        // the live task's own byte counter, one sample per tick,
        // pruned to the window plus slack.
        if let task = currentDownloadTask {
            rateSamples.append((at: Date(), bytes: task.countOfBytesReceived))
            let cutoff = Date().addingTimeInterval(
                -(SourceFailover.windowSeconds + 30))
            rateSamples.removeAll { $0.at < cutoff }
        }
        // Build 26: degraded-source failover. The stall logic
        // below only sees ZERO progress; a source crawling at a
        // fraction of its race-probe speed refreshes the idle
        // clock forever (André's Build 25 run: hf-mirror won the
        // probe at 2.3 MB/s, then sustained 0.2 MB/s — "about
        // 10.4 h left" — with no mechanism to reconsider). When
        // the pure policy judges the live source degraded, kick
        // off ONE fresh race; the switch itself is decided in
        // performFailoverRace from the fresh measurements.
        if let tier = currentTier, let beganAt = currentTaskBeganAt,
           currentDownloadTask != nil {
            let now = Date()
            let chosen = SourceRacer.reportedSource(
                liveTaskSource: liveTaskSource, lastRace: lastRace,
                runSource: runSource)
            if SourceFailover.shouldEvaluate(
                now: now,
                taskAgeSeconds: now.timeIntervalSince(beganAt),
                remainingBytes: remainingBytesLocked(tier: tier),
                attemptsThisRun: failoverAttemptsThisRun,
                lastAttemptAt: lastFailoverAttemptAt,
                evaluationInFlight: failoverEvaluationInFlight),
               let rate = SourceFailover.sustainedRate(
                samples: rateSamples, now: now),
               SourceFailover.isDegraded(
                sustainedRate: rate,
                chosenProbeSpeed: chosen.bytesPerSecond) {
                failoverEvaluationInFlight = true
                lock.unlock()
                Task { await self.performFailoverRace(sustainedRate: rate) }
                return
            }
        }
        // Build 30: the plan-gap backstop. A run with no live
        // task, no hash outstanding and a plan that does not cover
        // the catalogue has no work it can ever start — the
        // Build 29 wedge idled exactly there, invisible to the
        // stall logic below because no file had ever begun
        // (hasBegunFile false). The advance now refreshes the
        // plan when it meets this state (recoverFromPlanGap);
        // this is the timed verdict for any gap that path cannot
        // close — the refresh deferred in a background wake, or
        // an offline refresh — so the run still lands in the
        // named planOutOfDate state instead of a fake
        // "Downloading" forever. The validation drain is
        // excluded (hashes outstanding = progress, handled
        // below), and a covered plan keeps the stall logic.
        if currentDownloadTask == nil, let tier = currentTier,
           !hasPendingValidationLocked(tier: tier),
           !planIsCompleteLocked(tier: tier),
           Date().timeIntervalSince(lastProgressAt) > 60 {
            lock.unlock()
            finishRun(with: .failure(ModelDownloaderError.planOutOfDate))
            return
        }
        let idle = Date().timeIntervalSince(lastProgressAt)
        guard idle > 60, hasBegunFile else {
            lock.unlock()
            return
        }
        // Build 11 (P0.3 / review A3): the post-download HASH
        // DRAIN is progress, not a stall. Build 10 cleared the
        // task when the last file landed but left the run
        // "running" while deferred hashes drained on the serial
        // hash queue — and nothing refreshed the idle clock, so
        // 60 s after the last byte the watchdog failed a healthy
        // run as "stalled" (and the failure raced the hashes'
        // quiet completion). While validation is outstanding with
        // no live task — and a hash is actively running, or the
        // drain is still young — refresh the clock and stand down.
        if currentDownloadTask == nil, let tier = currentTier {
            let decision = WatchdogLogic.decision(
                idleSeconds: idle,
                hasBegunFile: hasBegunFile,
                hasLiveTask: false,
                pendingValidation: hasPendingValidationLocked(tier: tier),
                hashRunning: validatingFileName != nil,
                drainAgeSeconds: validationDrainSince.map {
                    Date().timeIntervalSince($0)
                })
            if decision == .validationDrain {
                lastProgressAt = Date()
                lock.unlock()
                return
            }
        }
        if let task = currentDownloadTask {
            watchdogCancelPending = true
            let tier = currentTier
            let repoID = currentRepoID
            let fileName = currentFileName
            lock.unlock()
            // Build 10 (synthesis fix 2): NEVER plain-cancel a
            // background transfer — plain cancel yields no resume
            // data, and the error path then deletes the stored
            // data, restarting a multi-GB file from byte 0 (the
            // single most destructive slow-download mechanism the
            // review found). Cancel by producing resume data and
            // store it the moment it arrives.
            task.cancel(byProducingResumeData: { [weak self] data in
                guard let self, let data, !data.isEmpty,
                      let tier, let repoID, let fileName else { return }
                self.lock.lock()
                self.updateFileLocked(tier: tier, repoID: repoID, fileName: fileName) { state in
                    state.resumeData = data
                }
                self.persistLocked()
                self.lock.unlock()
            })
            return
        }
        let fileName = currentFileName ?? "the current file"
        lock.unlock()
        finishRun(with: .failure(ModelDownloaderError.stalled(file: fileName)))
    }

    // MARK: - Plan

    /// Builds or refreshes the per-file plan for a tier from the HF
    /// blobs API (real byte sizes), merging with stored state so
    /// completed flags and resume data survive, and reconciling with
    /// what is actually on disk (this is also the Build 1 migration:
    /// files Build 1 completed are recognised by size and not fetched
    /// again).
    private func buildPlan(tier: PlannerTier, source: DownloadSource) async throws {
        // Build 30: prune first — the merge below only ever adds
        // or replaces catalogue repos; without the prune a retired
        // entry would ride along in the plan forever.
        reconcilePlan(tier: tier)
        for repo in ModelBundles.repos(for: tier) {
            let fetched: [FileDownloadState]
            do {
                fetched = try await fetchFileList(repoID: repo.repoID, source: source)
            } catch {
                if hasStoredRepo(tier: tier, repoID: repo.repoID) { continue }
                throw error
            }

            let stored = storedFiles(tier: tier, repoID: repo.repoID)

            var merged: [FileDownloadState] = fetched.map { fresh in
                if var existing = stored.first(where: { $0.name == fresh.name }) {
                    existing.size = fresh.size
                    // Build 4: refresh the expected hash from the API
                    // (Build 2/3 state predates it). A refreshed hash
                    // does not un-verify a copy — the flag describes
                    // the on-disk bytes, which did not change.
                    if let sha = fresh.sha256 {
                        existing.sha256 = sha
                    }
                    return existing
                }
                return fresh
            }

            let directory = ModelBundles.repoDirectory(repo)
            let repoComplete = ModelBundles.isDownloaded(repo)
            for index in merged.indices {
                // Build 10 (synthesis fix 7 — CRITICAL): a
                // landed-pending-validation file is NEVER promoted
                // here. The Build 9 merge promoted any size-matching
                // file to completed and cleared its pending flag, so
                // a corrupt right-size file could be marked ready
                // and its deferred hash result discarded — the
                // Build 4 failure mode returning through the Build 8
                // path. The hash decides, always.
                if merged[index].landedPendingValidation { continue }
                let destination = directory.appendingPathComponent(merged[index].name)
                if repoComplete {
                    merged[index].completed = true
                    merged[index].landedPendingValidation = false
                    merged[index].resumeData = nil
                    if merged[index].size > 0 {
                        merged[index].bytesDownloaded = merged[index].size
                    }
                } else if !merged[index].completed,
                          let diskSize = Self.fileSize(at: destination),
                          diskSize > 0,
                          merged[index].size <= 0 || diskSize == merged[index].size {
                    merged[index].completed = true
                    merged[index].landedPendingValidation = false
                    merged[index].bytesDownloaded = diskSize
                    merged[index].resumeData = nil
                }
            }

            storePlan(tier: tier, repoID: repo.repoID, files: merged)
            emitSnapshot()
        }
        refreshMarkers(tier: tier)
    }

    /// Synchronous locked accessors — `buildPlan` is async, and
    /// NSLock's lock/unlock are unavailable from async contexts.

    private func hasStoredRepo(tier: PlannerTier, repoID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return persisted.tiers[tier.rawValue]?.repos
            .contains { $0.repoID == repoID } ?? false
    }

    private func storedFiles(tier: PlannerTier, repoID: String) -> [FileDownloadState] {
        lock.lock()
        defer { lock.unlock() }
        return persisted.tiers[tier.rawValue]?.repos
            .first { $0.repoID == repoID }?.files ?? []
    }

    private func storePlan(tier: PlannerTier, repoID: String, files: [FileDownloadState]) {
        lock.lock()
        var tierState = persisted.tiers[tier.rawValue] ?? TierDownloadState()
        if let existing = tierState.repos.firstIndex(where: { $0.repoID == repoID }) {
            tierState.repos[existing].files = files
        } else {
            tierState.repos.append(RepoDownloadState(repoID: repoID, files: files))
        }
        persisted.tiers[tier.rawValue] = tierState
        // Plan building is run progress too — don't let the watchdog
        // mistake a slow plan fetch for a stalled transfer.
        lastProgressAt = Date()
        persistLocked()
        lock.unlock()
    }

    private struct HFModelInfo: Decodable {
        struct Sibling: Decodable {
            struct LFS: Decodable {
                let sha256: String?
            }
            let rfilename: String
            let size: Int64?
            let lfs: LFS?
        }
        let siblings: [Sibling]
    }

    /// File list WITH byte sizes (`?blobs=true` adds `size` to every
    /// sibling) and, for LFS files, the expected SHA-256
    /// (`lfs.sha256` — every safetensors in these repos carries one;
    /// Build 4 verifies landed copies against it). Same file set the
    /// Build 1 downloader fetched: all siblings — turbo:
    /// model.safetensors, config.json, silence_latent.safetensors;
    /// planners + text encoder: + tokenizer.json; VAE: model +
    /// config; plus each repo's small metadata files.
    private func fetchFileList(repoID: String, source: DownloadSource) async throws -> [FileDownloadState] {
        // NOTE (Build 8): this still uses the foreground
        // URLSession.shared — deliberately. Since Build 8 it runs
        // either opportunistically in the background (plan refresh,
        // after the first background task already exists) or on the
        // first-ever download's foreground user tap. It no longer
        // gates resuming/creating background tasks, which was the
        // actual defect; a background-session data task for a tiny
        // JSON fetch would add a second session + delegate surface
        // for no behavioural gain.
        // Build 10: the fetch goes to the run's chosen source, so a
        // run's plan and its files come from the same source (the
        // mirror serves the identical blobs API).
        guard let url = source.planURL(repoID: repoID, revision: ModelBundles.revision(for: repoID)) else {
            throw ModelDownloaderError.fileListFailed(repoID: repoID, underlying: "bad URL")
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let info = try JSONDecoder().decode(HFModelInfo.self, from: data)
            return info.siblings.map {
                var file = FileDownloadState(name: $0.rfilename, size: $0.size ?? -1)
                file.sha256 = $0.lfs?.sha256
                return file
            }
        } catch {
            throw ModelDownloaderError.fileListFailed(repoID: repoID, underlying: "\(error)")
        }
    }

    // MARK: - Run control

    private static func taskKey(repoID: String, fileName: String) -> String {
        "\(repoID)/\(fileName)"
    }

    /// TransferActivity bookkeeping (synthesis fix 1's gate input):
    /// balanced begin/end around this downloader's active transfer.
    /// Call with `lock` held.
    private func markTransferActiveLocked() {
        if !transferMarked {
            transferMarked = true
            TransferActivity.begin()
        }
    }

    /// Call with `lock` held.
    private func markTransferInactiveLocked() {
        if transferMarked {
            transferMarked = false
            TransferActivity.end()
        }
    }

    /// Creates (but does not resume) the background task for one
    /// file and registers it: from resume data when it is usable on
    /// the run's source, else from the pinned URL. Build 10
    /// (synthesis fix 10): resume data is CLEARED once a task has
    /// been created from it — the blob is not re-encoded into every
    /// persist for the file's whole transfer. Call with `lock`
    /// NOT held (it locks internally for the state mutation).
    private func makeTask(
        session: URLSession, tier: PlannerTier, repo: BundleRepo, file: FileDownloadState
    ) -> URLSessionDownloadTask? {
        let source = currentRunSource()
        let canResume = (file.resumeData.map { !$0.isEmpty } ?? false)
            && SourceRacer.canUseResume(
                resumeSourceRaw: file.downloadSource, current: source)
        lock.lock()
        updateFileLocked(tier: tier, repoID: repo.repoID, fileName: file.name) { state in
            state.downloadSource = source.rawValue
            if state.resumeData != nil && !canResume {
                state.resumeData = nil
                state.bytesDownloaded = 0
            }
        }
        let resumeData = canResume ? file.resumeData : nil
        if canResume {
            updateFileLocked(tier: tier, repoID: repo.repoID, fileName: file.name) { state in
                state.resumeData = nil
            }
        }
        persistLocked()
        lock.unlock()
        let task: URLSessionDownloadTask
        if let resumeData {
            task = session.downloadTask(withResumeData: resumeData)
        } else if let url = source.fileURL(repoID: repo.repoID, revision: repo.revision, file: file.name) {
            task = session.downloadTask(with: url)
        } else {
            return nil
        }
        // Build 8: stamp the task so a later process can re-adopt
        // it by identity — resume-data tasks may carry no usable
        // request URL after a relaunch.
        task.taskDescription = Self.taskKey(repoID: repo.repoID, fileName: file.name)
        lock.lock()
        fileTasks[Self.taskKey(repoID: repo.repoID, fileName: file.name)] = task
        // Build 11: remember this task was born in this process —
        // the source-change recreation may only touch these.
        tasksCreatedThisProcess.insert(Self.taskKey(repoID: repo.repoID, fileName: file.name))
        lock.unlock()
        return task
    }

    /// Build 11 (P0.5 / review A4): when the run's source changes
    /// (race result or manual override), the not-yet-started tasks
    /// created from the OLD source are cancelled and recreated from
    /// the new one — Build 10 left them bound to their creation
    /// source, so the "winner" often never served a single byte.
    /// Only tasks created in this process and still suspended are
    /// touched: the live task keeps its source (the snapshot
    /// reports it honestly), and tasks adopted from an earlier
    /// process keep theirs (their in-daemon progress is worth more
    /// than source purity). Recreation goes through `makeTask`, so
    /// resume-data source rules apply unchanged.
    private func recreatePendingTasksFromCurrentSource() {
        guard let session else { return }
        lock.lock()
        let stale: [(key: String, task: URLSessionDownloadTask)] = fileTasks
            .filter { key, task in
                tasksCreatedThisProcess.contains(key) && task.state == .suspended
            }
            .map { (key: $0.key, task: $0.value) }
        for entry in stale {
            fileTasks[entry.key] = nil
        }
        let tier = currentTier
        lock.unlock()
        guard !stale.isEmpty, let tier else { return }
        for entry in stale {
            entry.task.cancel()
        }
        createRemainingTasks(session: session, tier: tier)
    }

    /// Build 10 (synthesis fix 4): create tasks for ALL remaining
    /// files of the tier up front — at run start, in the process
    /// that started the run — instead of one at a time inside
    /// background completion wakes, where tasks created in the
    /// background are treated as discretionary by the system and
    /// crawl. The tasks sit suspended; `beginFile` resumes them
    /// one at a time in plan order, so a background wake only ever
    /// moves/records a landed file and resumes an existing task.
    private func createRemainingTasks(session: URLSession, tier: PlannerTier) {
        lock.lock()
        let tierState = persisted.tiers[tier.rawValue]
        let registered = Set(fileTasks.keys)
        lock.unlock()
        guard let tierState else { return }
        for repo in ModelBundles.repos(for: tier) {
            guard let repoState = tierState.repos.first(where: { $0.repoID == repo.repoID })
            else { continue }
            for file in repoState.files
            where !file.completed && !file.landedPendingValidation {
                let key = Self.taskKey(repoID: repo.repoID, fileName: file.name)
                if registered.contains(key) { continue }
                _ = makeTask(session: session, tier: tier, repo: repo, file: file)
            }
        }
    }

    /// Reconciles the session's live tasks with the plan (the
    /// relaunch case) and advances: adopts live tasks into the
    /// registry, then begins the next incomplete file.
    private func reconcileAndAdvance(session: URLSession) {
        adoptLiveTasks(session: session) { [weak self] in
            self?.advanceToNextFile(session: session)
        }
    }

    /// Build 10 (synthesis fix 8 — adoption hygiene): a task is
    /// adopted ONLY when it is actually live (`.running` /
    /// `.suspended`) AND its `taskDescription` exactly names a
    /// planned file. The Build 8 `count == 1` fallback is gone: it
    /// could adopt a just-FINISHED task as the next file's task and
    /// wedge the run on "Downloading" at 0 B/s forever (review
    /// F7). Duplicates for one file (an interrupted state left
    /// two): the one with more bytes received wins, the other is
    /// cancelled — its progress is superseded by the winner's.
    private func adoptLiveTasks(session: URLSession, completion: @escaping () -> Void) {
        session.getAllTasks { [weak self] tasks in
            guard let self else {
                completion()
                return
            }
            self.lock.lock()
            guard self.running, let tier = self.currentTier else {
                self.lock.unlock()
                completion()
                return
            }
            // The plan's file keys for this tier.
            var planKeys = Set<String>()
            if let tierState = self.persisted.tiers[tier.rawValue] {
                for repoState in tierState.repos {
                    for file in repoState.files {
                        planKeys.insert(Self.taskKey(repoID: repoState.repoID, fileName: file.name))
                    }
                }
            }
            let downloads = tasks.compactMap { $0 as? URLSessionDownloadTask }
            var adopted: [String: URLSessionDownloadTask] = [:]
            var duplicates: [URLSessionDownloadTask] = []
            for task in downloads {
                guard task.state == .running || task.state == .suspended,
                      let description = task.taskDescription,
                      planKeys.contains(description) else { continue }
                if let existing = adopted[description] {
                    if task.countOfBytesReceived > existing.countOfBytesReceived {
                        duplicates.append(existing)
                        adopted[description] = task
                    } else {
                        duplicates.append(task)
                    }
                } else {
                    adopted[description] = task
                }
            }
            for (key, task) in adopted {
                self.fileTasks[key] = task
            }
            self.lock.unlock()
            for duplicate in duplicates {
                duplicate.cancel()
            }
            completion()
        }
    }

    /// Begins the next incomplete file (resuming its pre-created
    /// task), or finishes the run when nothing is left and every
    /// landed file's hash has settled.
    private func advanceToNextFile(session: URLSession) {
        lock.lock()
        guard running, let tier = currentTier else {
            lock.unlock()
            return
        }
        guard let next = nextIncompleteLocked(tier: tier) else {
            // Build 8 finish guards: never finish while a landed
            // file's hash is still outstanding, or while the
            // persisted plan is partial (a process died mid-plan;
            // the background refresh completes it and reconciles
            // again). The run simply stays active meanwhile.
            let pendingValidation = hasPendingValidationLocked(tier: tier)
            let settled = !pendingValidation
                && planIsCompleteLocked(tier: tier)
            // Build 30: the plan-gap branch. No next file and no
            // hash outstanding, yet the plan does not cover the
            // catalogue — the plan is stale or partial and this
            // run can never advance on its own. That is exactly
            // how the Build 29 repair run idled in .downloading
            // forever: its plan named only retired repos, the
            // advance (catalogue-iterating) found nothing, the
            // watchdog's hasBegunFile gate kept it invisible, and
            // no refresh ever ran on that path. Now the gap buys
            // ONE plan refresh; if the gap survives it, the run
            // ends in the named planOutOfDate state (see
            // recoverFromPlanGap). While hashes are outstanding
            // the run is in its validation drain — that settles
            // itself and is NOT a gap.
            let planGap = !pendingValidation && !settled
            let attemptRecovery = planGap && !planGapRecoveryAttempted
            if attemptRecovery { planGapRecoveryAttempted = true }
            lock.unlock()
            if settled {
                finishRun(with: .success(()))
            } else if attemptRecovery {
                recoverFromPlanGap(tier: tier)
            }
            return
        }
        lock.unlock()
        beginFile(session: session, tier: tier, repo: next.repo, file: next.file)
    }

    /// Build 30: the advance found no file to begin while the plan
    /// does not cover the catalogue. Refresh the plan (which also
    /// prunes it to the catalogue); the refresh's own reconcile
    /// advances the run into any files the refreshed plan names.
    /// If the gap survives the refresh — offline, so buildPlan
    /// could not fetch the missing repos' file lists — end the
    /// run in the named planOutOfDate state rather than idling in
    /// .downloading with zero tasks. The watchdog carries the
    /// same verdict as a backstop for gaps this path never sees
    /// (e.g. the refresh was deferred in a background wake).
    private func recoverFromPlanGap(tier: PlannerTier) {
        Task {
            await self.refreshPlanAndValidate(tier: tier)
            if self.planGapPersists(tier: tier) {
                self.finishRun(with: .failure(ModelDownloaderError.planOutOfDate))
            }
        }
    }

    /// Synchronous locked accessor (NSLock is unavailable in
    /// async contexts — the Build 7 lesson): after a plan-gap
    /// recovery refresh, is the run STILL in the gap — active for
    /// this tier, no next file, no hash outstanding, and the plan
    /// still not covering the catalogue?
    private func planGapPersists(tier: PlannerTier) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running && currentTier == tier
            && nextIncompleteLocked(tier: tier) == nil
            && !hasPendingValidationLocked(tier: tier)
            && !planIsCompleteLocked(tier: tier)
    }

    private func beginFile(session: URLSession, tier: PlannerTier, repo: BundleRepo, file: FileDownloadState) {
        // Per-file storage re-check (Build 3): space can shrink while
        // earlier files download; never start a file the device
        // cannot hold the rest of.
        guard checkSpaceGate(tier: tier, notify: true) else { return }
        // Build 10 (synthesis fix 4): the task normally already
        // exists — created up front at run start (or adopted at
        // reconcile) — and is simply resumed here. A registry entry
        // whose task is finished/cancelled is dropped and recreated
        // (the retry paths land here after consuming their task).
        // Creation on this path happens in the foreground flows
        // (start / repair / retry), not in background wakes.
        let key = Self.taskKey(repoID: repo.repoID, fileName: file.name)
        lock.lock()
        var task = fileTasks[key]
        if let existing = task,
           existing.state == .completed || existing.state == .canceling {
            fileTasks[key] = nil
            task = nil
        }
        lock.unlock()
        if task == nil {
            task = makeTask(session: session, tier: tier, repo: repo, file: file)
        }
        guard let task else {
            finishRun(with: .failure(
                ModelDownloaderError.downloadFailed(file: file.name, underlying: "bad URL")))
            return
        }
        lock.lock()
        currentRepoID = repo.repoID
        currentFileName = file.name
        currentTaskIdentifier = task.taskIdentifier
        currentDownloadTask = task
        // Build 26: the failover clock + rate window start with
        // this file's task.
        currentTaskBeganAt = Date()
        rateSamples = []
        // Build 11 (P0.5): the live task's own source, from its
        // request URL — the snapshot reports THIS, not race state.
        liveTaskSource = DownloadSource.source(
            for: task.originalRequest?.url ?? task.currentRequest?.url)
        hasBegunFile = true
        // Build 30: a file beginning IS the gap closing — the
        // plan-gap recovery budget resets with progress.
        planGapRecoveryAttempted = false
        lastProgressAt = Date()
        lastObservedTaskIdentifier = task.taskIdentifier
        lastObservedTaskBytes = task.countOfBytesReceived
        markTransferActiveLocked()
        lock.unlock()
        writeDownloadBreadcrumb(stage: "downloading", fileName: file.name)
        task.resume()
        emitSnapshot()
    }

    /// Advances after the current file landed: next file, or finish.
    private func advanceAfterCurrentFile() {
        lock.lock()
        guard let session else {
            lock.unlock()
            return
        }
        currentTaskIdentifier = nil
        currentDownloadTask = nil
        currentRepoID = nil
        currentFileName = nil
        liveTaskSource = nil
        // Build 11 (P0.3): if hashes are still outstanding, the
        // run is entering its validation drain — the watchdog's
        // grace window starts now.
        if let tier = currentTier, hasPendingValidationLocked(tier: tier),
           validationDrainSince == nil {
            validationDrainSince = Date()
        }
        markTransferInactiveLocked()
        lock.unlock()
        advanceToNextFile(session: session)
    }

    private func finishRun(with result: Result<Void, Error>) {
        lock.lock()
        let wasRunning = running
        running = false
        currentTaskIdentifier = nil
        currentDownloadTask = nil
        currentRepoID = nil
        currentFileName = nil
        liveTaskSource = nil
        validationDrainSince = nil
        hasBegunFile = false
        // Build 26: no failover state outlives the run.
        sourceSwitchCancelPending = false
        failoverEvaluationInFlight = false
        rateSamples = []
        currentTaskBeganAt = nil
        markTransferInactiveLocked()
        switch result {
        case .success:
            lastFailureMessage = nil
            spaceBlock = nil
            persistLocked()
        case .failure(let error):
            if let modelError = error as? ModelDownloaderError {
                lastFailureMessage = modelError.description
            } else {
                lastFailureMessage = error.localizedDescription
            }
        }
        let handler = finishedHandler
        let tier = currentTier
        lock.unlock()
        Self.setRunActiveFlag(false)
        DownloadBreadcrumb.clear()
        stopWatchdog()
        if case .success = result, let tier {
            refreshMarkers(tier: tier)
        }
        emitSnapshot()
        #if canImport(UIKit)
        // Build 10: the visible task ends with the run (the last
        // owner's end completes it; see DownloadVisibility).
        if wasRunning {
            let succeeded: Bool = { if case .success = result { return true }; return false }()
            DownloadVisibility.end(owner: "bundles", success: succeeded)
        }
        #endif
        if wasRunning {
            handler?(result)
        }
    }

    // MARK: - Delegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let match = matchFile(for: downloadTask) else { return }
        lock.lock()
        lastProgressAt = Date()
        updateFileLocked(tier: match.tier, repoID: match.repoID, fileName: match.fileName) { state in
            state.bytesDownloaded = totalBytesWritten
            if state.size <= 0, totalBytesExpectedToWrite > 0 {
                state.size = max(totalBytesExpectedToWrite, totalBytesWritten)
            }
        }
        if Date().timeIntervalSince(lastPersistAt) > 2 {
            persistLocked()
        }
        lock.unlock()
        // Build 10 (synthesis fix 5): progress ticks are coalesced
        // to ~4 Hz — the Build 9 code emitted a full snapshot (and
        // a main-actor hop + Form re-render) per callback.
        emitSnapshotThrottled()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let match = matchFile(for: downloadTask) else {
            // Never fail silently (Build 3): an unmatched completion
            // means a downloaded file could not be placed. Record it
            // where the UI can show it; the temp file is gone when
            // this callback returns, so the file will be re-fetched
            // on the next run.
            lock.lock()
            if lastFailureMessage == nil {
                lastFailureMessage = "A finished download could not be matched to a model file; it will be fetched again on Resume."
            }
            lock.unlock()
            emitSnapshot()
            return
        }
        // The transfer is over whatever happens next: drop the
        // task from the up-front registry (a retry creates a fresh
        // one through beginFile).
        lock.lock()
        let finishedKey = Self.taskKey(repoID: match.repoID, fileName: match.fileName)
        if fileTasks[finishedKey]?.taskIdentifier == downloadTask.taskIdentifier {
            fileTasks[finishedKey] = nil
        }
        lock.unlock()
        let repo = BundleRepo(repoID: match.repoID, approxMegabytes: 0)
        let destination = ModelBundles.repoDirectory(repo).appendingPathComponent(match.fileName)
        var moveError: Error?
        do {
            // The temp file is deleted when this callback returns, so
            // the move must happen here, synchronously.
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            moveError = error
        }

        if let moveError {
            // Out of space is a first-class state, not a generic
            // failure (Build 3) — and a failed move is never swallowed
            // just because the file wasn't the "current" one.
            if Self.isOutOfSpaceError(moveError) {
                blockRunForInsufficientSpace(
                    neededBytes: remainingBytes(tier: match.tier),
                    availableBytes: Self.availableCapacity() ?? 0,
                    notify: true)
            } else {
                lock.lock()
                let isCurrent = running && currentTaskIdentifier == downloadTask.taskIdentifier
                if !isCurrent && lastFailureMessage == nil {
                    lastFailureMessage = "Could not save \(match.fileName): \(moveError.localizedDescription)"
                }
                lock.unlock()
                if isCurrent {
                    finishRun(with: .failure(ModelDownloaderError.downloadFailed(
                        file: match.fileName, underlying: "\(moveError)")))
                } else {
                    emitSnapshot()
                }
            }
            return
        }

        // Verify what landed before calling it complete (Build 3):
        // a short or wrong-sized file must not poison the bundle.
        let landedSize = Self.fileSize(at: destination)
        let expectedSize = storedSize(tier: match.tier, repoID: match.repoID, fileName: match.fileName)
        if let expectedSize, expectedSize > 0, let landedSize, landedSize != expectedSize {
            try? FileManager.default.removeItem(at: destination)
            lock.lock()
            let isCurrent = running && currentTaskIdentifier == downloadTask.taskIdentifier
            lock.unlock()
            if isCurrent {
                finishRun(with: .failure(ModelDownloaderError.downloadFailed(
                    file: match.fileName,
                    underlying: "saved file is \(landedSize) bytes, expected \(expectedSize)")))
            } else {
                lock.lock()
                if lastFailureMessage == nil {
                    lastFailureMessage = "Saved copy of \(match.fileName) had the wrong size and was discarded; it will be fetched again on Resume."
                }
                lock.unlock()
                emitSnapshot()
            }
            return
        }

        // Integrity validation before anything is called complete
        // (Build 4): size alone proved nothing — André's turbo file
        // had the right byte count and a destroyed header. A
        // safetensors must parse structurally, and any file with an
        // HF-published SHA-256 must match it before it may be marked
        // complete (Build 8 defers only WHEN the hash runs, never
        // whether it gates completion). A copy failing the inline
        // structural check is deleted and the file retried once
        // through the normal flow; a second failure stops the run
        // with the corrupt-file error instead of poisoning the
        // bundle.
        // Build 8: only the cheap structural check runs inline.
        // The SHA-256 is deferred until after the next background
        // task has been chained (see the pending-validation path
        // below) — hashing gigabytes inside this callback blocked
        // chaining behind it, and inside a background relaunch wake
        // it could outlast the wake entirely.
        var integrityValid = true
        if match.fileName.hasSuffix(".safetensors") {
            integrityValid = ModelIntegrity.validateSafetensorsHeader(at: destination)
        }
        if !integrityValid {
            try? FileManager.default.removeItem(at: destination)
            lock.lock()
            let isCurrent = running && currentTaskIdentifier == downloadTask.taskIdentifier
            var failures = 0
            updateFileLocked(tier: match.tier, repoID: match.repoID, fileName: match.fileName) { state in
                state.completed = false
                state.landedPendingValidation = false
                state.bytesDownloaded = 0
                state.resumeData = nil
                state.hashVerified = false
                state.integrityFailures += 1
                failures = state.integrityFailures
            }
            if !repairFileNames.contains(match.fileName) {
                repairFileNames.append(match.fileName)
            }
            persistLocked()
            lock.unlock()
            if isCurrent && failures < 2 {
                // Retry the file once, fresh, via the normal flow.
                if let fresh = storedFiles(tier: match.tier, repoID: match.repoID)
                    .first(where: { $0.name == match.fileName }) {
                    beginFile(session: session, tier: match.tier, repo: repo, file: fresh)
                } else {
                    finishRun(with: .failure(ModelDownloaderError.corruptFile(file: match.fileName)))
                }
            } else if isCurrent {
                finishRun(with: .failure(ModelDownloaderError.corruptFile(file: match.fileName)))
            } else {
                lock.lock()
                if lastFailureMessage == nil {
                    lastFailureMessage = "The downloaded copy of \(match.fileName) failed its integrity check and was discarded; it will be fetched again on Resume."
                }
                lock.unlock()
                emitSnapshot()
            }
            return
        }

        lock.lock()
        let isCurrent = running && currentTaskIdentifier == downloadTask.taskIdentifier
        lastProgressAt = Date()
        updateFileLocked(tier: match.tier, repoID: match.repoID, fileName: match.fileName) { state in
            // Build 8: landed, size- and header-checked, hash still
            // outstanding. NOT complete — no marker is written and
            // generation cannot use the file until the deferred
            // validation settles it (integrity rule unchanged).
            state.completed = false
            state.landedPendingValidation = true
            state.resumeData = nil
            if let landedSize {
                state.bytesDownloaded = landedSize
                if state.size <= 0 { state.size = landedSize }
            } else if state.size > 0 {
                state.bytesDownloaded = state.size
            }
        }
        persistLocked()
        lock.unlock()

        emitSnapshot()
        if isCurrent {
            // Chain the NEXT file's background task FIRST, within
            // this wake; the hash runs afterwards on the validation
            // queue and settles this file independently.
            advanceAfterCurrentFile()
        }
        enqueueHashValidation(tier: match.tier, repoID: match.repoID, fileName: match.fileName)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Success is handled in didFinishDownloadingTo; this fires
        // after it (error == nil, ignored) or alone on failure.
        guard let error else { return }
        guard let match = matchFile(for: task) else { return }
        lock.lock()
        let errorKey = Self.taskKey(repoID: match.repoID, fileName: match.fileName)
        if fileTasks[errorKey]?.taskIdentifier == task.taskIdentifier {
            fileTasks[errorKey] = nil
        }
        let isCurrent = running && currentTaskIdentifier == task.taskIdentifier
        // A stray duplicate task for the same file (cancelled during
        // reconcile) must not clobber the live task's progress.
        let isStrayDuplicate = running && !isCurrent
            && currentTaskIdentifier != nil
            && currentTier == match.tier && currentFileName == match.fileName
        if isStrayDuplicate {
            lock.unlock()
            return
        }
        // The watchdog cancelled this task for stalling: the stop is
        // completed below with the stalled reason, not the raw
        // cancellation error (Build 3).
        let watchdogCancel = watchdogCancelPending && isCurrent
        if watchdogCancel {
            watchdogCancelPending = false
        }
        // Build 26: a failover source switch cancelled this task:
        // the run restarts the file from the new source below,
        // it does not stop.
        let sourceSwitch = sourceSwitchCancelPending && isCurrent
        if sourceSwitch {
            sourceSwitchCancelPending = false
        }
        // The resume-data userInfo key, by its documented string value
        // (the NSURLSessionDownloadTaskResumeData constant).
        let resumeData = (error as NSError)
            .userInfo["NSURLSessionDownloadTaskResumeData"] as? Data
        let received = (task as? URLSessionDownloadTask)?.countOfBytesReceived ?? 0
        updateFileLocked(tier: match.tier, repoID: match.repoID, fileName: match.fileName) { state in
            if received > state.bytesDownloaded {
                state.bytesDownloaded = received
            }
            if let resumeData {
                state.resumeData = resumeData
            } else if !watchdogCancel && !sourceSwitch {
                // No resume data from the system: any stored data is
                // stale, so the next attempt restarts this file clean.
                // Build 10 (synthesis fix 2): a watchdog cancel
                // produces its resume data through the cancel
                // completion instead — never delete it here. A
                // Build 26 source-switch cancel does the same.
                state.resumeData = nil
            }
        }
        if isCurrent {
            currentTaskIdentifier = nil
            currentDownloadTask = nil
        }
        persistLocked()
        lock.unlock()
        emitSnapshot()
        if isCurrent {
            if sourceSwitch {
                // Build 26: restart the same file through the
                // normal path. It is still the plan's next
                // incomplete file; makeTask sees its stored
                // resume data belongs to the old source, discards
                // it, and creates the task from the new source.
                advanceToNextFile(session: session)
            } else if watchdogCancel {
                finishRun(with: .failure(ModelDownloaderError.stalled(file: match.fileName)))
            } else if Self.isOutOfSpaceError(error) {
                // A transfer that died because the disk filled is the
                // insufficient-space state, not a generic failure.
                blockRunForInsufficientSpace(
                    neededBytes: remainingBytes(tier: match.tier),
                    availableBytes: Self.availableCapacity() ?? 0,
                    notify: true)
            } else {
                finishRun(with: .failure(ModelDownloaderError.downloadFailed(
                    file: match.fileName, underlying: error.localizedDescription)))
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = backgroundCompletionHandler
        backgroundCompletionHandler = nil
        lock.unlock()
        // Build 10 (synthesis fix 6): Apple's guidance is to invoke
        // the app delegate's completion handler on the main thread
        // — the Build 9 code invoked it directly on the delegate
        // queue (its comment claimed that was safe; both reviewers
        // flagged it). The final file's hash validation does NOT
        // ride this handler: it runs under the BGContinued grant,
        // which spans the whole run until finishRun.
        if let handler {
            DispatchQueue.main.async { handler() }
        }
    }

    // MARK: - State helpers (lock held unless noted)

    private struct FileMatch {
        var tier: PlannerTier
        var repoID: String
        var fileName: String
    }

    /// Matches a delegate callback's task to a planned file: current
    /// task first, then by request URL, then — the relaunch case, where
    /// a task created from resume data has no usable request URL — the
    /// active tier's first incomplete file. That last fallback is exact
    /// because downloads are strictly one task at a time: any live or
    /// just-finished background task belongs to that file.
    private func matchFile(for task: URLSessionTask) -> FileMatch? {
        lock.lock()
        defer { lock.unlock() }
        if running, let tier = currentTier,
           currentTaskIdentifier == task.taskIdentifier,
           let repoID = currentRepoID, let fileName = currentFileName {
            return FileMatch(tier: tier, repoID: repoID, fileName: fileName)
        }
        // Build 10 (synthesis fixes 8 + F16): finishes match by
        // taskDescription — the identity stamped at creation —
        // then by exact request URL (either source, pinned
        // revision). The Build ≤9 fallback "the active tier's
        // first incomplete file" is GONE: it could attribute one
        // file's finished bytes to a different file.
        if let description = task.taskDescription {
            for (tierRaw, tierState) in persisted.tiers {
                guard let tier = PlannerTier(rawValue: tierRaw) else { continue }
                for repoState in tierState.repos {
                    for file in repoState.files
                    where description == Self.taskKey(repoID: repoState.repoID, fileName: file.name) {
                        return FileMatch(tier: tier, repoID: repoState.repoID, fileName: file.name)
                    }
                }
            }
        }
        if let url = task.originalRequest?.url ?? task.currentRequest?.url {
            for (tierRaw, tierState) in persisted.tiers {
                guard let tier = PlannerTier(rawValue: tierRaw) else { continue }
                for repoState in tierState.repos {
                    for file in repoState.files where !file.completed {
                        // Build 10: tasks may come from either
                        // source — match both sources' URLs.
                        if DownloadSource.allCases.contains(where: {
                            $0.fileURL(repoID: repoState.repoID,
                                       revision: ModelBundles.revision(for: repoState.repoID),
                                       file: file.name) == url
                        }) {
                            return FileMatch(tier: tier, repoID: repoState.repoID, fileName: file.name)
                        }
                    }
                }
            }
        }
        return nil
    }

    /// The next incomplete (repo, file) in plan order. Call with lock held.
    /// Build 8: landed-pending-validation files are skipped — their
    /// bytes are on disk; only their hash is outstanding, and the
    /// deferred validation (not a re-download) settles them.
    /// Build 30: the search itself is ModelBundles' pure
    /// `nextIncompleteFile` (catalogue-iterating, host-pinned);
    /// this wrapper only rehydrates the plan's own file state.
    private func nextIncompleteLocked(tier: PlannerTier) -> (repo: BundleRepo, file: FileDownloadState)? {
        guard let tierState = persisted.tiers[tier.rawValue],
              let next = ModelBundles.nextIncompleteFile(in: tierState, for: tier),
              let repo = ModelBundles.repos(for: tier).first(where: { $0.repoID == next.repoID }),
              let file = tierState.repos.first(where: { $0.repoID == next.repoID })?
                .files.first(where: { $0.name == next.fileName })
        else { return nil }
        return (repo, file)
    }

    /// True while any landed file still awaits its deferred hash
    /// validation. Call with lock held. A run must not finish while
    /// this holds — the pending files are not complete yet.
    /// Build 30: ModelBundles' pure `planHasPendingValidation`,
    /// over catalogue repos like everything else now reads.
    private func hasPendingValidationLocked(tier: PlannerTier) -> Bool {
        guard let tierState = persisted.tiers[tier.rawValue] else { return false }
        return ModelBundles.planHasPendingValidation(tierState, for: tier)
    }

    /// True when the persisted plan covers every repo of the tier.
    /// Call with lock held. A run must not finish while this is
    /// false: the state can be a partial plan persisted by a process
    /// that died mid-plan-build, and the background refresh is what
    /// completes it. Build 24: the check itself is ModelBundles'
    /// pure `planCoversCatalogue` (host-pinned), and the snapshot
    /// status now consults it too — through Build 23 only this
    /// finish guard did, which is exactly how a stale plan over an
    /// old catalogue read as "complete" at launch.
    private func planIsCompleteLocked(tier: PlannerTier) -> Bool {
        guard let tierState = persisted.tiers[tier.rawValue] else { return false }
        return ModelBundles.planCoversCatalogue(
            plannedRepoIDs: tierState.repos.map(\.repoID), for: tier)
    }

    /// Call with lock held.
    private func updateFileLocked(
        tier: PlannerTier,
        repoID: String,
        fileName: String,
        _ mutate: (inout FileDownloadState) -> Void
    ) {
        guard var tierState = persisted.tiers[tier.rawValue],
              let repoIndex = tierState.repos.firstIndex(where: { $0.repoID == repoID }),
              let fileIndex = tierState.repos[repoIndex].files
                .firstIndex(where: { $0.name == fileName })
        else { return }
        mutate(&tierState.repos[repoIndex].files[fileIndex])
        persisted.tiers[tier.rawValue] = tierState
    }

    /// Self-locking read of a file's planned size (-1 when unknown).
    private func storedSize(tier: PlannerTier, repoID: String, fileName: String) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return persisted.tiers[tier.rawValue]?
            .repos.first { $0.repoID == repoID }?
            .files.first { $0.name == fileName }?
            .size
    }

    /// Self-locking read of a file's expected SHA-256 (nil when the
    /// plan carries none — non-LFS file, or state not yet refreshed
    /// by a Build 4 plan build).
    private func storedSHA256(tier: PlannerTier, repoID: String, fileName: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return persisted.tiers[tier.rawValue]?
            .repos.first { $0.repoID == repoID }?
            .files.first { $0.name == fileName }?
            .sha256
    }

    private func refreshMarkers(tier: PlannerTier) {
        for repo in ModelBundles.repos(for: tier) {
            writeMarkerIfRepoComplete(tier: tier, repo: repo)
        }
    }

    private func writeMarkerIfRepoComplete(tier: PlannerTier, repo: BundleRepo) {
        lock.lock()
        let complete = persisted.tiers[tier.rawValue]?
            .repos.first { $0.repoID == repo.repoID }
            .map { !$0.files.isEmpty && $0.files.allSatisfy { $0.completed } } ?? false
        lock.unlock()
        guard complete else { return }
        let directory = ModelBundles.repoDirectory(repo)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? Data().write(to: directory.appendingPathComponent(".complete"), options: [.atomic])
    }

    // MARK: - Snapshot

    /// Build 10 (synthesis fix 5): the throttled emit for progress
    /// ticks — at most ~4 per second. State transitions keep using
    /// the immediate `emitSnapshot()`.
    private func emitSnapshotThrottled() {
        lock.lock()
        let elapsed = Date().timeIntervalSince(lastSnapshotEmitAt)
        lock.unlock()
        guard elapsed >= 0.25 else { return }
        emitSnapshot()
    }

    private func emitSnapshot() {
        lock.lock()
        lastSnapshotEmitAt = Date()
        lock.unlock()
        updateCachedCapacity()
        lock.lock()
        let handler = snapshotHandler
        let snapshot = snapshotLocked()
        lock.unlock()
        handler?(snapshot)
        #if canImport(UIKit)
        // Build 10: forward progress to the visible continued-
        // processing task (the box throttles to ~1 report/s).
        if snapshot.isActive {
            DownloadVisibility.report(
                owner: "bundles",
                fraction: snapshot.overallFraction,
                subtitle: snapshot.fileName ?? snapshot.repoLabel ?? "Downloading…")
        }
        #endif
    }

    /// Keeps the snapshot's free-space figure fresh (checked at most
    /// every 5 s) without a syscall on every progress callback.
    private func updateCachedCapacity() {
        lock.lock()
        let stale = Date().timeIntervalSince(lastCapacityCheckAt) > 5
        if stale { lastCapacityCheckAt = Date() }
        lock.unlock()
        guard stale else { return }
        // Build 17 (iPhone freeze review, Claude F1): the
        // capacity query is a documented-slow CacheDelete IPC —
        // it must never run on the emit path's CALLER thread
        // (emitSnapshot is called from the main thread at handler
        // attach / start / restore). Refresh it on a utility
        // queue and store under the lock; the snapshot's figure
        // is a cache by design, so a beat of staleness is fine.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let capacity = Self.availableCapacity() else { return }
            guard let self else { return }
            self.lock.lock()
            self.cachedAvailableCapacity = capacity
            self.lock.unlock()
        }
    }

    /// Call with lock held.
    private func snapshotLocked() -> DownloadSnapshot {
        var snapshot = DownloadSnapshot()
        let tierRaw = currentTier?.rawValue ?? persisted.activeTier ?? ""
        snapshot.tierRawValue = tierRaw
        snapshot.isActive = running
        snapshot.isValidating = validating
        snapshot.availableCapacityBytes = cachedAvailableCapacity
        guard let tierState = persisted.tiers[tierRaw] else {
            snapshot.status = running ? .downloading : .idle
            return snapshot
        }

        var total: Int64 = 0
        var downloaded: Int64 = 0
        var filesTotal = 0
        var filesCompleted = 0
        var filesPendingValidation = 0
        for repoState in tierState.repos {
            for file in repoState.files {
                filesTotal += 1
                if file.completed { filesCompleted += 1 }
                if file.landedPendingValidation { filesPendingValidation += 1 }
                if file.size > 0 {
                    total += file.size
                    downloaded += file.completed ? file.size : min(file.bytesDownloaded, file.size)
                } else if file.completed {
                    total += file.bytesDownloaded
                    downloaded += file.bytesDownloaded
                } else {
                    downloaded += file.bytesDownloaded
                }
            }
        }
        snapshot.bytesTotal = total
        snapshot.bytesDownloaded = downloaded
        snapshot.filesTotal = filesTotal
        snapshot.filesCompleted = filesCompleted
        // Build 11 (P0.5 / review A4): the reported source is the
        // LIVE task's own host while a transfer is running — Build
        // 10 reported the race state, which could name a winner
        // that never served the bytes. Race state is only the
        // fallback when nothing is in flight.
        let sourceDisplay = SourceRacer.reportedSource(
            liveTaskSource: liveTaskSource, lastRace: lastRace, runSource: runSource)
        snapshot.sourceLabel = sourceDisplay.source.label
        snapshot.sourceBytesPerSecond = sourceDisplay.bytesPerSecond
        // Build 10 (download detail): both sources' probe speeds,
        // per-file rows, live speed + ETA, verification visibility.
        let probes = SourceRacer.probeSpeeds()
        snapshot.probeSpeedHF = probes.hf
        snapshot.probeSpeedMirror = probes.mirror
        var rows: [DownloadSnapshot.FileRow] = []
        for repoState in tierState.repos {
            let label = BundleRepo(repoID: repoState.repoID, approxMegabytes: 0).displayName
            for file in repoState.files {
                let rowState: String
                if file.completed {
                    rowState = file.hashVerified ? "verified" : "landed"
                } else if file.landedPendingValidation {
                    rowState = "verifying"
                } else if running, repoState.repoID == currentRepoID, file.name == currentFileName {
                    rowState = "downloading"
                } else if file.bytesDownloaded > 0 {
                    rowState = "partial"
                } else {
                    rowState = "waiting"
                }
                rows.append(DownloadSnapshot.FileRow(
                    name: file.name, label: label,
                    sizeBytes: file.size,
                    bytesDownloaded: file.completed ? file.size : file.bytesDownloaded,
                    state: rowState))
            }
        }
        snapshot.fileRows = rows
        // Live speed: EMA over the state's own byte totals between
        // snapshots. Needs two samples ≥0.5 s apart with bytes
        // actually landing; otherwise the previous figure stands
        // (or "warming up" before the first measurement).
        let now = Date()
        if running {
            if speedSampleBytes >= 0 {
                let dt = now.timeIntervalSince(speedSampleAt)
                let db = downloaded - speedSampleBytes
                if dt >= 0.5, db > 0 {
                    let instant = Double(db) / dt
                    liveSpeedBytesPerSecond = liveSpeedBytesPerSecond > 0
                        ? 0.5 * liveSpeedBytesPerSecond + 0.5 * instant
                        : instant
                    speedSampleBytes = downloaded
                    speedSampleAt = now
                }
            } else {
                speedSampleBytes = downloaded
                speedSampleAt = now
            }
        } else {
            speedSampleBytes = -1
            liveSpeedBytesPerSecond = -1
        }
        snapshot.liveBytesPerSecond = liveSpeedBytesPerSecond
        if liveSpeedBytesPerSecond > 0, total > downloaded {
            snapshot.etaSeconds = Double(total - downloaded) / liveSpeedBytesPerSecond
        }
        if let name = validatingFileName {
            snapshot.verifyingFileName = name
            snapshot.verifyingFraction = validatingFraction
            snapshot.verifyingElapsedSeconds = validatingStartedAt
                .map { now.timeIntervalSince($0) } ?? 0
        }
        snapshot.persistenceError = persistenceError
        // Build 8: while a landed file's deferred hash is
        // outstanding the UI's "Verifying model files…" state is
        // the truth — the bytes are here, the file is not complete.
        if filesPendingValidation > 0 {
            snapshot.isValidating = true
        }
        snapshot.overallFraction = total > 0 ? Double(downloaded) / Double(total) : 0
        // Build 24: completeness is catalogue-relative. A plan
        // persisted by an older build can list a repo set the
        // current catalogue has outgrown (Build 23 swapped the
        // int4 turbo repo): every file in the old plan being
        // complete still left a catalogue repo never downloaded,
        // and the file-count status below read .complete — the
        // view model's modelsReady followed it, the Create guards
        // passed, and the run died mid-run on the missing bundle.
        // The plan now only counts as complete when it also
        // COVERS the catalogue; an uncovered plan degrades to
        // .paused with resumable state, so readiness derived from
        // this status can never read true for such a tier. (The
        // disk-truth gate, ModelBundles.isTierReady, was never
        // fooled — only this snapshot path was.)
        let catalogueCovered = PlannerTier(rawValue: tierRaw)
            .map { planIsCompleteLocked(tier: $0) } ?? false
        snapshot.hasResumableState = !running && filesTotal > 0
            && (filesCompleted < filesTotal || !catalogueCovered)

        // Truthful status (Build 3): derived from the run's actual
        // state, in priority order — a blocked or failed run never
        // reports as downloading.
        if filesTotal > 0 && filesCompleted == filesTotal && catalogueCovered {
            snapshot.status = .complete
        } else if let block = spaceBlock {
            snapshot.status = .insufficientSpace(neededBytes: block.needed, availableBytes: block.available)
        } else if running {
            snapshot.status = .downloading
        } else if let message = lastFailureMessage {
            snapshot.status = .failed(message)
        } else if filesTotal > 0 && (filesCompleted < filesTotal || !catalogueCovered) {
            snapshot.status = .paused
        } else {
            snapshot.status = .idle
        }

        if let repoID = currentRepoID, let fileName = currentFileName,
           let tier = PlannerTier(rawValue: tierRaw) {
            snapshot.repoLabel = ModelBundles.repos(for: tier)
                .first { $0.repoID == repoID }?.displayName
            snapshot.fileName = fileName
            if let file = tierState.repos.first(where: { $0.repoID == repoID })?
                .files.first(where: { $0.name == fileName }), file.size > 0 {
                snapshot.fileFraction = min(Double(file.bytesDownloaded) / Double(file.size), 1)
            }
        }

        // Build 4: the first scan-invalidated file still incomplete
        // is the repair target the UI headlines.
        for name in repairFileNames {
            let stillIncomplete = tierState.repos.contains { repoState in
                repoState.files.contains { $0.name == name && !$0.completed }
            }
            if stillIncomplete {
                snapshot.repairFileName = name
                break
            }
        }
        return snapshot
    }

    // MARK: - Files / persistence

    private static func fileSize(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }

    private static var stateFileURL: URL {
        ModelBundles.modelsDirectory.appendingPathComponent("download-state.json")
    }

    private static func loadPersistedState() -> DownloadStateFile? {
        guard let data = try? Data(contentsOf: stateFileURL),
              let decoded = try? JSONDecoder().decode(DownloadStateFile.self, from: data) else {
            return nil
        }
        return decoded
    }

    /// Call with `lock` held.
    private func persistLocked() {
        lastPersistAt = Date()
        // Build 10 (synthesis fix 10): persistence failures are
        // surfaced (snapshot + log), never `try?`-swallowed — they
        // matter exactly in the low-storage states André has hit,
        // where a silently lost state file loses resume data.
        do {
            let data = try JSONEncoder().encode(persisted)
            try FileManager.default.createDirectory(
                at: ModelBundles.modelsDirectory, withIntermediateDirectories: true)
            try data.write(to: Self.stateFileURL, options: [.atomic])
            persistenceError = nil
        } catch {
            persistenceError = "Download progress could not be saved: \(error.localizedDescription)"
            print("SongSpike: persist failed: \(error)")
        }
    }
}
