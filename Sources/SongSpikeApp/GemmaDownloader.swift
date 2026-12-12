import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Build 9: the Gemma songwriting model — an OPTIONAL, separate
/// download from the ACE-Step bundles, delivered to the same
/// background-download standard Build 8 set for the main bundles:
///
/// - a background URLSession with its own stable identifier
///   (`com.andrepato.songspike.gemma-downloads`), so transfers
///   continue while the app is backgrounded or terminated and are
///   re-adopted on the next launch;
/// - progress + resume state persisted to disk (per-spec state
///   file — `Models/gemma-download-state.json` for the 1B,
///   `Models/gemma-download-state-270m.json` for the 270M) as
///   files land and as resume data is captured;
/// - a storage pre-flight gate before the run starts (remaining
///   bytes vs the volume's available capacity, plus the same
///   512 MB safety margin as the bundle downloader);
/// - every file SHA-256-verified against the publisher's hash
///   before it may count as downloaded — the `.complete` marker is
///   written only when every file has landed AND verified;
/// - a stall watchdog (no byte progress for ~60 s cancels the task
///   into a visible stopped state, never a silent hang).
///
/// It is deliberately a separate session/state from
/// `ModelDownloader`: the ACE-Step path is proven across eight
/// builds and this feature must not be able to break it. The file
/// list, byte sizes and SHA-256 hashes below were verified live
/// against the Hugging Face API on 2026-11-29 (repo revision
/// 2d44e83dc9e80843d22fb941d3d699a0b1351aa6) — pinned in code, so a
/// silent upstream change fails the hash check instead of being
/// trusted.
///
/// Build 10: downloads race huggingface.co vs hf-mirror.com like
/// the bundle downloader (`DownloadSource.swift`) — the run starts
/// by probing both sources with a ranged sample of the weights
/// file, tasks are created from the measured winner (or the manual
/// override), the snapshot shows winner + measured speed, and
/// resume data is source-bound exactly as in `ModelDownloader`.
/// The pinned hashes below are verified regardless of source.
/// Build 10: the songwriting model became the SMALLEST Gemma text
/// model published as MLX 4-bit by mlx-community at the time —
/// `gemma-3-1b-it-4bit` (~772 MB total vs the 4B's 2.6 GB; André's
/// order: smaller download, less memory, doubly so on iPhone).
///
/// Build 17 (André's order, 2026-12-12: "add the smallest Gemma
/// model for writing on iPhone"): the catalogue is now PER-DEVICE.
/// iPhones get `gemma-3-270m-it-4bit` (~190 MB total) — the
/// smallest Gemma published as MLX 4-bit; iPads keep the 1B.
/// Both are the same `gemma3_text` architecture
/// (Gemma3ForCausalLM) the pinned mlx-swift-lm 3.32.3 factory
/// loads (`"gemma3_text"` → Gemma3TextModel, verified in the
/// pinned checkout's LLMModelFactory), and both were converted
/// by mlx-lm with the same file layout. The 270M's config
/// decodes against Gemma3TextConfiguration field by field
/// (hidden 640 / 18 layers / pattern default 6 matches its
/// layer_types; rope_scaling null → nil). Two 270M specifics
/// were verified before wiring it in:
///   - its chat template lives in a separate `chat_template.jinja`
///     file (its tokenizer_config.json carries no inline one);
///     the pinned swift-transformers 1.4.0 local-folder loader
///     merges that file into the tokenizer config (Hub.swift),
///     so the file is IN the download list below;
///   - its tokenizer files are byte-identical to the 1B's
///     (same SHA-256 for tokenizer.model / tokenizer.json —
///     the Gemma 3 family shares the 262,144-token vocabulary).
/// File lists, sizes and SHA-256 verified live against the
/// Hugging Face API: 1B on 2026-11-29 (revision
/// 2d44e83dc9e80843d22fb941d3d699a0b1351aa6), 270M on 2026-12-12
/// (revision ff1143e3a10547c9f2129e94ca37059b096b23f4).
/// Each spec lives in its own folder; a device only ever uses
/// its own spec, and nothing from another spec is deleted.
enum GemmaBundle {

    struct File: Sendable, Equatable {
        var name: String
        var size: Int64
        /// HF-published LFS SHA-256; nil for small non-LFS files
        /// (size check only, same as the bundle repos' metadata).
        var sha256: String?
        /// Plain-words label for the detailed download list.
        var label: String {
            if name == "model.safetensors" { return "Gemma weights" }
            if name.hasPrefix("tokenizer") || name == "special_tokens_map.json" {
                return "Tokenizer"
            }
            return "Model config"
        }
    }

    struct Spec: Sendable {
        var repoID: String
        var revision: String
        /// Human label used in the writing-run log.
        var displayName: String
        /// The model's folder under Models/ — also the repo's
        /// last path component for both specs.
        var folderName: String
        /// Plain-words size for setup / wait copy ("about 0.8 GB").
        var sizeLabel: String
        /// Short form for button/row labels ("≈ 0.8 GB").
        var sizeShortLabel: String
        /// Persisted download-state file name. Build 17: the
        /// state is per-spec — the two catalogues share file
        /// NAMES with different sizes/hashes, so one state file
        /// cannot serve both. The 1B keeps the historical name
        /// (existing devices' state is untouched); the 270M gets
        /// its own.
        var stateFileName: String
        var files: [File]
        var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
    }

    /// The 1B — iPads (and the pre-Build 17 default everywhere).
    static let padSpec = Spec(
        repoID: "mlx-community/gemma-3-1b-it-4bit",
        revision: "2d44e83dc9e80843d22fb941d3d699a0b1351aa6",
        displayName: "Gemma 3 1B IT (MLX 4-bit)",
        folderName: "gemma-3-1b-it-4bit",
        sizeLabel: "about 0.8 GB",
        sizeShortLabel: "≈ 0.8 GB",
        stateFileName: "gemma-download-state.json",
        files: [
            File(name: "config.json", size: 1_098, sha256: nil),
            File(name: "added_tokens.json", size: 35, sha256: nil),
            File(name: "special_tokens_map.json", size: 662, sha256: nil),
            File(name: "model.safetensors.index.json", size: 50_542, sha256: nil),
            File(name: "tokenizer_config.json", size: 1_156_999, sha256: nil),
            File(name: "tokenizer.model", size: 4_689_074,
                 sha256: "1299c11d7cf632ef3b4e11937501358ada021bbdf7c47638d13c0ee982f2e79c"),
            File(name: "tokenizer.json", size: 33_384_568,
                 sha256: "4667f2089529e8e7657cfb6d1c19910ae71ff5f28aa7ab2ff2763330affad795"),
            File(name: "model.safetensors", size: 732_577_304,
                 sha256: "229f1dfe07d60d4af01e7b2e356b3d33f00c2c1c1b02394d7b3a70e6700405de"),
        ])

    /// The 270M — iPhones (Build 17). Download order mirrors the
    /// 1B's: everything the MLX loader + tokenizer need, weights
    /// last. (.gitattributes / README.md / generation_config.json
    /// are not fetched — the loader does not read them, exactly
    /// as with the 1B.)
    static let phoneSpec = Spec(
        repoID: "mlx-community/gemma-3-270m-it-4bit",
        revision: "ff1143e3a10547c9f2129e94ca37059b096b23f4",
        displayName: "Gemma 3 270M IT (MLX 4-bit)",
        folderName: "gemma-3-270m-it-4bit",
        sizeLabel: "about 0.2 GB",
        sizeShortLabel: "≈ 0.2 GB",
        stateFileName: "gemma-download-state-270m.json",
        files: [
            File(name: "config.json", size: 1_653, sha256: nil),
            File(name: "added_tokens.json", size: 35, sha256: nil),
            File(name: "special_tokens_map.json", size: 662, sha256: nil),
            File(name: "model.safetensors.index.json", size: 34_944, sha256: nil),
            File(name: "tokenizer_config.json", size: 1_155_373, sha256: nil),
            File(name: "chat_template.jinja", size: 1_532, sha256: nil),
            File(name: "tokenizer.model", size: 4_689_074,
                 sha256: "1299c11d7cf632ef3b4e11937501358ada021bbdf7c47638d13c0ee982f2e79c"),
            File(name: "tokenizer.json", size: 33_384_568,
                 sha256: "4667f2089529e8e7657cfb6d1c19910ae71ff5f28aa7ab2ff2763330affad795"),
            File(name: "model.safetensors", size: 150_939_130,
                 sha256: "bf8b442cff5dd7c9ac6b5695310d5b66a4d0a4c3780f5c774fb90cd0c352bd9d"),
        ])

    /// The spec THIS device uses: phones get the smallest Gemma,
    /// everything else the 1B. Hardware-identifier based (the
    /// same DeviceInfo the run log uses), so the choice is made
    /// identically in Foundation-only code paths.
    static var current: Spec {
        DeviceInfo.modelIdentifier.hasPrefix("iPhone") ? phoneSpec : padSpec
    }

    /// Build 19: whether this device writes with the small tier
    /// (the 270M) — the songwriter gives it the simplified prompt
    /// contract, because the full contract is what its first
    /// on-device answer failed to hold (Build 18's parse failure).
    static var isSmallTier: Bool {
        current.folderName == phoneSpec.folderName
    }

    // The active spec, forwarded — every existing call site
    // (downloader, songwriter, view model, views) reads these.
    static var repoID: String { current.repoID }
    static var revision: String { current.revision }
    static var displayName: String { current.displayName }
    static var sizeLabel: String { current.sizeLabel }
    static var sizeShortLabel: String { current.sizeShortLabel }
    static var files: [File] { current.files }

    static var totalBytes: Int64 { current.totalBytes }

    static var directory: URL {
        ModelBundles.modelsDirectory.appendingPathComponent(current.folderName, isDirectory: true)
    }

    /// Build 10: the file's URL on the given download source (the
    /// race winner / override) — the mirror serves identical paths.
    /// Failable like the underlying construction (Build 10 crash
    /// hardening): the pre-Build 10 code force-unwrapped a raw
    /// `URL(string:)` here; a nil now surfaces as the run's plain
    /// failure instead of a trap.
    static func downloadURL(for file: File, source: DownloadSource) -> URL? {
        source.fileURL(repoID: repoID, revision: revision, file: file.name)
    }

    /// Downloaded = marker present AND the weights file is on disk
    /// at its verified size (the marker is only ever written after
    /// every hash has passed; the size re-check is belt and braces).
    static var isDownloaded: Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.appendingPathComponent(".complete").path) else {
            return false
        }
        let weights = directory.appendingPathComponent("model.safetensors")
        let size = (try? fm.attributesOfItem(atPath: weights.path))?[.size] as? Int64
        return size == files.last?.size
    }
}

enum GemmaDownloadStatus: Sendable, Equatable {
    case idle
    case downloading
    case validating
    case complete
    case failed(String)
    case insufficientSpace(needed: Int64, available: Int64)
}

struct GemmaDownloadSnapshot: Sendable, Equatable {
    var status: GemmaDownloadStatus = .idle
    var bytesDownloaded: Int64 = 0
    var bytesTotal: Int64 = GemmaBundle.totalBytes
    var fileName: String?
    var fileFraction: Double = 0
    /// Build 10: the effective download source's label and its
    /// measured speed in bytes/second (-1 while unmeasured) —
    /// same display contract as the bundle downloader's snapshot.
    var sourceLabel: String = ""
    var sourceBytesPerSecond: Double = -1

    // Build 10 (download detail): same detail contract as the
    // bundle downloader's snapshot.
    struct FileRow: Sendable, Equatable {
        var name: String
        var label: String
        var sizeBytes: Int64
        var bytesDownloaded: Int64
        var state: String
    }
    var fileRows: [FileRow] = []
    var liveBytesPerSecond: Double = -1
    var etaSeconds: Double = -1
    var probeSpeedHF: Double = -1
    var probeSpeedMirror: Double = -1
    var verifyingFileName: String?
    var verifyingFraction: Double = 0
    var verifyingElapsedSeconds: Double = 0
    /// Build 10 (synthesis fix 10): last persistence failure.
    var persistenceError: String?

    var isActive: Bool { status == .downloading || status == .validating }
    var overallFraction: Double {
        bytesTotal > 0 ? min(1, Double(bytesDownloaded) / Double(bytesTotal)) : 0
    }

    static let empty = GemmaDownloadSnapshot()
}

/// Per-file persisted state (Codable; written at start, on every
/// landed file, on resume-data capture, and throttled during
/// progress — the same discipline as the bundle downloader).
private struct GemmaFileState: Codable, Sendable {
    var name: String
    var completed: Bool = false
    var hashVerified: Bool = false
    var bytesDownloaded: Int64 = 0
    var resumeData: Data?
    /// Build 10: the download source of the most recent task for
    /// this file. Resume data is bound to its source's URL; on a
    /// source switch it is discarded and the file restarts from
    /// the current source. Optional, so pre-Build 10 state files
    /// (whose tasks only ever came from huggingface.co) decode
    /// unchanged.
    var downloadSource: String? = nil
    /// Build 10 (synthesis fix 3): the file has landed (bytes on
    /// disk at full size) but its hash has not settled — the ACE
    /// landed-pending pattern. The next task chains FIRST; this
    /// file completes only when its deferred validation passes.
    var landedPendingValidation: Bool = false
    /// Build 11 (P0.8 / review A9): consecutive integrity-check
    /// failures for this file. Build 10 had NO counter here, so a
    /// source serving hash-mismatching bytes re-downloaded the
    /// 733 MB weights file forever. The ACE path caps at 2; Gemma
    /// now does the same, with a plain terminal error.
    var integrityFailures: Int = 0
}

extension GemmaFileState {
    /// Tolerant decoding: every field falls back to its default
    /// when absent, so state files from earlier builds (which lack
    /// `landedPendingValidation`, and pre-Build 10 ones without
    /// `downloadSource`) keep loading.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        completed = try container.decodeIfPresent(Bool.self, forKey: .completed) ?? false
        hashVerified = try container.decodeIfPresent(Bool.self, forKey: .hashVerified) ?? false
        bytesDownloaded = try container.decodeIfPresent(Int64.self, forKey: .bytesDownloaded) ?? 0
        resumeData = try container.decodeIfPresent(Data.self, forKey: .resumeData)
        downloadSource = try container.decodeIfPresent(String.self, forKey: .downloadSource)
        landedPendingValidation = try container.decodeIfPresent(
            Bool.self, forKey: .landedPendingValidation) ?? false
        integrityFailures = try container.decodeIfPresent(
            Int.self, forKey: .integrityFailures) ?? 0
    }
}

private struct GemmaStateFile: Codable, Sendable {
    var files: [GemmaFileState] = []
    /// True while a user-started run has not finished — restore()
    /// auto-resumes only a run the user actually began.
    var wasActive: Bool = false
}

final class GemmaDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {

    static let shared = GemmaDownloader()
    static let backgroundSessionIdentifier = "com.andrepato.songspike.gemma-downloads"

    var onSnapshot: (@Sendable (GemmaDownloadSnapshot) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return snapshotHandler }
        set {
            lock.lock(); snapshotHandler = newValue; lock.unlock()
            // Build 8 standard: subscribing emits the current state
            // at once, so a relaunched UI is truthful immediately.
            emitSnapshot()
        }
    }
    /// Invoked once when a run completes or fails.
    var onFinished: (@Sendable (Result<Void, Error>) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return finishedHandler }
        set { lock.lock(); finishedHandler = newValue; lock.unlock() }
    }

    private let lock = NSLock()
    private var snapshotHandler: (@Sendable (GemmaDownloadSnapshot) -> Void)?
    private var finishedHandler: (@Sendable (Result<Void, Error>) -> Void)?
    private var session: URLSession?
    private var state: GemmaStateFile
    private var running = false
    private var validating = false
    private var currentTask: URLSessionDownloadTask?
    private var currentFileName: String?
    private var backgroundCompletionHandler: (() -> Void)?
    private var failureMessage: String?
    private var spaceBlock: (needed: Int64, available: Int64)?
    private var lastPersistAt = Date.distantPast
    private var lastProgressAt = Date.distantPast
    private var lastObservedTaskBytes: Int64 = -1
    // Build 10 state: the source this run downloads from (race
    // winner / override) and the latest race, for the snapshot's
    // source + measured-speed display.
    private var runSource: DownloadSource?
    private var lastRace: SourceRaceResult?
    /// Build 11 (P0.5 / review A4): the source of the LIVE task,
    /// from its own request URL — the snapshot reports this while
    /// a transfer is running, not the race state.
    private var liveTaskSource: DownloadSource?
    // Build 10 (download detail): live-speed sampling + per-file
    // verification display, same pattern as ModelDownloader.
    // Guarded by `lock`.
    private var speedSampleBytes: Int64 = -1
    private var speedSampleAt = Date.distantPast
    private var liveSpeedBytesPerSecond: Double = -1
    private var validatingFileName: String?
    private var validatingFraction: Double = 0
    private var validatingStartedAt: Date?
    private var watchdogTimer: DispatchSourceTimer?
    private let watchdogQueue = DispatchQueue(label: "com.andrepato.songspike.gemma.watchdog")
    // Build 10 (synthesis fixes 1/3/5/10): validations route
    // through the shared HashScheduler (the per-downloader
    // validation queue is gone); `downloadedCached` replaces the
    // per-snapshot filesystem isDownloaded check; the rest mirror
    // ModelDownloader's synthesis state. Guarded by `lock`.
    private var validationsOutstanding = 0
    private var downloadedCached = GemmaBundle.isDownloaded
    private var lastSnapshotEmitAt = Date.distantPast
    private var lastWatchdogTickAt = Date.distantPast
    private var persistenceError: String?
    private var transferMarked = false
    /// The file the watchdog just cancelled by producing resume
    /// data — its error callback must not clear that data.
    private var watchdogCancelledFile: String?

    /// Build 10: set at init when the previous process died
    /// mid-download (see `capturePreviousDownloadDeath`); surfaced
    /// in the UI at launch and recorded to
    /// Documents/download-deaths.jsonl. Nil on a clean start.
    private(set) var previousInterruptionNote: String?

    override init() {
        state = Self.loadState() ?? GemmaStateFile(
            files: GemmaBundle.files.map { GemmaFileState(name: $0.name) })
        super.init()
        // Reconcile with disk: a file whose bytes are present at the
        // right size but whose state was lost (e.g. state file
        // removed) still needs its hash before it counts — it is
        // re-validated by the next start(), never trusted on size.
        if state.files.count != GemmaBundle.files.count {
            state.files = GemmaBundle.files.map { file in
                state.files.first(where: { $0.name == file.name })
                    ?? GemmaFileState(name: file.name)
            }
        }
        capturePreviousDownloadDeath()
    }

    /// Download-death evidence (Build 10): the persisted
    /// `wasActive` flag is set when a user-started run begins and
    /// cleared only by `finishRun` — if it is still set at init
    /// with files incomplete, the previous process vanished
    /// mid-download (crash, jetsam, force-quit or system
    /// termination) without ever reaching a stop path. The Build 7
    /// generation diagnostics never armed during downloads, so
    /// this is the first evidence a download-phase death leaves.
    private func capturePreviousDownloadDeath() {
        guard state.wasActive,
              state.files.contains(where: { !$0.completed }) else {
            return
        }
        let done = state.files.filter { $0.completed }.count
        var note = "The app closed or was killed during the last writing-model "
            + "download (\(done) of \(state.files.count) files complete). "
            + "It resumes from the saved state — no files were lost."
        // Build 10 (synthesis fix 11): the breadcrumb names the
        // stage/file/memory at death, when it was this downloader.
        if let crumb = DownloadBreadcrumb.read(), crumb.downloader == "gemma" {
            note += " Last stage: \(crumb.stage)"
                + (crumb.fileName.map { " (\($0))" } ?? "")
                + ", memory \(crumb.footprintMB) MB, thermal \(crumb.thermal)."
            DownloadBreadcrumb.clear()
        }
        previousInterruptionNote = note
        DownloadDeathRecorder.record(
            downloader: "GemmaDownloader",
            detail: "wasActive still set at launch; \(note)")
    }

    // MARK: - Paths

    private static var stateFileURL: URL {
        ModelBundles.modelsDirectory.appendingPathComponent(GemmaBundle.current.stateFileName)
    }

    private static func loadState() -> GemmaStateFile? {
        guard let data = try? Data(contentsOf: stateFileURL) else { return nil }
        return try? JSONDecoder().decode(GemmaStateFile.self, from: data)
    }

    private func persistLocked() {
        // Build 10 (synthesis fix 10): persistence failures are
        // surfaced, never `try?`-swallowed (see ModelDownloader).
        do {
            try FileManager.default.createDirectory(
                at: ModelBundles.modelsDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(state)
            try data.write(to: Self.stateFileURL, options: [.atomic])
            persistenceError = nil
        } catch {
            persistenceError = "Download progress could not be saved: \(error.localizedDescription)"
            print("SongSpike Gemma: persist failed: \(error)")
        }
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
        configuration.waitsForConnectivity = true
        #else
        configuration = URLSessionConfiguration.default
        #endif
        configuration.httpMaximumConnectionsPerHost = 3
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "com.andrepato.songspike.gemma.delegate"
        let created = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        session = created
        return created
    }

    /// Stores the handler iOS passes to
    /// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`
    /// for THIS session; `urlSessionDidFinishEvents` invokes it once
    /// the system has delivered every pending event.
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

    // MARK: - Public entry points

    /// Synchronous locked accessor for the BG task's launch
    /// handler: is a Gemma download run active right now?
    func isRunActive() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    /// Starts (or resumes) the Gemma download. Safe to call while a
    /// run is active — it just re-emits the snapshot.
    /// `userInitiated` distinguishes a user's own tap in the
    /// Models tab (Build 16: the only user-facing start; submits
    /// the visible continued-processing task) from restore()'s
    /// auto-resume (never submits — no user action).
    func start(userInitiated: Bool = true) {
        let session = ensureSession()
        lock.lock()
        if running {
            lock.unlock()
            emitSnapshot()
            return
        }
        // Files already on disk at the right size but never
        // hash-verified (e.g. state lost) are validated in place by
        // the run instead of re-downloaded.
        adoptOnDiskFilesLocked()
        guard !allSettledLocked() else {
            state.wasActive = false
            persistLocked()
            lock.unlock()
            writeMarkerIfSettled()
            emitSnapshot()
            return
        }
        // Storage pre-flight gate: remaining bytes vs the volume's
        // available capacity + the shared safety margin.
        // Build 10 (synthesis fix, Codex #9): an UNMEASURABLE
        // capacity (nil) permits the run — the ACE downloader's
        // policy. Build 9 treated nil as 0 and could block Gemma
        // forever as "insufficient space" on a transient query
        // failure.
        let remaining = remainingBytesLocked()
        if let available = ModelDownloader.availableCapacity(),
           available < remaining + ModelDownloader.spaceSafetyMargin {
            spaceBlock = (needed: remaining, available: available)
            state.wasActive = false
            persistLocked()
            lock.unlock()
            emitSnapshot()
            return
        }
        spaceBlock = nil
        failureMessage = nil
        running = true
        state.wasActive = true
        lastProgressAt = Date()
        // Build 10 (synthesis fix 3): files adopted from disk at
        // full size become landed-pending and their hashes are
        // submitted up front — the download chain below never
        // waits on them.
        var adoptedPending: [String] = []
        for index in state.files.indices
        where !state.files[index].completed && !state.files[index].landedPendingValidation {
            let spec = GemmaBundle.files.first(where: { $0.name == state.files[index].name })
            if let spec, state.files[index].bytesDownloaded == spec.size, spec.size > 0 {
                state.files[index].landedPendingValidation = true
                adoptedPending.append(state.files[index].name)
            }
        }
        persistLocked()
        lock.unlock()
        DownloadBreadcrumb.write(
            downloader: "gemma", stage: "downloading", fileName: nil, bytes: 0)
        emitSnapshot()
        startWatchdog()
        for name in adoptedPending {
            submitValidation(fileName: name, session: session)
        }
        #if canImport(UIKit)
        if userInitiated {
            // Build 10: submit the visible continued-processing
            // task (Create tap). See DownloadVisibility.
            DownloadVisibility.begin(
                owner: "gemma", title: "SongSpike writing model", subtitle: "Starting…")
        }
        #endif
        resolveSourceThenAdvance(session: session)
    }

    // MARK: - Source racing (Build 10)

    /// The source new tasks use: manual override, then this run's
    /// race winner, then the persisted winner, then huggingface.co.
    private func currentRunSource() -> DownloadSource {
        if let forced = SourceRacer.preference().forcedSource {
            return forced
        }
        lock.lock()
        let resolved = runSource
        lock.unlock()
        return resolved ?? SourceRacer.activeSource()
    }

    /// Synchronous locked race-result store (NSLock is
    /// unavailable in async contexts — the Build 7 lesson).
    private func storeRaceResult(_ result: SourceRaceResult) {
        lock.lock()
        runSource = result.source
        lastRace = result
        lock.unlock()
    }

    /// Build 10: race the sources (probe = the 733 MB weights
    /// file, ranged), then create the run's first task from the
    /// winner. The probe is the only delay before the first task —
    /// a few MB, time-boxed. A manual override skips the race.
    private func resolveSourceThenAdvance(session: URLSession) {
        if let forced = SourceRacer.preference().forcedSource {
            lock.lock()
            runSource = forced
            lock.unlock()
            advance(session: session)
            return
        }
        let weights = GemmaBundle.files.last
        let sample = SourceRacer.SampleFile(
            repoID: GemmaBundle.repoID,
            revision: GemmaBundle.revision,
            name: weights?.name ?? "model.safetensors",
            size: weights?.size ?? -1)
        Task {
            #if canImport(UIKit)
            // Build 11 (review A5): no racing inside a background
            // wake (restore-driven starts) — the probes would fail
            // or time out in the short-lived process and could
            // shadow a measured winner. The persisted winner (or
            // default) serves; the next foreground start races.
            let appState = await UIApplication.shared.applicationState
            if appState != .background {
                let result = await SourceRacer.race(sample: sample)
                self.storeRaceResult(result)
                self.emitSnapshot()
            }
            #else
            let result = await SourceRacer.race(sample: sample)
            self.storeRaceResult(result)
            self.emitSnapshot()
            #endif
            self.advance(session: session)
        }
    }

    /// The user changed the source preference in the download UI:
    /// a pinned source applies to the next task created; switching
    /// back to Auto re-races (the next advance uses the winner).
    /// Hash-verified files are never affected.
    func noteSourcePreferenceChanged() {
        if let forced = SourceRacer.preference().forcedSource {
            lock.lock()
            runSource = forced
            lock.unlock()
            emitSnapshot()
            return
        }
        lock.lock()
        runSource = nil
        let active = running
        lock.unlock()
        emitSnapshot()
        if active {
            // Re-race in the background and store the winner; the
            // in-flight task keeps its source, and the next file's
            // task (created when this one lands) uses the winner.
            // Deliberately NOT advance(): a task is already running.
            let weights = GemmaBundle.files.last
            let sample = SourceRacer.SampleFile(
                repoID: GemmaBundle.repoID,
                revision: GemmaBundle.revision,
                name: weights?.name ?? "model.safetensors",
                size: weights?.size ?? -1)
            Task {
                let result = await SourceRacer.race(sample: sample)
                self.storeRaceResult(result)
                self.emitSnapshot()
            }
        }
    }

    /// Launch/background-relaunch re-attach: adopts a still-running
    /// background task when one exists; otherwise, if a user-started
    /// run was left incomplete, resumes it (storage gate inside
    /// `start()`). No-op when everything is already downloaded.
    func restore() {
        let session = ensureSession()
        guard !GemmaBundle.isDownloaded else {
            emitSnapshot()
            return
        }
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            self.lock.lock()
            let wasActive = self.state.wasActive
            let isRunning = self.running
            self.lock.unlock()
            // Build 10 (synthesis fix 8): adoption is validated —
            // Build 9 adopted the FIRST task blindly and took its
            // taskDescription as the current file without checking
            // it against the pinned file list. Now: only live
            // (.running/.suspended) tasks whose description names
            // a pinned file count; the adopted one is the earliest
            // such file in plan order; any other live task is
            // cancelled BY PRODUCING RESUME DATA, so its bytes
            // survive as state instead of vanishing.
            let live = tasks.compactMap { $0 as? URLSessionDownloadTask }
                .filter { $0.state == .running || $0.state == .suspended }
            let valid = live.filter { task in
                guard let description = task.taskDescription else { return false }
                return GemmaBundle.files.contains { $0.name == description }
            }
            if let adopted = GemmaBundle.files.compactMap({ spec in
                valid.first(where: { $0.taskDescription == spec.name })
            }).first, !isRunning {
                for other in valid where other !== adopted {
                    other.cancel(byProducingResumeData: { _ in })
                }
                // Adopt: mark the run live and track the task; its
                // delegate callbacks land in this process now.
                // Build 10: the adopted task keeps its own source;
                // the run source for NEW tasks is whatever source
                // that task was created from, else the persisted
                // winner / override.
                self.lock.lock()
                self.running = true
                self.currentTask = adopted
                self.currentFileName = adopted.taskDescription
                self.liveTaskSource = DownloadSource.source(
                    for: adopted.originalRequest?.url ?? adopted.currentRequest?.url)
                self.runSource = self.liveTaskSource
                    ?? SourceRacer.activeSource()
                self.lastProgressAt = Date()
                self.lastObservedTaskBytes = adopted.countOfBytesReceived
                if !self.transferMarked {
                    self.transferMarked = true
                    TransferActivity.begin()
                }
                self.lock.unlock()
                self.startWatchdog()
                self.emitSnapshot()
                return
            }
            if wasActive && !isRunning {
                self.start(userInitiated: false)
            } else {
                self.emitSnapshot()
            }
        }
    }

    // MARK: - Run machinery

    private func remainingBytesLocked() -> Int64 {
        var remaining: Int64 = 0
        for fileState in state.files where !fileState.completed {
            let size = GemmaBundle.files.first(where: { $0.name == fileState.name })?.size ?? 0
            remaining += max(0, size - fileState.bytesDownloaded)
        }
        return remaining
    }

    private func allSettledLocked() -> Bool {
        state.files.allSatisfy { $0.completed && $0.hashVerified }
    }

    /// A file present on disk at exactly the planned size is marked
    /// landed-but-unverified; the run's validation step then settles
    /// it by hash instead of re-downloading it. Call with lock held.
    private func adoptOnDiskFilesLocked() {
        let fm = FileManager.default
        for index in state.files.indices where !state.files[index].completed {
            let file = GemmaBundle.files.first(where: { $0.name == state.files[index].name })
            guard let file else { continue }
            let url = GemmaBundle.directory.appendingPathComponent(file.name)
            let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int64
            if size == file.size {
                state.files[index].bytesDownloaded = file.size
            }
        }
    }

    /// Creates the background task for the next incomplete file,
    /// or settles the run when nothing is left to download.
    ///
    /// Build 10 (synthesis fix 3): CHAIN FIRST, like ACE-Step since
    /// Build 8. Build 9's Gemma routed every landed file through
    /// validation BEFORE creating the next task, so in a short
    /// background wake the app could be suspended mid-hash with no
    /// next task in flight — downloads stalled at every file
    /// boundary. Now a landed file is marked pending, the next
    /// task is created immediately, and the hash settles the file
    /// independently on the shared hash queue. The run finishes
    /// only when nothing is left to download AND no validation is
    /// outstanding.
    private func advance(session: URLSession) {
        lock.lock()
        guard running else { lock.unlock(); return }
        guard let nextState = state.files.first(where: {
            !$0.completed && !$0.landedPendingValidation
        }) else {
            let anyPending = state.files.contains { $0.landedPendingValidation }
                || validationsOutstanding > 0
            lock.unlock()
            if !anyPending {
                finishRun(success: true)
            }
            return
        }
        guard let file = GemmaBundle.files.first(where: { $0.name == nextState.name }) else {
            lock.unlock()
            finishRun(success: false, message: "Download plan is inconsistent for \(nextState.name).")
            return
        }
        let resumeData = nextState.resumeData
        let resumeSourceRaw = nextState.downloadSource
        lock.unlock()

        // Build 10: create the task from the run's source. Resume
        // data is bound to its source's URL — on a source switch it
        // is discarded and the file restarts from the current
        // source (hash-verified files are never affected).
        // Synthesis fix 10: resume data is cleared once a task has
        // been created from it (it is not re-persisted for the
        // whole transfer).
        let source = currentRunSource()
        let canResume = (resumeData.map { !$0.isEmpty } ?? false)
            && SourceRacer.canUseResume(
                resumeSourceRaw: resumeSourceRaw, current: source)
        lock.lock()
        if let index = state.files.firstIndex(where: { $0.name == file.name }) {
            state.files[index].downloadSource = source.rawValue
            if state.files[index].resumeData != nil {
                state.files[index].resumeData = nil
                if !canResume {
                    state.files[index].bytesDownloaded = 0
                }
            }
            persistLocked()
        }
        lock.unlock()

        try? FileManager.default.createDirectory(
            at: GemmaBundle.directory, withIntermediateDirectories: true)
        let task: URLSessionDownloadTask
        if canResume, let resumeData {
            task = session.downloadTask(withResumeData: resumeData)
        } else if let url = GemmaBundle.downloadURL(for: file, source: source) {
            task = session.downloadTask(with: url)
        } else {
            finishRun(success: false,
                      message: "Could not build the download address for \(file.name).")
            return
        }
        task.taskDescription = file.name
        lock.lock()
        currentTask = task
        currentFileName = file.name
        liveTaskSource = source
        lastObservedTaskBytes = -1
        lastProgressAt = Date()
        if !transferMarked {
            transferMarked = true
            TransferActivity.begin()
        }
        let downloadedSoFar = state.files.reduce(Int64(0)) { $0 + $1.bytesDownloaded }
        lock.unlock()
        DownloadBreadcrumb.write(
            downloader: "gemma", stage: "downloading",
            fileName: file.name, bytes: downloadedSoFar)
        emitSnapshot()
        task.resume()
    }

    /// Build 10 (synthesis fixes 1+3): submits a landed file's
    /// deferred validation to the ONE shared serial `.utility`
    /// hash queue. The file completes only when the validation
    /// settles OK — the hash decides, never the byte counter.
    private func submitValidation(fileName: String, session: URLSession) {
        lock.lock()
        validationsOutstanding += 1
        lock.unlock()
        HashScheduler.submit { [weak self] in
            self?.settleValidation(fileName: fileName, session: session)
        }
    }

    /// Runs on the hash queue: existence + size for EVERY file
    /// (synthesis F14 — "landed" is never trusted from a progress
    /// counter; Build 9 checked existence only via the hash, so
    /// hashless small files could be marked complete while
    /// missing), the structural header check for safetensors, and
    /// SHA-256 where the catalogue pins one. Success settles the
    /// file; failure deletes the copy and returns the file to the
    /// download chain.
    private func settleValidation(fileName: String, session: URLSession) {
        lock.lock()
        validating = true
        // Download detail: name the file being verified so the
        // snapshot can show the phase per file.
        validatingFileName = fileName
        validatingFraction = 0
        validatingStartedAt = Date()
        lock.unlock()
        DownloadBreadcrumb.write(
            downloader: "gemma", stage: "verifying",
            fileName: fileName, bytes: 0, hashActive: true)
        emitSnapshot()
        let url = GemmaBundle.directory.appendingPathComponent(fileName)
        let spec = GemmaBundle.files.first(where: { $0.name == fileName })
        var ok = true
        let diskSize = (try? FileManager.default
            .attributesOfItem(atPath: url.path))?[.size] as? Int64
        if diskSize == nil || diskSize != spec?.size {
            ok = false
        }
        if ok, fileName.hasSuffix(".safetensors") {
            ok = ModelIntegrity.validateSafetensorsHeader(at: url)
        }
        if ok, let expected = spec?.sha256 {
            var lastEmit = Date.distantPast
            var lastFraction = -1.0
            ok = ModelIntegrity.sha256Hex(ofFileAt: url, progress: { fraction in
                self.lock.lock()
                self.validatingFraction = fraction
                self.lock.unlock()
                if fraction - lastFraction >= 0.02
                    || Date().timeIntervalSince(lastEmit) >= 1 {
                    lastFraction = fraction
                    lastEmit = Date()
                    self.emitSnapshot()
                }
            }) == expected
        }
        lock.lock()
        validating = false
        validatingFileName = nil
        validatingFraction = 0
        validatingStartedAt = nil
        validationsOutstanding = max(0, validationsOutstanding - 1)
        var failures = 0
        if let index = state.files.firstIndex(where: { $0.name == fileName }) {
            if ok {
                state.files[index].completed = true
                state.files[index].hashVerified = true
                state.files[index].landedPendingValidation = false
                state.files[index].resumeData = nil
                state.files[index].integrityFailures = 0
            } else {
                state.files[index].bytesDownloaded = 0
                state.files[index].resumeData = nil
                state.files[index].landedPendingValidation = false
                // Build 11 (P0.8): count the failure — the cap
                // below is what stops the infinite loop.
                state.files[index].integrityFailures += 1
                failures = state.files[index].integrityFailures
                try? FileManager.default.removeItem(at: url)
            }
            persistLocked()
        }
        let isRunning = running
        let hasCurrentTask = currentTask != nil
        if !ok {
            downloadedCached = GemmaBundle.isDownloaded
        }
        lock.unlock()
        if ok {
            writeMarkerIfSettled()
        }
        emitSnapshot()
        // Build 11 (P0.8 / review A9): the integrity cap, mirroring
        // the ACE path's 2-strike discipline. A file that fails its
        // check twice is NOT returned to the chain again — the run
        // ends with a plain terminal error naming the likely cause
        // (a source serving bytes that don't match the pinned
        // hash), instead of re-downloading hundreds of MB forever.
        if !ok && failures >= 2 {
            // Stop any in-flight sibling task too — but only AFTER
            // finishRun has marked the run stopped, so its error
            // callback cannot fail the run a second time.
            lock.lock()
            let inFlight = currentTask
            lock.unlock()
            finishRun(success: false,
                      message: "The copy of \(fileName) failed its integrity check twice and was discarded. "
                        + "The download source may be serving a bad copy — tap Resume in the Models tab to try again, "
                        + "or switch the download source there.")
            inFlight?.cancel()
            return
        }
        if isRunning && !hasCurrentTask {
            // The chain is waiting on this settle (either to fetch
            // a failed file or to finish): advance decides which.
            advance(session: session)
        } else if !ok && !isRunning {
            finishRun(success: false,
                      message: "The copy of \(fileName) failed its integrity check and was discarded. Tap Resume in the Models tab to download it again.")
        }
    }

    private func writeMarkerIfSettled() {
        lock.lock()
        let settled = allSettledLocked()
        if settled {
            downloadedCached = true
        }
        lock.unlock()
        guard settled else { return }
        try? FileManager.default.createDirectory(
            at: GemmaBundle.directory, withIntermediateDirectories: true)
        try? Data().write(to: GemmaBundle.directory.appendingPathComponent(".complete"))
    }

    private func finishRun(success: Bool, message: String? = nil) {
        lock.lock()
        running = false
        currentTask = nil
        currentFileName = nil
        liveTaskSource = nil
        state.wasActive = false
        if transferMarked {
            transferMarked = false
            TransferActivity.end()
        }
        if !success {
            failureMessage = message ?? failureMessage
        }
        persistLocked()
        let handler = finishedHandler
        lock.unlock()
        DownloadBreadcrumb.clear()
        stopWatchdog()
        if success {
            writeMarkerIfSettled()
        }
        emitSnapshot()
        #if canImport(UIKit)
        // Build 10: the visible task ends with the run.
        DownloadVisibility.end(owner: "gemma", success: success)
        #endif
        if success {
            handler?(.success(()))
        } else {
            handler?(.failure(NSError(
                domain: "SongSpike.GemmaDownloader", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message ?? "Download failed."])))
        }
    }

    // MARK: - Watchdog

    private func startWatchdog() {
        stopWatchdog()
        lock.lock()
        lastWatchdogTickAt = Date()
        lock.unlock()
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Build 10 (synthesis fix 2, incl. Codex #14): the
            // whole tick runs under the lock with FRESH state —
            // Build 9 read lastProgressAt before sampling the
            // counter and then compared against the stale value.
            // A tick gap ≫ 5 s means the process was suspended:
            // reset the idle clock instead of cancelling a healthy
            // transfer. And a cancel is only ever
            // cancel(byProducingResumeData:) — never plain.
            self.lock.lock()
            let tickGap = Date().timeIntervalSince(self.lastWatchdogTickAt)
            self.lastWatchdogTickAt = Date()
            guard self.running, let task = self.currentTask else {
                self.lock.unlock()
                return
            }
            if tickGap > 20 {
                self.lastProgressAt = Date()
                self.lock.unlock()
                return
            }
            // Build 8 lesson: a live task whose byte counter
            // advanced is making progress even if no delegate
            // callback landed in this process yet.
            let received = task.countOfBytesReceived
            if received != self.lastObservedTaskBytes {
                self.lastObservedTaskBytes = received
                self.lastProgressAt = Date()
                self.lock.unlock()
                return
            }
            let idle = Date().timeIntervalSince(self.lastProgressAt)
            let fileName = self.currentFileName
            if idle > 60 {
                self.watchdogCancelledFile = fileName
            }
            self.lock.unlock()
            if idle > 60 {
                task.cancel(byProducingResumeData: { [weak self] data in
                    guard let self, let data, !data.isEmpty,
                          let fileName else { return }
                    self.lock.lock()
                    if let index = self.state.files.firstIndex(where: { $0.name == fileName }) {
                        self.state.files[index].resumeData = data
                    }
                    self.persistLocked()
                    self.lock.unlock()
                })
                self.finishRun(success: false,
                               message: "Download stalled — no progress for over a minute. Tap Resume in the Models tab to resume.")
            }
        }
        timer.resume()
        lock.lock()
        watchdogTimer = timer
        lock.unlock()
    }

    private func stopWatchdog() {
        lock.lock()
        watchdogTimer?.cancel()
        watchdogTimer = nil
        lock.unlock()
    }

    // MARK: - Snapshot

    /// Build 10 (synthesis fix 5): throttled emit for progress
    /// ticks (~4 Hz); transitions use the immediate emit.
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
        var snapshot = GemmaDownloadSnapshot()
        // Build 10 (synthesis fix 5): the Build 9 snapshot hit the
        // filesystem (GemmaBundle.isDownloaded) under the lock on
        // EVERY emit; the cached flag is refreshed at settle /
        // marker time instead.
        if downloadedCached {
            snapshot.status = .complete
            snapshot.bytesDownloaded = GemmaBundle.totalBytes
        } else if let spaceBlock {
            snapshot.status = .insufficientSpace(needed: spaceBlock.needed, available: spaceBlock.available)
        } else if validating {
            snapshot.status = .validating
        } else if running {
            snapshot.status = .downloading
        } else if let failureMessage {
            snapshot.status = .failed(failureMessage)
        }
        var downloaded: Int64 = 0
        for fileState in state.files {
            downloaded += fileState.completed
                ? (GemmaBundle.files.first(where: { $0.name == fileState.name })?.size ?? 0)
                : fileState.bytesDownloaded
        }
        snapshot.bytesDownloaded = downloaded
        // Build 11 (P0.5 / review A4): the reported source is the
        // LIVE task's own host while a transfer runs (see the
        // bundle downloader) — race state is only the fallback.
        let sourceDisplay = SourceRacer.reportedSource(
            liveTaskSource: liveTaskSource, lastRace: lastRace, runSource: runSource)
        snapshot.sourceLabel = sourceDisplay.source.label
        snapshot.sourceBytesPerSecond = sourceDisplay.bytesPerSecond
        // Build 10 (download detail): probe speeds for both
        // sources, per-file rows, live speed + ETA, verification.
        let probes = SourceRacer.probeSpeeds()
        snapshot.probeSpeedHF = probes.hf
        snapshot.probeSpeedMirror = probes.mirror
        var rows: [GemmaDownloadSnapshot.FileRow] = []
        for spec in GemmaBundle.files {
            let fileState = state.files.first(where: { $0.name == spec.name })
            let rowState: String
            if let fileState, fileState.completed {
                rowState = fileState.hashVerified ? "verified" : "landed"
            } else if let fileState, fileState.landedPendingValidation {
                rowState = "verifying"
            } else if validating, validatingFileName == spec.name {
                rowState = "verifying"
            } else if running, currentFileName == spec.name {
                rowState = "downloading"
            } else if let fileState, fileState.bytesDownloaded > 0 {
                rowState = "partial"
            } else {
                rowState = "waiting"
            }
            rows.append(GemmaDownloadSnapshot.FileRow(
                name: spec.name, label: spec.label,
                sizeBytes: spec.size,
                bytesDownloaded: fileState?.completed == true
                    ? spec.size : (fileState?.bytesDownloaded ?? 0),
                state: rowState))
        }
        snapshot.fileRows = rows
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
        if liveSpeedBytesPerSecond > 0, GemmaBundle.totalBytes > downloaded {
            snapshot.etaSeconds = Double(GemmaBundle.totalBytes - downloaded)
                / liveSpeedBytesPerSecond
        }
        if let name = validatingFileName {
            snapshot.verifyingFileName = name
            snapshot.verifyingFraction = validatingFraction
            snapshot.verifyingElapsedSeconds = validatingStartedAt
                .map { now.timeIntervalSince($0) } ?? 0
        }
        snapshot.persistenceError = persistenceError
        snapshot.fileName = currentFileName
        if let currentFileName,
           let file = GemmaBundle.files.first(where: { $0.name == currentFileName }),
           let fileState = state.files.first(where: { $0.name == currentFileName }) {
            snapshot.fileFraction = file.size > 0
                ? min(1, Double(fileState.bytesDownloaded) / Double(file.size)) : 0
        }
        let handler = snapshotHandler
        lock.unlock()
        handler?(snapshot)
        #if canImport(UIKit)
        // Build 10: forward progress to the visible continued-
        // processing task (the box throttles to ~1 report/s).
        if snapshot.isActive {
            DownloadVisibility.report(
                owner: "gemma",
                fraction: snapshot.overallFraction,
                subtitle: snapshot.fileName ?? "Writing model")
        }
        #endif
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let fileName = downloadTask.taskDescription else { return }
        lock.lock()
        if let index = state.files.firstIndex(where: { $0.name == fileName }) {
            state.files[index].bytesDownloaded = totalBytesWritten
        }
        lastProgressAt = Date()
        let shouldPersist = Date().timeIntervalSince(lastPersistAt) >= 2
        if shouldPersist {
            lastPersistAt = Date()
            persistLocked()
        }
        lock.unlock()
        // Build 10 (synthesis fix 5): progress ticks coalesce to
        // ~4 Hz, like the bundle downloader.
        emitSnapshotThrottled()
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let fileName = downloadTask.taskDescription,
              let file = GemmaBundle.files.first(where: { $0.name == fileName }) else { return }
        let destination = GemmaBundle.directory.appendingPathComponent(fileName)
        do {
            try? FileManager.default.createDirectory(
                at: GemmaBundle.directory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? Int64
            guard size == file.size else {
                throw NSError(domain: "SongSpike.GemmaDownloader", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "size mismatch"])
            }
        } catch {
            finishRun(success: false,
                      message: "The downloaded copy of \(fileName) could not be saved intact. Tap Resume in the Models tab to resume.")
            return
        }
        lock.lock()
        if let index = state.files.firstIndex(where: { $0.name == fileName }) {
            state.files[index].bytesDownloaded = file.size
            state.files[index].resumeData = nil
            // Build 10 (synthesis fix 3): landed, hash outstanding.
            state.files[index].landedPendingValidation = true
        }
        // Build 11 (review A17): only the CURRENT task's landing
        // clears the run's tracking — Build 10 cleared it for any
        // task, so a stray/duplicate landing could detach the
        // transfer mark and file tracking from the task still
        // actually downloading.
        if currentTask === downloadTask {
            currentTask = nil
            currentFileName = nil
            liveTaskSource = nil
            if transferMarked {
                transferMarked = false
                TransferActivity.end()
            }
        }
        persistLocked()
        lock.unlock()
        emitSnapshot()
        // Chain FIRST (create the next file's task inside this
        // wake), THEN submit this file's hash — the ACE-Step
        // pattern since Build 8, ported here by the review.
        advance(session: session)
        submitValidation(fileName: fileName, session: session)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
    ) {
        guard let error else { return }
        let nsError = error as NSError
        // A user/system cancel that produced resume data is a
        // pause, not a failure — persist and stop visibly.
        let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        lock.lock()
        // Build 10 (synthesis fixes F13/F15): state updates apply
        // to the file the task's description names — and resume
        // data is CLEARED when the error supplies none (Build 9
        // only ever set it, so a stale blob could fail-loop a
        // file) — but the run is only failed by its CURRENT task;
        // a stray/late callback for another task must not stop a
        // healthy run.
        let isCurrent = currentTask === task
        if let fileName = task.taskDescription,
           let index = state.files.firstIndex(where: { $0.name == fileName }) {
            if let resumeData {
                state.files[index].resumeData = resumeData
            } else if watchdogCancelledFile == fileName {
                // The watchdog's cancel produced its resume data
                // through the completion closure — keep it.
                watchdogCancelledFile = nil
            } else {
                state.files[index].resumeData = nil
            }
            if let downloadTask = task as? URLSessionDownloadTask,
               downloadTask.countOfBytesReceived > state.files[index].bytesDownloaded,
               !state.files[index].completed {
                state.files[index].bytesDownloaded = downloadTask.countOfBytesReceived
            }
        }
        if isCurrent {
            currentTask = nil
            currentFileName = nil
            liveTaskSource = nil
            if transferMarked {
                transferMarked = false
                TransferActivity.end()
            }
        }
        let shouldFailRun = isCurrent && running
        persistLocked()
        lock.unlock()
        if shouldFailRun {
            finishRun(success: false,
                      message: "Download stopped: \(nsError.localizedDescription) Tap Resume in the Models tab to resume.")
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = backgroundCompletionHandler
        backgroundCompletionHandler = nil
        lock.unlock()
        // Build 10 (synthesis fix 6): invoke on the main thread,
        // per Apple's guidance (see ModelDownloader).
        if let handler {
            DispatchQueue.main.async { handler() }
        }
    }
}
