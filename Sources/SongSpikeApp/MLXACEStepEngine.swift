import Foundation

#if canImport(ACEStepCore)
import ACEStepCore
#endif

/// Adapter over xocialize/mlx-ace-step-swift's direct `ACEStepCore` API.
///
/// RECONCILED 2026-11-16 against the cloned engine source
/// (xocialize/mlx-ace-step-swift @ fc9e4be, v0.3.0 —
/// Sources/ACEStepCore/Pipeline/ACEStepPipeline.swift, Support/WAV.swift).
/// Every call below now matches the real signatures:
///
/// - `ACEStepPipeline(bundles: ACEStepBundles, dtype: DType?,
///   plannerBits: Int?, …)` (designated init). The bundles value is built
///   explicitly because the downloader stores the text-encoder repo under
///   its HF name (`ACE-Step-1.5-text-encoder-bf16`) while the engine's
///   converter layout calls that folder `Qwen3-Embedding-0.6B-bf16` —
///   explicit URLs sidestep the naming question entirely.
/// - `ACEStepRequest(caption:lyrics:language:duration:seed:)` with
///   `duration: Double?` and `seed: UInt64` (the scaffold had Int for
///   both — would not have compiled).
/// - `pipe.generate(req, progress:checkpoint:)` with
///   `progress: (String, Int, Int) -> Void` and a throwing checkpoint.
/// - `song.audio` is `[Float]` interleaved stereo; `song.channels` /
///   `song.sampleRate` carry the format; `WAV.write16(_:channels:
///   sampleRate:to:)` matches verbatim.
/// - `song.metadata` is `PlannerMetadata` (bpm / keyscale / duration /
///   language / caption, all optional) — formatted field by field below
///   instead of the scaffold's struct dump.
///
/// `req.timestamps` is set to false: LRC timestamps cost an extra DiT
/// cross-attention pass and the spike UI does not display them.
///
/// When the engine package is not linked (build without
/// SONGSPIKE_WITH_ACE=1), this adapter compiles to a stub that throws
/// `notIntegrated`, so the shell, logging and measurement flow can be
/// exercised end to end before the engine is wired in.
/// Build 5 (review fix 8): the engine fires a progress callback for
/// every planner token — hundreds of main-actor hops per run. Forward
/// at most one beat per 200 ms, except stage changes and completion
/// beats, which always go through.
private final class ProgressThrottler: @unchecked Sendable {
    private let lock = NSLock()
    private var lastForwarded = Date.distantPast
    private var lastStage: String?

    func shouldForward(stage: String, fraction: Double?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        if stage != lastStage || fraction == 1 || now.timeIntervalSince(lastForwarded) >= 0.2 {
            lastForwarded = now
            lastStage = stage
            return true
        }
        return false
    }
}

struct MLXACEStepEngine: MusicEngine {

    func generate(
        _ request: GenerationRequest,
        bundlesDirectory: URL,
        tier: PlannerTier,
        outputURL: URL,
        cancellation: CancellationFlag,
        progress: @escaping @Sendable (EngineProgress) -> Void
    ) async throws -> GenerationOutput {
        guard FileManager.default.fileExists(atPath: bundlesDirectory.path) else {
            throw MusicEngineError.bundlesMissing(bundlesDirectory)
        }

        #if canImport(ACEStepCore)
        // The engine API is synchronous and throwing, and a generation
        // runs for minutes — keep it off every actor's executor on a
        // detached, user-initiated task. The pipeline is created and
        // used entirely inside that task, so no engine type crosses an
        // isolation boundary.
        return try await Task.detached(priority: .userInitiated) {
            // Build 5 (review fix 3): cap the MLX cache — Build 4 set
            // no limit, so freed weight buffers stayed resident in
            // the cache and the real peak ran above the measured one.
            // Build 22: the cap is per-tier (PlannerTier
            // .mlxCacheLimitBytes) — 1 GiB stays for the int8/iPad
            // tier every measurement was taken with; the int4 phone
            // tier drops to 128 MiB after a Build 20 run was
            // jetsam-killed at the plan stage at 2,384 MB of a
            // ≈2,462 MB limit with a 1 GiB dead-buffer allowance
            // inside that footprint.
            ACEStepMemory.setCacheLimit(bytes: tier.mlxCacheLimitBytes)

            // Explicit bundle URLs into the downloader's folders
            // (folder names = HF repo last components; see
            // ACEStepBundles' own *Name constants for the engine-side
            // equivalents — turbo / planner-8bit / planner-4bit / vae
            // agree, the text encoder does not, hence explicit URLs).
            // Build 23: the turbo folder is per-tier too — the phone
            // tier's folder holds the pre-quantised 4-bit DiT bundle,
            // the iPad tier's the upstream bf16 turbo.
            // Build 29: the phone tier's DiT is the SPLIT bundle —
            // the two halves' folders go in as turboConditions /
            // turboDecoder and the engine sequences them (never
            // resident together). The `turbo` URL keeps pointing at
            // the retired whole-bundle folder, which split mode
            // never reads (the pipeline checks the halves' file
            // contracts instead); the iPad tier passes no split
            // URLs and its whole-bundle path is byte-for-byte the
            // one every iPad measurement used.
            let bundles = ACEStepBundles(
                turbo: bundlesDirectory.appendingPathComponent(tier.turboFolderName),
                planner: bundlesDirectory.appendingPathComponent(tier.plannerFolderName),
                textEncoder: bundlesDirectory.appendingPathComponent("ACE-Step-1.5-text-encoder-bf16"),
                vae: bundlesDirectory.appendingPathComponent("ACE-Step-1.5-vae-fp32"),
                turboConditions: tier == .int4
                    ? bundlesDirectory.appendingPathComponent(tier.ditConditionsFolderName) : nil,
                turboDecoder: tier == .int4
                    ? bundlesDirectory.appendingPathComponent(tier.ditDecoderFolderName) : nil
            )

            // plannerBits matches the planner bundle for the tier;
            // the engine validates the match and throws on a
            // mismatch (ACEStepPipeline.init). Build 23: ditBits is
            // the same contract for the DiT — the phone tier's 4
            // matches its pre-quantised bundle's config; the iPad
            // tier passes nil and loads the bf16 DiT untouched.
            // Build 29: the phone tier's plannerBits is nil — its
            // planner is now the bf16 0.6B lite bundle, loaded
            // exactly as gated, no contract and no at-load
            // quantisation (see PlannerTier.plannerBits).
            var pipe: ACEStepPipeline? = try ACEStepPipeline(
                bundles: bundles,
                dtype: .bfloat16,
                plannerBits: tier.plannerBits,
                ditBits: tier.ditBits
            )

            var req = ACEStepRequest(
                caption: request.caption,
                lyrics: request.lyrics,
                language: request.language,
                duration: Double(request.durationSeconds),
                seed: UInt64(request.seed)
            )
            req.timestamps = false
            // Build 5 (review fix 4): 128-frame VAE decode windows —
            // the engine author measured −1.4 GB of decode peak for
            // this (the decoder clamps the effective window to its
            // 192-frame minimum given the 64-frame overlap).
            req.vaeChunk = 128

            let throttler = ProgressThrottler()
            let song: ACEStepSong
            do {
                // `generate` is wrapped in MLX's withError inside the
                // engine. Build 7 correction (the Build 5 claim here
                // was wrong, review F-H1): withError alone only
                // RECORDED the error and continued on failed arrays.
                // The engine now threads ErrorBox.check() through
                // every checkpoint and load boundary, so the first
                // MLX/Metal error aborts the run as a thrown Swift
                // error — and is written to
                // Documents/mlx-last-error.txt the moment it fires.
                song = try pipe!.generate(
                    req,
                    progress: { phase, done, total in
                        let fraction = total > 0 ? Double(done) / Double(total) : nil
                        guard throttler.shouldForward(stage: phase, fraction: fraction) else { return }
                        // Build 29: the MLX allocator's stats ride
                        // every forwarded beat — sampled HERE, on
                        // the engine thread, at the moment the
                        // engine crosses the boundary (stage changes
                        // always forward, so every load boundary is
                        // sampled from inside the engine, not by the
                        // view model's 250 ms ticker after the fact).
                        let mlx = ACEStepMemory.stats()
                        progress(EngineProgress(
                            stage: phase, fraction: fraction,
                            mlxActiveMB: Double(mlx.active) / 1_000_000,
                            mlxCacheMB: Double(mlx.cache) / 1_000_000,
                            mlxPeakMB: Double(mlx.peak) / 1_000_000))
                    },
                    checkpoint: {
                        // The engine's own packages pass
                        // Task.checkCancellation here; a detached task would
                        // not observe the UI's cancellation, so the
                        // checkpoint polls the shared flag instead. It runs
                        // before every planner token, DiT step and VAE
                        // window, and the engine rethrows its error
                        // unchanged. The flag also carries the Build 5
                        // resign-active stop, so a screen lock ends the
                        // run here, cleanly, before any background GPU
                        // submission can fail.
                        if cancellation.isCancelled {
                            throw CancellationError()
                        }
                    }
                )
            } catch {
                // Build 5 (fix 3): release the pipeline, THEN clear
                // the cache — on the error path too. Build 4 cleared
                // only on success, and before the release.
                pipe = nil
                ACEStepMemory.clearCache()
                throw error
            }
            pipe = nil
            ACEStepMemory.clearCache()

            try WAV.write16(song.audio, channels: song.channels, sampleRate: song.sampleRate, to: outputURL)

            let meta = song.metadata
            let summary = [
                meta.bpm.map { "bpm \($0)" },
                meta.keyscale.map { "key \($0)" },
                meta.duration.map { "\($0)s" },
                "lang \(song.language)",
                meta.caption.map { "caption: \($0)" },
            ].compactMap { $0 }.joined(separator: " · ")
            return GenerationOutput(
                wavURL: outputURL,
                metadataSummary: summary
            )
        }.value
        #else
        throw MusicEngineError.notIntegrated(
            "ACEStepCore is not linked in this build. Build with SONGSPIKE_WITH_ACE=1 "
                + "to resolve xocialize/mlx-ace-step-swift (see Package.swift and ENGINE-NOTES.md)."
        )
        #endif
    }
}
