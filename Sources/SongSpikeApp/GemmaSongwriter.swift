import Foundation

#if canImport(MLXLLM)
import ACEStepCore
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
    /// Load → generate → parse (one repair retry) → ALWAYS unload.
    private static func generate(
        prompt: String,
        instructions: String,
        temperature: Float,
        cancellation: CancellationFlag,
        stage: @escaping @Sendable (String) -> Void,
        samplePeak: @escaping @Sendable () -> Void
    ) async throws -> WrittenSong {
        stage("Writing song…")
        // The container lives only inside withLoadedModel's scope.
        // When it returns, the last strong reference is gone, the
        // weights are freed, and only then is the MLX cache cleared
        // (through the ACEStepCore helper, the same call the
        // ACE-Step adapter uses) — Gemma is fully out of memory
        // before ACE-Step ever loads.
        let song: WrittenSong
        do {
            song = try await withLoadedModel { container in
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
                        text += chunk
                        chunks += 1
                        if chunks % 20 == 0 { samplePeak() }
                    }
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
        } catch {
            // The container is already out of scope; freed buffers
            // still sitting in the MLX cache go back to the OS.
            ACEStepMemory.clearCache()
            throw error
        }
        ACEStepMemory.clearCache()
        return song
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
        cancellation: CancellationFlag,
        stage: @escaping @Sendable (String) -> Void,
        samplePeak: @escaping @Sendable () -> Void
    ) async throws -> WrittenSong {
        throw GemmaWriterError.writingFailed("the MLX LLM engine is not in this build")
    }
    #endif
}
