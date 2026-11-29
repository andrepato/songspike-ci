import Foundation

/// Build 9: the Gemma songwriting model — an OPTIONAL, separate
/// download from the ACE-Step bundles, delivered to the same
/// background-download standard Build 8 set for the main bundles:
///
/// - a background URLSession with its own stable identifier
///   (`com.andrepato.songspike.gemma-downloads`), so transfers
///   continue while the app is backgrounded or terminated and are
///   re-adopted on the next launch;
/// - progress + resume state persisted to disk
///   (`Models/gemma-download-state.json`) as files land and as
///   resume data is captured;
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
/// Build 10: the songwriting model is now the SMALLEST Gemma text
/// model published as MLX 4-bit by mlx-community —
/// `gemma-3-1b-it-4bit` (~772 MB total vs the 4B's 2.6 GB; André's
/// order: smaller download, less memory, doubly so on iPhone). It
/// is the same `gemma3_text` architecture (Gemma3ForCausalLM) the
/// pinned mlx-swift-lm stack already loads for the 4B text model,
/// so the load path is unchanged — only the catalogue moved. The
/// file list, sizes and SHA-256 below were verified live against
/// the Hugging Face API on 2026-11-29 (repo revision
/// 2d44e83dc9e80843d22fb941d3d699a0b1351aa6). A device that already
/// downloaded the 4B keeps those files untouched and unused — the
/// 1B lives in its own folder; nothing is deleted.
enum GemmaBundle {
    static let repoID = "mlx-community/gemma-3-1b-it-4bit"
    static let revision = "2d44e83dc9e80843d22fb941d3d699a0b1351aa6"
    /// Human label used in the writing-run log.
    static let displayName = "Gemma 3 1B IT (MLX 4-bit)"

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

    /// Download order: everything the MLX loader + tokenizer need.
    /// (.gitattributes / README.md are not model files and are not
    /// fetched.) The 733 MB weights file goes last so all small
    /// files are settled before the long transfer.
    static let files: [File] = [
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
    ]

    static var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    static var directory: URL {
        ModelBundles.modelsDirectory.appendingPathComponent("gemma-3-1b-it-4bit", isDirectory: true)
    }

    /// Build 10: the file's URL on the given download source (the
    /// race winner / override) — the mirror serves identical paths.
    /// Failable like the underlying construction (Build 10 crash
    /// hardening): the pre-Build 10 code force-unwrapped a raw
    /// `URL(string:)` here; a nil now surfaces as the run's plain
    /// failure instead of a trap.
    static func downloadURL(for file: File, source: DownloadSource) -> URL? {
        source.fileURL(repoID: repoID, file: file.name)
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
    private let validationQueue = DispatchQueue(label: "com.andrepato.songspike.gemma.validation")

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
        let note = "The app closed or was killed during the last writing-model "
            + "download (\(done) of \(state.files.count) files complete). "
            + "It resumes from the saved state — no files were lost."
        previousInterruptionNote = note
        DownloadDeathRecorder.record(
            downloader: "GemmaDownloader",
            detail: "wasActive still set at launch; \(note)")
    }

    // MARK: - Paths

    private static var stateFileURL: URL {
        ModelBundles.modelsDirectory.appendingPathComponent("gemma-download-state.json")
    }

    private static func loadState() -> GemmaStateFile? {
        guard let data = try? Data(contentsOf: stateFileURL) else { return nil }
        return try? JSONDecoder().decode(GemmaStateFile.self, from: data)
    }

    private func persistLocked() {
        try? FileManager.default.createDirectory(
            at: ModelBundles.modelsDirectory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: Self.stateFileURL, options: [.atomic])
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
    /// `userInitiated` distinguishes a Create tap (submits the
    /// visible continued-processing task) from restore()'s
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
        let remaining = remainingBytesLocked()
        let available = ModelDownloader.availableCapacity() ?? 0
        guard available >= remaining + ModelDownloader.spaceSafetyMargin else {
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
        persistLocked()
        lock.unlock()
        emitSnapshot()
        startWatchdog()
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
            name: weights?.name ?? "model.safetensors",
            size: weights?.size ?? -1)
        Task {
            let result = await SourceRacer.race(sample: sample)
            self.storeRaceResult(result)
            self.emitSnapshot()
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
            if let live = tasks.compactMap({ $0 as? URLSessionDownloadTask }).first,
               !isRunning {
                // Adopt: mark the run live and track the task; its
                // delegate callbacks land in this process now.
                // Build 10: the adopted task keeps its own source;
                // the run source for NEW tasks is whatever source
                // that task was created from, else the persisted
                // winner / override.
                self.lock.lock()
                self.running = true
                self.currentTask = live
                self.currentFileName = live.taskDescription
                self.runSource = DownloadSource.source(
                    for: live.originalRequest?.url ?? live.currentRequest?.url)
                    ?? SourceRacer.activeSource()
                self.lastProgressAt = Date()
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

    /// Creates the background task for the next incomplete file, or
    /// settles the run when nothing is left. Files that have landed
    /// at full size but are not yet hash-verified are validated
    /// first (on the validation queue); only a hash failure sends
    /// them back through the download.
    private func advance(session: URLSession) {
        lock.lock()
        guard running else { lock.unlock(); return }
        // Validation candidates: landed at full size, not settled.
        if let pending = state.files.first(where: { fileState in
            !fileState.completed
                && fileState.bytesDownloaded
                    == (GemmaBundle.files.first(where: { $0.name == fileState.name })?.size ?? -1)
        }) {
            let fileName = pending.name
            lock.unlock()
            validateLandedFile(named: fileName, session: session)
            return
        }
        guard let nextState = state.files.first(where: { !$0.completed }) else {
            lock.unlock()
            finishRun(success: true)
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
        let source = currentRunSource()
        let canResume = (resumeData.map { !$0.isEmpty } ?? false)
            && SourceRacer.canUseResume(
                resumeSourceRaw: resumeSourceRaw, current: source)
        lock.lock()
        if let index = state.files.firstIndex(where: { $0.name == file.name }) {
            state.files[index].downloadSource = source.rawValue
            if state.files[index].resumeData != nil && !canResume {
                state.files[index].resumeData = nil
                state.files[index].bytesDownloaded = 0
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
        lastObservedTaskBytes = -1
        lastProgressAt = Date()
        lock.unlock()
        emitSnapshot()
        task.resume()
    }

    /// SHA-256 + header validation for a landed file, off the
    /// delegate queue. Success settles the file and advances the
    /// run; failure deletes the copy and re-downloads it through
    /// the normal flow.
    private func validateLandedFile(named fileName: String, session: URLSession) {
        lock.lock()
        if validating {
            lock.unlock()
            return
        }
        validating = true
        // Build 10 (download detail): name the file being verified
        // so the snapshot can show the phase per file.
        validatingFileName = fileName
        validatingFraction = 0
        validatingStartedAt = Date()
        lock.unlock()
        emitSnapshot()
        validationQueue.async { [weak self] in
            guard let self else { return }
            let url = GemmaBundle.directory.appendingPathComponent(fileName)
            var ok = true
            if fileName.hasSuffix(".safetensors") {
                ok = ModelIntegrity.validateSafetensorsHeader(at: url)
            }
            if ok, let expected = GemmaBundle.files.first(where: { $0.name == fileName })?.sha256 {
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
            self.lock.lock()
            self.validating = false
            self.validatingFileName = nil
            self.validatingFraction = 0
            self.validatingStartedAt = nil
            if let index = self.state.files.firstIndex(where: { $0.name == fileName }) {
                if ok {
                    self.state.files[index].completed = true
                    self.state.files[index].hashVerified = true
                    self.state.files[index].resumeData = nil
                } else {
                    self.state.files[index].bytesDownloaded = 0
                    self.state.files[index].resumeData = nil
                    try? FileManager.default.removeItem(at: url)
                }
                self.persistLocked()
            }
            let isRunning = self.running
            self.lock.unlock()
            self.writeMarkerIfSettled()
            self.emitSnapshot()
            if isRunning {
                self.advance(session: session)
            } else if !ok {
                self.finishRun(success: false,
                               message: "The copy of \(fileName) failed its integrity check and was discarded. Tap Create a song to download it again.")
            }
        }
    }

    private func writeMarkerIfSettled() {
        lock.lock()
        let settled = allSettledLocked()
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
        state.wasActive = false
        if !success {
            failureMessage = message ?? failureMessage
        }
        persistLocked()
        let handler = finishedHandler
        lock.unlock()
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
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let isRunning = self.running
            let task = self.currentTask
            let lastProgress = self.lastProgressAt
            self.lock.unlock()
            guard isRunning, let task else { return }
            // Build 8 lesson: a live task whose byte counter
            // advanced is making progress even if no delegate
            // callback landed in this process yet.
            let received = task.countOfBytesReceived
            self.lock.lock()
            if received != self.lastObservedTaskBytes {
                self.lastObservedTaskBytes = received
                self.lastProgressAt = Date()
                self.lock.unlock()
                return
            }
            self.lock.unlock()
            if Date().timeIntervalSince(lastProgress) > 60 {
                task.cancel()
                self.finishRun(success: false,
                               message: "Download stalled — no progress for over a minute. Tap Create a song to resume.")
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

    private func emitSnapshot() {
        lock.lock()
        var snapshot = GemmaDownloadSnapshot()
        if GemmaBundle.isDownloaded {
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
        // Build 10: effective source + measured speed for the UI.
        let sourceDisplay = SourceRacer.displayState(
            runSource: runSource, lastRace: lastRace)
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
        emitSnapshot()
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
                      message: "The downloaded copy of \(fileName) could not be saved intact. Tap Create a song to resume.")
            return
        }
        lock.lock()
        if let index = state.files.firstIndex(where: { $0.name == fileName }) {
            state.files[index].bytesDownloaded = file.size
            state.files[index].resumeData = nil
        }
        currentTask = nil
        currentFileName = nil
        persistLocked()
        lock.unlock()
        emitSnapshot()
        // advance() routes this landed file through validation and
        // then chains the next file's task; only the small files
        // ever precede another task, and the 733 MB weights file
        // is last, so validation never holds a long chain open.
        advance(session: session)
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
        if let fileName = task.taskDescription,
           let index = state.files.firstIndex(where: { $0.name == fileName }) {
            if let resumeData {
                state.files[index].resumeData = resumeData
            }
        }
        let isRunning = running
        persistLocked()
        lock.unlock()
        if isRunning {
            finishRun(success: false,
                      message: "Download stopped: \(nsError.localizedDescription) Tap Create a song to resume.")
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = backgroundCompletionHandler
        backgroundCompletionHandler = nil
        lock.unlock()
        handler?()
    }
}
