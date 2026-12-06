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

/// Build 9: one tap's writing run, appended to
/// `Documents/gemma-writing-log.jsonl` — the same Documents run-log
/// family as runs.csv / launch.json (model, prompt length, wall
/// time, peak memory, outcome). One JSON object per line.
enum GemmaWritingLog {
    static func append(
        documentsDirectory: URL,
        promptLength: Int,
        wallSeconds: Double,
        peakMemoryMB: Double,
        outcome: String,
        title: String?
    ) {
        let fields: [String: Any] = [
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
        let prompt = GemmaPersona.prompt(style: style, variation: variation)

        let started = Date()
        let sampler = PeakSampler()
        let samplePeak: @Sendable () -> Void = { sampler.sample() }

        do {
            let song = try await Self.generate(
                prompt: prompt,
                instructions: GemmaPersona.instructions(for: style),
                temperature: temperature,
                documentsDirectory: documentsDirectory,
                cancellation: cancellation,
                stage: stage,
                samplePeak: samplePeak)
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
            let outcome = error is CancellationError ? "cancelled" : "failed"
            GemmaWritingLog.append(
                documentsDirectory: documentsDirectory,
                promptLength: prompt.count,
                wallSeconds: Date().timeIntervalSince(started),
                peakMemoryMB: sampler.peakMB,
                outcome: outcome,
                title: nil)
            throw error
        }
    }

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
        temperature: Float,
        documentsDirectory: URL,
        cancellation: CancellationFlag,
        stage: @escaping @Sendable (String) -> Void,
        samplePeak: @escaping @Sendable () -> Void
    ) async throws -> WrittenSong {
        stage("Writing song…")
        GemmaErrorRecorder.beginRun(documentsDirectory: documentsDirectory)
        do {
            let song = try await withErrorHandler({ message in
                GemmaErrorRecorder.record(message, documentsDirectory: documentsDirectory)
            }, {
                try await withError { box in
                    try await generateProtected(
                        prompt: prompt,
                        instructions: instructions,
                        temperature: temperature,
                        cancellation: cancellation,
                        errorBox: box,
                        samplePeak: samplePeak)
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
        temperature: Float,
        cancellation: CancellationFlag,
        errorBox: ErrorBox,
        samplePeak: @escaping @Sendable () -> Void
    ) async throws -> WrittenSong {
        // The container lives only inside withLoadedModel's scope.
        // When it returns, the last strong reference is gone, the
        // weights are freed, and only then is the MLX cache cleared
        // (through the ACEStepCore helper, the same call the
        // ACE-Step adapter uses) — Gemma is fully out of memory
        // before ACE-Step ever loads.
        return try await withLoadedModel { container in
            // Load boundary: an MLX error raised while loading
            // (weights / tokenizer) is already in the box — fail
            // here, before any prompt processing on failed state.
            try errorBox.check()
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
                }
                try errorBox.check()
                return text
            }

            let first = try await attempt(prompt)
            samplePeak()
            if let song = SongParser.parse(first) {
                return song
            }
            // One repair retry with the format enforced, then
            // give up plainly — garbage never reaches ACE-Step.
            let second = try await attempt(prompt + "\n\n" + GemmaPersona.repairPrompt)
            samplePeak()
            if let song = SongParser.parse(second) {
                return song
            }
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
        temperature: Float,
        documentsDirectory: URL,
        cancellation: CancellationFlag,
        stage: @escaping @Sendable (String) -> Void,
        samplePeak: @escaping @Sendable () -> Void
    ) async throws -> WrittenSong {
        throw GemmaWriterError.writingFailed("the MLX LLM engine is not in this build")
    }
    #endif
}
