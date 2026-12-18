import Foundation

#if canImport(MLXLLM)
import ACEStepCore
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers
#endif

/// Build 9: errors the writing step surfaces. The view model shows
/// `userMessage` verbatim for the preflight refusal (a plain,
/// actionable sentence), and the generic writing-failure sentence
/// for everything else — never a raw engine error, never a crash.
/// Thread-safe peak-footprint sampler for the writing run
/// (sampled from the streaming loop; read once at the end).
final class PeakSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: Double = MemorySampler.megabytes(MemorySampler.footprintBytes() ?? 0)

    func sample() {
        guard let bytes = MemorySampler.footprintBytes() else { return }
        let mb = MemorySampler.megabytes(bytes)
        lock.withLock {
            peak = max(peak, mb)
        }
    }

    var peakMB: Double {
        lock.withLock { peak }
    }
}

enum GemmaWriterError: Error, CustomStringConvertible {
    case notDownloaded
    case notEnoughMemory(neededMB: Int, availableMB: Int)
    case writingFailed(String)
    case unparseableOutput

    var description: String {
        switch self {
        case .notDownloaded:
            return "The writing model is not downloaded yet."
        case .notEnoughMemory(let needed, let available):
            return "Not enough free memory to load the writing model "
                + "(needs ≈ \(needed) MB, only \(available) MB available). "
                + "Close other apps and try again."
        case .writingFailed(let why):
            return "Gemma writing failed: \(why)"
        case .unparseableOutput:
            return "Gemma's answer could not be read as a song."
        }
    }

    /// What the user sees. Only the memory refusal carries its own
    /// sentence; the rest collapse to the spec's plain failure line.
    var userMessage: String {
        switch self {
        case .notEnoughMemory:
            return description
        default:
            return "The writing step failed — tap to try again."
        }
    }
}

/// Build 18: which sub-step of the writing phase is running —
/// load, generate or parse — shared between the phase's steps
/// and the failure recorder on a lock, the PeakSampler's shape.
/// Before Build 18 a failure could not even say WHERE it died.
final class WritingSubstep: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "load"

    func set(_ newValue: String) {
        lock.withLock { value = newValue }
    }

    var current: String {
        lock.withLock { value }
    }
}

/// Build 9: one tap's writing run, appended to
/// `Documents/gemma-writing-log.jsonl` — the same Documents run-log
/// family as runs.csv / launch.json (model, prompt length, wall
/// time, peak memory, outcome). One JSON object per line.
/// Build 18: a failed run's line now also carries the sub-step
/// reached and the error's full description — through Build 17
/// the line said only `outcome: "failed"`, which is why the
/// 270M's first on-device failure left no evidence at all.
enum GemmaWritingLog {
    static func append(
        documentsDirectory: URL,
        promptLength: Int,
        wallSeconds: Double,
        peakMemoryMB: Double,
        outcome: String,
        title: String?,
        substep: String? = nil,
        error: String? = nil
    ) {
        var fields: [String: Any] = [
            "date": ISO8601DateFormatter().string(from: Date()),
            "model": GemmaBundle.repoID,
            "modelDisplayName": GemmaBundle.displayName,
            "mlxSwiftVersion": EngineVersions.mlxSwift,
            "promptLength": promptLength,
            "wallSeconds": wallSeconds,
            "peakMemoryMB": peakMemoryMB,
            "outcome": outcome,
            "title": title ?? "",
        ]
        if let substep { fields["substep"] = substep }
        if let error { fields["error"] = error }
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"
        let url = documentsDirectory.appendingPathComponent("gemma-writing-log.jsonl")
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url, options: [.atomic])
        }
    }
}

/// Build 14 (crash review #3): the writing phase's
/// first-MLX-error recorder — the same contract as the ACE
/// pipeline's MLXErrorRecorder (vendored ACEStepCore, internal
/// there, so it cannot be shared): the first MLX message of a
/// writing run is written synchronously to
/// `Documents/mlx-last-error.txt` the moment the scoped error
/// handler fires — before any checkpoint gets a chance to abort
/// the run — so a swallowed-error trap can no longer take its
/// cause with it. `beginRun` clears the file and the flag so a
/// stale message from an earlier run is never mistaken for this
/// run's cause. (The ACE phase's own recorder does the same at
/// its start; the two phases never overlap, so the shared file
/// always names the most recent phase's first error.)
private enum GemmaErrorRecorder {
    static let fileName = "mlx-last-error.txt"

    /// The first-only claim, lock-guarded inside an
    /// @unchecked Sendable state object — the vendored
    /// recorder's own shape (a bare static var is not
    /// concurrency-safe under Swift 6).
    private final class State: @unchecked Sendable {
        static let shared = State()
        private let lock = NSLock()
        private var recorded = false

        func reset() {
            lock.lock()
            recorded = false
            lock.unlock()
        }

        func claimFirst() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if recorded { return false }
            recorded = true
            return true
        }
    }

    static func beginRun(documentsDirectory: URL) {
        State.shared.reset()
        try? FileManager.default.removeItem(
            at: documentsDirectory.appendingPathComponent(fileName))
    }

    static func record(_ message: String, documentsDirectory: URL) {
        guard State.shared.claimFirst() else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        try? "\(stamp) \(message)\n".write(
            to: documentsDirectory.appendingPathComponent(fileName),
            atomically: true, encoding: .utf8)
    }
}

/// Build 9: the on-device Gemma songwriting engine.
///
/// Lifecycle is the hard rule of this feature: the model loads ONLY
/// for the writing step, and `writeSong` unloads it (container
/// released + MLX cache cleared through the ACEStepCore helper, the
/// same call the ACE-Step adapter uses) before returning — Gemma
/// and ACE-Step are never resident at the same time.
///
/// When the MLX LLM stack is not linked (build without
/// SONGSPIKE_WITH_ACE=1), this compiles to a stub that throws, so
/// the shell builds exactly like the ACE-Step adapter's stub.
final class GemmaSongwriter: @unchecked Sendable {

    static let shared = GemmaSongwriter()

    private let lock = NSLock()
    /// Build 12 (P1): the in-memory counter is only a fallback —
    /// the authoritative variation lives in VariationStore
    /// (persisted), so the mood/theme rotation no longer resets
    /// to its first pairing at every cold start (review A8).
    private var tapCount = 0

    /// Estimated resident footprint of the 4-bit model: the weights
    /// file plus KV cache / runtime overhead. Used by the preflight
    /// refusal, and logged — an estimate, labelled as one.
    static var estimatedResidentBytes: UInt64 {
        let weights = GemmaBundle.files.first(where: { $0.name == "model.safetensors" })?.size ?? 0
        return UInt64(weights) + 700_000_000
    }

    /// Writes one new song. `stage` receives human stage labels for
    /// the run UI ("Writing song…"). Throws GemmaWriterError (or
    /// CancellationError when `cancellation` fires).
    func writeSong(
        documentsDirectory: URL,
        style: SongStyle,
        mlxCacheLimitBytes: Int,
        cancellation: CancellationFlag,
        stage: @escaping @Sendable (String) -> Void
    ) async throws -> WrittenSong {
        guard GemmaBundle.isDownloaded else {
            throw GemmaWriterError.notDownloaded
        }
        // Memory preflight (Build 7 style): estimated footprint vs
        // the process's available headroom, refused openly — never
        // a silent jetsam.
        let available = MemorySampler.availableBytes()
        let needed = Self.estimatedResidentBytes
        guard available > needed else {
            throw GemmaWriterError.notEnoughMemory(
                neededMB: Int(needed / 1_000_000),
                availableMB: Int(available / 1_000_000))
        }

        // Build 12 (P1): advance the PERSISTED rotation — a
        // relaunch continues where the last song left off instead
        // of restarting the mood/theme cycle (review A8).
        let persistedVariation = VariationStore.next(documentsDirectory: documentsDirectory)
        let variation = lock.withLock {
            tapCount = max(tapCount + 1, persistedVariation)
            return tapCount
        }
        let temperature: Float = [0.85, 0.95, 1.0][variation % 3]
        // Build 20: EVERY device writes with the 1B against the
        // standard contract — the prompt / instructions / repair
        // prompt below are the pre-Build 17 1B path, byte-identical.
        // Build 19's small-tier branch (the simplified contract
        // for the 270M on iPhones) is removed with the 270M
        // itself: there is no tier left to select it. The parser's
        // salvage pass still sits behind the strict pass, and the
        // picked style's tags remain the salvage caption fallback.
        let prompt = GemmaPersona.prompt(style: style, variation: variation)
        let instructions = GemmaPersona.instructions(for: style)
        let repairPrompt = GemmaPersona.repairPrompt

        let started = Date()
        let sampler = PeakSampler()
        let samplePeak: @Sendable () -> Void = { sampler.sample() }
        let substep = WritingSubstep()

        do {
            let song = try await Self.generate(
                prompt: prompt,
                instructions: instructions,
                repairPrompt: repairPrompt,
                fallbackCaption: style.captionTags,
                temperature: temperature,
                documentsDirectory: documentsDirectory,
                mlxCacheLimitBytes: mlxCacheLimitBytes,
                cancellation: cancellation,
                stage: stage,
                samplePeak: samplePeak,
                substep: substep)
            samplePeak()
            GemmaWritingLog.append(
                documentsDirectory: documentsDirectory,
                promptLength: prompt.count,
                wallSeconds: Date().timeIntervalSince(started),
                peakMemoryMB: sampler.peakMB,
                outcome: "completed",
                title: song.title)
            return song
        } catch {
            samplePeak()
            let isCancel = error is CancellationError
            GemmaWritingLog.append(
                documentsDirectory: documentsDirectory,
                promptLength: prompt.count,
                wallSeconds: Date().timeIntervalSince(started),
                peakMemoryMB: sampler.peakMB,
                outcome: isCancel ? "cancelled" : "failed",
                title: nil,
                substep: substep.current,
                error: isCancel ? nil : "\(error)")
            // Build 18: a real failure also lands as a full
            // FailureRecord (persisted, shown in Diagnostics,
            // shareable) — the concrete reason, the sub-step
            // reached, and the model files' state on disk. A
            // cancel is the user's own act, not a failure.
            if !isCancel {
                Self.recordFailure(
                    error: error,
                    substep: substep.current,
                    documentsDirectory: documentsDirectory,
                    peakMemoryMB: sampler.peakMB)
            }
            throw error
        }
    }

    /// Build 18: builds and persists the FailureRecord for a
    /// writing failure. The sub-step is refined for the
    /// songwriter's own error cases (a "load: …" wrapper names
    /// the load even if the tracker had already advanced).
    private static func recordFailure(
        error: Error,
        substep: String,
        documentsDirectory: URL,
        peakMemoryMB: Double
    ) {
        var step = substep
        if let writerError = error as? GemmaWriterError {
            switch writerError {
            case .notDownloaded: step = "preflight"
            case .notEnoughMemory: step = "memory"
            case .unparseableOutput: step = "parse"
            case .writingFailed(let why): if why.hasPrefix("load:") { step = "load" }
            }
        }
        let nsError = error as NSError
        let directory = GemmaBundle.directory
        let mlxError = try? String(
            contentsOf: documentsDirectory.appendingPathComponent(GemmaErrorRecorder.fileName),
            encoding: .utf8)
        let record = FailureRecord(
            date: ISO8601DateFormatter().string(from: Date()),
            stage: "writing",
            substep: step,
            errorType: String(reflecting: type(of: error)),
            errorDomain: nsError.domain,
            errorCode: nsError.code,
            errorDescription: "\(error)",
            localizedDescription: error.localizedDescription,
            modelRepoID: GemmaBundle.repoID,
            modelDisplayName: GemmaBundle.displayName,
            modelFolder: GemmaBundle.current.folderName,
            downloadMarkerPresent: FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(".complete").path),
            files: FailureDiagnostics.fileStates(
                directory: directory,
                expected: GemmaBundle.files.map { (name: $0.name, size: $0.size) }),
            mlxError: mlxError?.trimmingCharacters(in: .whitespacesAndNewlines),
            rawOutputFile: step == "parse" ? Self.rawOutputFileName : nil,
            peakMemoryMB: peakMemoryMB,
            availableMemoryMB: MemorySampler.megabytes(MemorySampler.availableBytes()),
            deviceModel: DeviceInfo.modelIdentifier,
            osVersion: DeviceInfo.osVersion,
            appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")
        FailureDiagnostics.record(record, documentsDirectory: documentsDirectory)
    }

    /// Build 18: where an unparseable answer is preserved.
    /// Build 19: EVERY run's raw answers are preserved (the
    /// store owns the format now) — André: "Change the app so
    /// we can see what the model wrote."
    static let rawOutputFileName = RawWritingOutput.fileName

    // MARK: - Engine

    #if canImport(MLXLLM)
    /// Build 14 (crash review #3): the writing phase gets the
    /// SAME MLX error protection the ACE pipeline wraps its run
    /// in (ACEStepPipeline.generate) — Builds ≤ 13 called the
    /// LLM factory and the chat session bare, so an MLX/Metal
    /// error here (the review's candidate: a GPU submission
    /// refused because the app was backgrounded) reached MLX's
    /// default handler, whose documented behaviour is a
    /// fatalError trap. Now:
    ///   - a scoped `withErrorHandler` records the FIRST MLX
    ///     message synchronously to Documents/mlx-last-error.txt
    ///     the moment it fires (GemmaErrorRecorder — the same
    ///     contract as the pipeline's own MLXErrorRecorder,
    ///     which is internal to ACEStepCore and cannot be
    ///     shared), so even a later trap cannot take its cause
    ///     with it;
    ///   - `withError` converts MLX errors raised on this task
    ///     into a thrown Swift error (MLXError.caught), which
    ///     writeSong records in gemma-writing-log.jsonl and the
    ///     view model surfaces as the plain writing failure;
    ///   - the ErrorBox is checked at the load boundary and on
    ///     every streamed chunk (generateProtected), mirroring
    ///     the pipeline's threaded box.check() at its
    ///     checkpoints, so the first error aborts the writing
    ///     promptly instead of generating on failed arrays.
    /// The wrap covers the whole phase: model load, prompt
    /// processing (the first streamed chunks) and token
    /// generation, including the repair retry.
    private static func generate(
        prompt: String,
        instructions: String,
        repairPrompt: String,
        fallbackCaption: String,
        temperature: Float,
        documentsDirectory: URL,
        mlxCacheLimitBytes: Int,
        cancellation: CancellationFlag,
        stage: @escaping @Sendable (String) -> Void,
        samplePeak: @escaping @Sendable () -> Void,
        substep: WritingSubstep
    ) async throws -> WrittenSong {
        stage("Writing song…")
        // Build 27: the tier cache ceiling applies to the WRITING
        // phase too. Through Build 26 the only setCacheLimit call
        // sat inside the engine adapter, which runs after writing —
        // so on a cold launch the Gemma phase ran under mlx-swift's
        // default cache limit (the memory-limit default, 1.5× the
        // Metal recommended working set — multiple GB on this
        // device class), and freed Gemma buffers could sit in the
        // cache up to that allowance for the whole writing stage.
        // The unload-time clearCache() still emptied the pool
        // before the engine phase, so this never carried into a
        // load stage — but the writing stage's own peak ran under
        // the same dead-buffer defect Build 22 fixed for the
        // engine. Same value, both phases, from chain start.
        ACEStepMemory.setCacheLimit(bytes: mlxCacheLimitBytes)
        GemmaErrorRecorder.beginRun(documentsDirectory: documentsDirectory)
        do {
            let song = try await withErrorHandler({ message in
                GemmaErrorRecorder.record(message, documentsDirectory: documentsDirectory)
            }, {
                try await withError { box in
                    try await generateProtected(
                        prompt: prompt,
                        instructions: instructions,
                        repairPrompt: repairPrompt,
                        fallbackCaption: fallbackCaption,
                        temperature: temperature,
                        documentsDirectory: documentsDirectory,
                        cancellation: cancellation,
                        errorBox: box,
                        samplePeak: samplePeak,
                        substep: substep)
                }
            })
            ACEStepMemory.clearCache()
            return song
        } catch {
            // The container is already out of scope on every path
            // out of generateProtected; freed buffers still
            // sitting in the MLX cache go back to the OS.
            ACEStepMemory.clearCache()
            throw error
        }
    }

    /// Load → generate → parse (one repair retry) → ALWAYS unload.
    /// Runs entirely inside generate's MLX error scope; the
    /// ErrorBox is checked after the load and on every streamed
    /// chunk, so a recorded MLX error aborts the attempt at the
    /// next chunk instead of surfacing as a trap.
    private static func generateProtected(
        prompt: String,
        instructions: String,
        repairPrompt: String,
        fallbackCaption: String,
        temperature: Float,
        documentsDirectory: URL,
        cancellation: CancellationFlag,
        errorBox: ErrorBox,
        samplePeak: @escaping @Sendable () -> Void,
        substep: WritingSubstep
    ) async throws -> WrittenSong {
        // The container lives only inside withLoadedModel's scope.
        // When it returns, the last strong reference is gone, the
        // weights are freed, and only then is the MLX cache cleared
        // (through the ACEStepCore helper, the same call the
        // ACE-Step adapter uses) — Gemma is fully out of memory
        // before ACE-Step ever loads.
        substep.set("load")
        return try await withLoadedModel { container in
            // Load boundary: an MLX error raised while loading
            // (weights / tokenizer) is already in the box — fail
            // here, before any prompt processing on failed state.
            try errorBox.check()
            substep.set("generate")
            samplePeak()
            let parameters = GenerateParameters(
                maxTokens: 900, temperature: temperature, topP: 0.95,
                seed: UInt64.random(in: .min ... .max))

            func attempt(_ userPrompt: String) async throws -> String {
                let session = ChatSession(
                    container,
                    instructions: instructions,
                    generateParameters: parameters)
                var text = ""
                var chunks = 0
                for try await chunk in session.streamResponse(to: userPrompt) {
                    if cancellation.isCancelled {
                        throw CancellationError()
                    }
                    // Prompt processing and token generation both
                    // surface through this stream; the box check
                    // per chunk is the writing phase's checkpoint
                    // (the ACE pipeline checks at every planner
                    // token / DiT step the same way).
                    try errorBox.check()
                    text += chunk
                    chunks += 1
                    if chunks % 20 == 0 { samplePeak() }
                    // End-of-turn guard (see WritingStopGuard):
                    // the bundle has no stop token for Gemma's
                    // <end_of_turn>, so without this the model
                    // generates junk to the 900-token cap,
                    // heating the phone before the engine runs.
                    // Breaking the stream cancels the generation
                    // task (ChatSession onTermination).
                    let guarded = WritingStopGuard.truncated(text)
                    if guarded.stopped {
                        text = guarded.text
                        break
                    }
                }
                try errorBox.check()
                return text
            }

            let first = try await attempt(prompt)
            samplePeak()
            substep.set("parse")
            if let song = SongParser.parse(first, fallbackCaption: fallbackCaption) {
                // Build 19: the raw words are saved on success
                // too — they pair with the created song in
                // Diagnostics ("What the model wrote").
                RawWritingOutput.save(
                    documentsDirectory: documentsDirectory,
                    date: Date(),
                    modelDisplayName: GemmaBundle.displayName,
                    outcome: "completed",
                    attempts: [first])
                return song
            }
            // One repair retry with the format enforced, then
            // give up plainly — garbage never reaches ACE-Step.
            substep.set("generate")
            let second = try await attempt(prompt + "\n\n" + repairPrompt)
            samplePeak()
            substep.set("parse")
            if let song = SongParser.parse(second, fallbackCaption: fallbackCaption) {
                RawWritingOutput.save(
                    documentsDirectory: documentsDirectory,
                    date: Date(),
                    modelDisplayName: GemmaBundle.displayName,
                    outcome: "completed (second attempt)",
                    attempts: [first, second])
                return song
            }
            // Build 18: preserve BOTH raw answers before
            // throwing — an unparseable-output failure is only
            // diagnosable from the text the model actually
            // produced, and through Build 17 it was discarded.
            // Build 19: same file, via the shared store (header
            // added; the attempt sections are unchanged).
            RawWritingOutput.save(
                documentsDirectory: documentsDirectory,
                date: Date(),
                modelDisplayName: GemmaBundle.displayName,
                outcome: "could not be read as a song",
                attempts: [first, second])
            throw GemmaWriterError.unparseableOutput
        }
    }

    /// Loads the model, runs `body` with it, and returns body's
    /// result. The container's scope ends with this function, so
    /// the weights are released on every path out of it.
    private static func withLoadedModel<T>(
        _ body: (ModelContainer) async throws -> T
    ) async throws -> T {
        let container = try await loadContainer()
        return try await body(container)
    }

    /// Deliberately NON-generic: the #huggingFaceTokenizerLoader
    /// macro expands to type declarations that cannot be nested in
    /// a generic context (CI error, first Build 9 attempt).
    private static func loadContainer() async throws -> ModelContainer {
        do {
            return try await LLMModelFactory.shared.loadContainer(
                from: GemmaBundle.directory,
                using: #huggingFaceTokenizerLoader())
        } catch {
            throw GemmaWriterError.writingFailed("load: \(error)")
        }
    }
    #else
    private static func generate(
        prompt: String,
        instructions: String,
        repairPrompt: String,
        fallbackCaption: String,
        temperature: Float,
        documentsDirectory: URL,
        cancellation: CancellationFlag,
        stage: @escaping @Sendable (String) -> Void,
        samplePeak: @escaping @Sendable () -> Void,
        substep: WritingSubstep
    ) async throws -> WrittenSong {
        throw GemmaWriterError.writingFailed("the MLX LLM engine is not in this build")
    }
    #endif
}
