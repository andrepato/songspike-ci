// ACEStepPipeline.swift — one song the way `acestep.inference.generate_music` + `AceStepHandler.generate_music` make it.
// Custom mode (text2music, thinking): the planner writes the reasoning block and `duration × 5` codes; text2music with codes
// runs as a cover of them (cover instruction, `is_covers`); the caption prompt (`SFT_GEN_PROMPT`) goes through Qwen3-Embedding,
// the lyrics (`# Languages … # Lyric …`) through its embedding table, the timbre reference is a 30 s clip through the VAE
// encoder (or 750 frames of the silence latent); hints → context `[hints ‖ 1]`; seeded noise → the 8-step solve → the chunked
// VAE; peak > 1 scaled down, then −1 dBFS. The source-audio tasks (`DIRECT_CONDITIONING_TASKS`: cover / repaint, and extend as
// a repaint past the source's ends) skip the planner: caption, lyrics and anchors come from the request, the length is the
// source's, the source is VAE-encoded (cover: tokenized to its own hints; repaint: the range replaced by silence, re-injected
// for half the steps, blended, and spliced back after the VAE). LRC timestamps (`get_lyric_timestamp`) come from the DiT's
// cross-attention at t = 1/8 on every run that asks for them.
//
// Cancellation (the engine's CAN gate): `generate(_:progress:checkpoint:)` calls `checkpoint` before every planner token, every
// DiT step, every VAE window (encode and decode) and rethrows whatever it throws unchanged; the engine package passes
// `Task.checkCancellation`.
import Foundation
import MLX
import MLXRandom

public struct ACEStepRequest: Sendable {
    public var caption: String
    public var lyrics: String
    /// The vocal language for the DiT's lyric prompt (`vocal_language`). `nil` = take the planner's `language` line (its CoT
    /// picks one among the 51 codes), falling back to "en" when the planner names none — upstream's default is a literal "en".
    public var language: String? = "en"
    public var duration: Double? = nil
    public var bpm: Int? = nil
    public var keyscale: String? = nil
    public var timesignature: Int? = nil
    public var seed: UInt64 = 0
    public var thinking = true
    public var planner = PlannerSettings()
    public var sampler = SamplerSettings()
    public var vaeChunk = 512
    /// Build 31: the decode window overlap (frames discarded on
    /// each side of a window's kept core). 64 is the upstream
    /// handler's value; the app passes 32 with a 128-frame chunk —
    /// the decoder's one-sided receptive-field reach is ≈ 9–10
    /// latent frames for the shipped VAE config, so 32 keeps a
    /// ≥ 3× margin (see DecodeWindowGeometry.swift).
    public var vaeOverlap = 64
    public var normalize = true
    public var normalizationDB: Double = -1
    /// A clip whose timbre the vocals take (`reference_audio`); nil = the silence reference.
    public var referenceAudio: AudioClip? = nil
    /// A source clip and what to do to it (`src_audio` + `task_type`); nil = text2music.
    public var edit: ACEStepEdit? = nil
    /// Produce LRC timestamps from the DiT's cross-attention (`get_lyric_timestamp`).
    public var timestamps = true
    /// The LRC noise seed (upstream's UI hard-codes 42).
    public var lrcSeed: UInt64 = 42
    public var repaint = RepaintConfig.balanced
    public init(caption: String, lyrics: String, language: String? = "en", duration: Double? = nil, seed: UInt64 = 0) {
        self.caption = caption; self.lyrics = lyrics; self.language = language; self.duration = duration; self.seed = seed
    }
}

public struct ACEStepSong: Sendable {
    public var audio: [Float]                 // interleaved stereo (frames × 2)
    public var channels = 2
    public var sampleRate = 48000
    public var codes: [Int]
    public var metadata: PlannerMetadata
    public var cotText: String
    public var frames: Int
    /// The language the lyric prompt was rendered with (the request's, or the planner's when the request left it open).
    public var language: String
    /// The codes phase hit its token cap before the planner's EOS — the song is shorter than the plan asked for.
    public var truncated: Bool
    /// LRC timestamps (lines + tokens + the LRC text) when the request asked for them.
    public var timestamps: LyricTimestamps?
    public var timings: [String: Double]
}

/// The four V1 bundles (`Tools/convert/convert.py`), each a directory with `model.safetensors` + `config.json` (+ tokenizer files,
/// + `silence_latent.safetensors` for the turbo bundle). `under(root)` is the converter's layout; an engine resolves each from
/// its own store instead.
public struct ACEStepBundles: Sendable, Equatable {
    public var turbo: URL
    public var planner: URL
    public var textEncoder: URL
    public var vae: URL
    /// Build 29: the phone tier's turbo as two halves that are never
    /// resident together (conditions ≈1,427 MB, decoder ≈980 MB)
    /// instead of the single 2,617 MB bundle. Both nil — the default
    /// for every existing caller — selects the whole-bundle path,
    /// unchanged. When both are set, `turbo` is not read at all.
    public var turboConditions: URL? = nil
    public var turboDecoder: URL? = nil
    public init(turbo: URL, planner: URL, textEncoder: URL, vae: URL, turboConditions: URL? = nil, turboDecoder: URL? = nil) {
        self.turbo = turbo; self.planner = planner; self.textEncoder = textEncoder; self.vae = vae
        self.turboConditions = turboConditions; self.turboDecoder = turboDecoder
    }
    public var isSplitDiT: Bool { turboConditions != nil && turboDecoder != nil }
    public static let turboName = "ACE-Step-1.5-turbo-bf16"
    public static let plannerName = "ACE-Step-1.5-planner-1.7B-bf16"
    public static let plannerInt8Name = "ACE-Step-1.5-planner-1.7B-8bit"
    public static let plannerInt4Name = "ACE-Step-1.5-planner-1.7B-4bit"
    public static let plannerLiteName = "ACE-Step-1.5-planner-0.6B-bf16"
    public static let textEncoderName = "Qwen3-Embedding-0.6B-bf16"
    public static let vaeName = "ACE-Step-1.5-vae-fp32"
    /// The converter's layout: the four bundle folders side by side under `root`; `planner` overrides the planner folder.
    public static func under(_ root: URL, planner: URL? = nil) -> ACEStepBundles {
        ACEStepBundles(turbo: root.appendingPathComponent(turboName),
                       planner: planner ?? root.appendingPathComponent(plannerName),
                       textEncoder: root.appendingPathComponent(textEncoderName),
                       vae: root.appendingPathComponent(vaeName))
    }
    /// Every file `ACEStepPipeline.init` opens, per bundle — the contract an engine's materialization probes.
    public static let turboFiles = ["model.safetensors", "config.json", "silence_latent.safetensors"]
    /// Build 29: the split halves' file contracts. The conditions
    /// half carries the silence latent (its phase reads it; the
    /// decoder phase of the one-tap path never does), the decoder
    /// half is weights + config only.
    public static let turboConditionsFiles = ["model.safetensors", "config.json", "silence_latent.safetensors"]
    public static let turboDecoderFiles = ["model.safetensors", "config.json"]
    public static let qwen3Files = ["model.safetensors", "config.json", "tokenizer.json"]
    public static let vaeFiles = ["model.safetensors", "config.json"]
}

/// Runtime knobs an app applies without importing MLX itself (SongSpike
/// Build 5, fix 3): the MLX cache the engine was measured with was capped
/// at 1 GiB — an uncapped cache lets freed weight buffers stay resident
/// and pushes the decode peak past the device limit.
public enum ACEStepMemory {
    public static func setCacheLimit(bytes: Int) { Memory.cacheLimit = bytes }
    public static func clearCache() { Memory.clearCache() }
    /// Build 29: MLX allocator stats (active / cache / peak bytes)
    /// for the app's run record — the allocator-side counterpart of
    /// the footprint sampler, read by the adapter at stage
    /// boundaries so a death record carries what MLX itself held,
    /// not only what the 250 ms sampler saw.
    public static func stats() -> (active: Int, cache: Int, peak: Int) {
        let s = Memory.snapshot()
        return (active: s.activeMemory, cache: s.cacheMemory, peak: s.peakMemory)
    }
}

/// BUILD 7: synchronous first-MLX-error recorder. The handler MLX
/// invokes (on whatever thread raised the error) writes the first
/// message of a run straight to `Documents/mlx-last-error.txt`, before
/// any checkpoint gets a chance to abort the run — a swallowed-error
/// trap can no longer take its cause with it. `beginRun` clears the
/// file so a stale message from an earlier run is never mistaken for
/// this run's cause.
enum MLXErrorRecorder {
    static let fileName = "mlx-last-error.txt"

    static var fileURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            .first?.appendingPathComponent(fileName)
    }

    static func beginRun() {
        State.shared.reset()
        if let url = fileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func record(_ message: String) {
        guard State.shared.claimFirst() else { return }
        guard let url = fileURL else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        try? "\(stamp) \(message)\n".write(to: url, atomically: true, encoding: .utf8)
    }

    private final class State: @unchecked Sendable {
        static let shared = State()
        private let lock = NSLock()
        private var recorded = false

        func reset() {
            lock.lock()
            recorded = false
            lock.unlock()
        }

        /// True exactly once per run — for the first recorded error.
        func claimFirst() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if recorded { return false }
            recorded = true
            return true
        }
    }
}

public final class ACEStepPipeline {
    // BUILD 5 (stage-by-stage load/release): the four models are no
    // longer all resident at once. Build 4 held planner + text encoder +
    // DiT + VAE together (~9.3 GB int8) and peaked at ~16 GB in the first
    // VAE decode window — the whole RAM of a 16 GB iPad, so iOS jetsam-
    // killed the app mid-generation (CLAUDE-IPAD-CRASH-REVIEW-2026-11-26).
    // Now each model is loaded just in time for its stage and released
    // (with an MLX cache clear) before the next stage loads:
    //   planner → release → VAE (edit/reference encode only) → release →
    //   text encoder → text encoder release → DiT model → DiT solve →
    //   model release → VAE decode.
    // (Build 7 reordered the middle: Build 5/6 loaded DiT + text
    // encoder together; the encoder now loads alone, its embeddings
    // are evaluated, and it is released BEFORE the DiT loads.)
    // The public accessors below keep the old API: they load on demand
    // and cache, so existing callers (gates, the engine package) still
    // work. `generateStaged` drives the throwing loaders and releases
    // directly; the shared helpers (`textHidden`, `lyricEmbed`,
    // `conditions`, `context`, `lyricTimestamps`) still go through the
    // accessors, but on the text-to-music path only while the model
    // they name is loaded (cache hits) — see review F-L3.
    private let bundlesStored: ACEStepBundles
    private let dtypeStored: DType?
    private let vaeDTypeStored: DType
    private let plannerBitsStored: Int?
    private let ditBitsStored: Int?
    private let groupSizeStored: Int

    private var _model: ACEStepModel?
    private var _silence: MLXArray?
    /// Build 29: the split turbo's two halves (phone tier). At most
    /// one is non-nil at any point of a staged run — see
    /// `generateDiTStagedSplit`.
    private var _conditionsPart: ACEStepConditionsModel?
    private var _conditionsSilence: MLXArray?
    private var _decoderPart: ACEStepDecoderModel?
    private var _textEncoder: Qwen3LM?
    private var _textTokenizer: BPETokenizer?
    private var _planner: Planner?
    private var _vae: AutoencoderOobleck?

    private func loadOrTrap<T>(_ body: () throws -> T) -> T {
        do { return try body() } catch { fatalError("ACEStepPipeline on-demand load failed: \(error)") }
    }
    public var model: ACEStepModel { loadOrTrap { try loadModel() } }
    public var silence: MLXArray { loadOrTrap { try loadModel(); return _silence! } }
    public var conditionsPart: ACEStepConditionsModel { loadOrTrap { try loadConditionsPart() } }
    public var decoderPart: ACEStepDecoderModel { loadOrTrap { try loadDecoderPart() } }
    public var textEncoder: Qwen3LM { loadOrTrap { try loadTextEncoder() } }
    public var textTokenizer: BPETokenizer { loadOrTrap { try loadTextTokenizer() } }
    public var planner: Planner { loadOrTrap { try loadPlanner() } }
    public var vae: AutoencoderOobleck { loadOrTrap { try loadVAE() } }
    public static let sampleRate = 48000
    public static let hop = 1920
    /// The VAE encode's sampling keys: `key(seed + 1_000_000 + i)`, `i` counting encode calls in upstream's order (the source's
    /// windows first, then the reference's) — the V3b declared divergence from upstream's unseeded draw.
    public static func encodeKey(seed: UInt64, call: Int) -> MLXArray { MLXRandom.key(seed &+ 1_000_000 &+ UInt64(call)) }

    /// Stores the four bundle locations and validates them cheaply
    /// (file presence for every file the loaders open, plus the planner
    /// quantisation contract) WITHOUT loading any weights — loading is
    /// per-stage in `generate`. `dtype` nil keeps the bundles' bf16,
    /// `.float32` is the exact lane; `plannerBits` / `ditBits` quantise
    /// the Linears at (per-stage) load (group `groupSize`).
    public init(bundles: ACEStepBundles, dtype: DType?, vaeDType: DType = .float32, plannerBits: Int? = nil, ditBits: Int? = nil, groupSize: Int = 64) throws {
        bundlesStored = bundles
        dtypeStored = dtype
        vaeDTypeStored = vaeDType
        plannerBitsStored = plannerBits
        ditBitsStored = ditBits
        groupSizeStored = groupSize
        // Cheap existence checks, so a missing bundle still fails at
        // init like Build 4 — just without reading ~9 GB of weights.
        // Build 29: in split mode the two halves' contracts replace
        // the whole turbo bundle's (the `turbo` dir is never read).
        let fm = FileManager.default
        var bundleChecks: [(URL, [String])] = []
        if bundles.isSplitDiT {
            bundleChecks.append((bundles.turboConditions!, ACEStepBundles.turboConditionsFiles))
            bundleChecks.append((bundles.turboDecoder!, ACEStepBundles.turboDecoderFiles))
        } else {
            bundleChecks.append((bundles.turbo, ACEStepBundles.turboFiles))
        }
        bundleChecks.append((bundles.planner, ACEStepBundles.qwen3Files))
        bundleChecks.append((bundles.textEncoder, ACEStepBundles.qwen3Files))
        bundleChecks.append((bundles.vae, ACEStepBundles.vaeFiles))
        for (dir, files) in bundleChecks {
            for file in files {
                let path = dir.appendingPathComponent(file).path
                guard fm.fileExists(atPath: path) else { throw ACEStepError.missingFile(path) }
            }
        }
        // The planner quantisation contract, from config.json alone
        // (the full check on the loaded model still runs in loadPlanner).
        let plannerConfig = try ConfigIO.load(Qwen3Config.self, from: bundles.planner.appendingPathComponent("config.json"))
        if let q = plannerConfig.quantization, let plannerBits, plannerBits != q.bits {
            throw ACEStepError.badConfig("planner bundle \(bundles.planner.lastPathComponent) is \(q.bits)-bit; \(plannerBits)-bit was asked for")
        }
        // The same contract for the DiT (Build 23): a pre-quantised
        // turbo bundle (config.json carries the quantization block)
        // must match the tier's ditBits ask, checked here from
        // config.json alone; the full check on the loaded model runs
        // in loadModel. Build 29: in split mode the contract config
        // is the DECODER half's (its loader is the one that builds
        // the QuantizedLinears from it).
        let ditConfigDir = bundles.isSplitDiT ? bundles.turboDecoder! : bundles.turbo
        let ditConfig = try ConfigIO.load(ACEStepConfig.self, from: ditConfigDir.appendingPathComponent("config.json"))
        if let q = ditConfig.quantization, let ditBits, ditBits != q.bits {
            throw ACEStepError.badConfig("DiT bundle \(ditConfigDir.lastPathComponent) is \(q.bits)-bit; \(ditBits)-bit was asked for")
        }
    }

    // MARK: per-stage loaders / releases (Build 5)

    @discardableResult
    public func loadModel() throws -> ACEStepModel {
        if let _model { return _model }
        let (m, s) = try ACEStepModel.load(bundlesStored.turbo, dtype: dtypeStored)
        if let q = m.config.quantization {
            // A pre-quantised bundle (Build 23, the phone tier's 4-bit
            // DiT): ACEStepModel.load already built its decoder
            // Linears as QuantizedLinear — a quantise-at-load on top
            // would be wrong; a different tier asked for is a mismatch
            // (the loadPlanner contract, mirrored).
            if let ditBitsStored, ditBitsStored != q.bits { throw ACEStepError.badConfig("DiT bundle \(bundlesStored.turbo.lastPathComponent) is \(q.bits)-bit; \(ditBitsStored)-bit was asked for") }
        } else if let ditBitsStored {
            m.quantizeDiT(groupSize: groupSizeStored, bits: ditBitsStored); eval(m.parameters())
        }
        _model = m; _silence = s
        return m
    }
    /// Build 29: load the split turbo's CONDITIONSs half (≈1,427 MB:
    /// encoder + detokenizer + FSQ quantizer + the silence latent).
    @discardableResult
    public func loadConditionsPart() throws -> ACEStepConditionsModel {
        if let _conditionsPart { return _conditionsPart }
        guard let dir = bundlesStored.turboConditions else {
            throw ACEStepError.badConfig("split DiT conditions bundle was not configured")
        }
        let (m, s) = try ACEStepConditionsModel.load(dir, dtype: dtypeStored)
        _conditionsPart = m; _conditionsSilence = s
        return m
    }
    /// Build 29: load the split turbo's DECODER half (≈980 MB: the
    /// DiT + null_condition_emb). The quantisation contract mirrors
    /// `loadModel`'s exactly (pre-quantised half checked against the
    /// tier's ask; a bf16 half quantised at load when asked).
    @discardableResult
    public func loadDecoderPart() throws -> ACEStepDecoderModel {
        if let _decoderPart { return _decoderPart }
        guard let dir = bundlesStored.turboDecoder else {
            throw ACEStepError.badConfig("split DiT decoder bundle was not configured")
        }
        let m = try ACEStepDecoderModel.load(dir, dtype: dtypeStored)
        if let q = m.config.quantization {
            if let ditBitsStored, ditBitsStored != q.bits { throw ACEStepError.badConfig("DiT bundle \(dir.lastPathComponent) is \(q.bits)-bit; \(ditBitsStored)-bit was asked for") }
        } else if let ditBitsStored {
            m.quantizeDecoder(groupSize: groupSizeStored, bits: ditBitsStored); eval(m.parameters())
        }
        _decoderPart = m
        return m
    }
    @discardableResult
    public func loadTextEncoder() throws -> Qwen3LM {
        if let _textEncoder { return _textEncoder }
        let e = try Qwen3LM.load(bundlesStored.textEncoder, dtype: dtypeStored)
        _textEncoder = e
        if _textTokenizer == nil { _textTokenizer = try BPETokenizer(directory: bundlesStored.textEncoder) }
        return e
    }
    @discardableResult
    public func loadTextTokenizer() throws -> BPETokenizer {
        if let _textTokenizer { return _textTokenizer }
        let t = try BPETokenizer(directory: bundlesStored.textEncoder)
        _textTokenizer = t
        return t
    }
    @discardableResult
    public func loadPlanner() throws -> Planner {
        if let _planner { return _planner }
        let p = try Planner(directory: bundlesStored.planner, dtype: dtypeStored)
        // Quantisation at load is lazy: evaluating the quantised parameters here lets the bf16 source weights go now, not at
        // the first song — otherwise the int8 tier's resident footprint reads as bf16's until the first run (V3 validate).
        if let q = p.model.config.quantization {
            // a pre-quantised bundle (the -8bit planner, V4b): already QuantizedLinear; a different tier asked for is a mismatch
            if let plannerBitsStored, plannerBitsStored != q.bits { throw ACEStepError.badConfig("planner bundle \(bundlesStored.planner.lastPathComponent) is \(q.bits)-bit; \(plannerBitsStored)-bit was asked for") }
        } else if let plannerBitsStored {
            p.model.quantizeLayers(groupSize: groupSizeStored, bits: plannerBitsStored); eval(p.model.parameters())
        }
        _planner = p
        return p
    }
    @discardableResult
    public func loadVAE() throws -> AutoencoderOobleck {
        if let _vae { return _vae }
        let v = try AutoencoderOobleck.load(bundlesStored.vae, dtype: vaeDTypeStored)
        _vae = v
        return v
    }

    public func releaseModel() { _model = nil; _silence = nil; Memory.clearCache() }
    public func releaseConditionsPart() { _conditionsPart = nil; _conditionsSilence = nil; Memory.clearCache() }
    public func releaseDecoderPart() { _decoderPart = nil; Memory.clearCache() }
    public func releaseTextEncoder() { _textEncoder = nil; Memory.clearCache() }
    public func releasePlanner() { _planner = nil; Memory.clearCache() }
    public func releaseVAE() { _vae = nil; Memory.clearCache() }
    /// Drop every loaded model and the MLX cache — called at the end of
    /// every `generate`, on success AND on error (Build 5, fix 3: Build 4
    /// cleared the cache only on the success path, and before the
    /// pipeline was released, so a failed run carried ~9 GB of cached
    /// weight buffers into the next one).
    public func releaseAllModels() {
        _model = nil; _silence = nil; _textEncoder = nil; _planner = nil; _vae = nil
        _conditionsPart = nil; _conditionsSilence = nil; _decoderPart = nil
        Memory.clearCache()
    }

    /// The converter's layout under one root (`ACEStepBundles.under`).
    public convenience init(bundles root: URL, dtype: DType?, vaeDType: DType = .float32, plannerBits: Int? = nil, ditBits: Int? = nil, groupSize: Int = 64, planner: URL? = nil) throws {
        try self.init(bundles: .under(root, planner: planner), dtype: dtype, vaeDType: vaeDType, plannerBits: plannerBits, ditBits: ditBits, groupSize: groupSize)
    }

    // MARK: prompts (`_build_metadata_dict`, `_dict_to_meta_string`, SFT_GEN_PROMPT, `_format_lyrics`)

    public static func metas(bpm: Int?, timesignature: String?, keyscale: String?, duration: Double?) -> String {
        let b = bpm.map(String.init) ?? "N/A"
        let ks = (keyscale?.trimmingCharacters(in: .whitespaces).isEmpty == false) ? keyscale! : "N/A"
        let ts = (timesignature.map { !$0.trimmingCharacters(in: .whitespaces).isEmpty && $0 != "N/A" } ?? false) ? timesignature! : "N/A"
        let d = duration.map { "\(Int($0)) seconds" } ?? "30 seconds"
        return "- bpm: \(b)\n- timesignature: \(ts)\n- keyscale: \(ks)\n- duration: \(d)\n"
    }
    public static func textPrompt(instruction: String, caption: String, metas: String) -> String {
        let line = instruction.hasSuffix(":") ? instruction : instruction + ":"
        return "# Instruction\n\(line)\n\n# Caption\n\(caption)\n\n# Metas\n\(metas)<|endoftext|>\n"
    }
    public static func lyricPrompt(lyrics: String, language: String) -> String { "# Languages\n\(language)\n\n# Lyric\n\(lyrics)<|endoftext|>" }
    public static func lyricHeader(language: String) -> String { "# Languages\n\(language)\n\n# Lyric\n" }

    // MARK: pieces

    /// `infer_text_embeddings`: Qwen3-Embedding last hidden states `[1, L, 1024]`.
    public func textHidden(_ ids: [Int]) -> MLXArray { textEncoder.model(MLXArray(ids.map { Int32($0) }).reshaped(1, -1), caches: nil) }
    /// `infer_lyric_embeddings`: the embedding table `[1, L, 1024]`.
    public func lyricEmbed(_ ids: [Int]) -> MLXArray { textEncoder.model.embedTokens(MLXArray(ids.map { Int32($0) }).reshaped(1, -1)) }
    /// `silence_latent[:, :n]` (tiled when longer than the stored 15000 frames), `[1, n, 64]` in the model dtype.
    public func silenceLatent(_ n: Int) -> MLXArray {
        var s = silence
        if n > s.dim(0) { s = tiled(s, repetitions: [(n + s.dim(0) - 1) / s.dim(0), 1]) }
        return s[..<n].asType(model.dtype).expandedDimensions(axis: 0)
    }
    /// `prepare_condition`'s encoder half; `references` `[1, 750, 64]` from a reference clip, else the silence timbre reference.
    public func conditions(textHidden: MLXArray, lyricEmbed: MLXArray, references: MLXArray? = nil) -> (MLXArray, MLXArray) {
        let refs = references ?? silenceLatent(model.config.timbre_fix_frame)
        let d = model.dtype
        return model.encoder(text: textHidden.asType(d), textKeep: MLXArray.ones([1, textHidden.dim(1)], dtype: .int32),
                             lyrics: lyricEmbed.asType(d), lyricKeep: MLXArray.ones([1, lyricEmbed.dim(1)], dtype: .int32),
                             references: refs.asType(d), referenceOrder: [0])
    }
    // MARK: Build 29 split-path pieces (the one-tap flow against the two halves)

    /// `silenceLatent` against the CONDITIONS half's stored latent
    /// (the decoder half carries no silence file).
    public func splitSilenceLatent(_ n: Int) -> MLXArray {
        var s = _conditionsSilence!
        if n > s.dim(0) { s = tiled(s, repetitions: [(n + s.dim(0) - 1) / s.dim(0), 1]) }
        return s[..<n].asType(conditionsPart.dtype).expandedDimensions(axis: 0)
    }
    /// `conditions`, against the CONDITION half's encoder — same
    /// inputs, same maths; only the module tree differs.
    public func conditionsFromParts(textHidden: MLXArray, lyricEmbed: MLXArray, references: MLXArray? = nil) -> (MLXArray, MLXArray) {
        let part = conditionsPart
        let refs = references ?? splitSilenceLatent(part.config.timbre_fix_frame)
        let d = part.dtype
        return part.encoder(text: textHidden.asType(d), textKeep: MLXArray.ones([1, textHidden.dim(1)], dtype: .int32),
                            lyrics: lyricEmbed.asType(d), lyricKeep: MLXArray.ones([1, lyricEmbed.dim(1)], dtype: .int32),
                            references: refs.asType(d), referenceOrder: [0])
    }
    /// `context(codes:)`, against the CONDITION half's hints path.
    public func contextFromParts(codes: [Int], frames: Int) -> MLXArray {
        let part = conditionsPart
        var src = part.hints(codes: codes)
        if src.dim(1) < frames { src = concatenated([src, splitSilenceLatent(frames - src.dim(1))], axis: 1) }
        src = src[0..., ..<frames, 0...]
        return concatenated([src, MLXArray.ones([1, frames, src.dim(2)], dtype: src.dtype)], axis: -1)
    }

    /// `context_latents` for `codes`: hints padded with silence to `frames`, ‖ the all-ones chunk mask.
    public func context(codes: [Int], frames: Int) -> MLXArray {
        var src = model.hints(codes: codes)
        if src.dim(1) < frames { src = concatenated([src, silenceLatent(frames - src.dim(1))], axis: 1) }
        src = src[0..., ..<frames, 0...]
        return concatenated([src, MLXArray.ones([1, frames, src.dim(2)], dtype: src.dtype)], axis: -1)
    }
    /// `[latents ‖ chunk mask]` — `chunkMask` `[1, T]` (nil = all ones).
    public func context(latents: MLXArray, chunkMask: MLXArray? = nil) -> MLXArray {
        let m = (chunkMask ?? MLXArray.ones([1, latents.dim(1)], dtype: latents.dtype)).asType(latents.dtype)
        return concatenated([latents, broadcast(m.expandedDimensions(axis: -1), to: latents.shape)], axis: -1)
    }
    /// `infer_refer_latent`'s non-silence branch: a loaded stereo 48 kHz clip → the 30 s reference → `[1, 750, 64]`.
    public func referenceLatents(_ audio: MLXArray, seed: UInt64, key: (Int) -> MLXArray, onWindow: ((Int, Int) throws -> Void)? = nil) throws -> MLXArray {
        let clip = AudioLoader.referenceClip(audio, seed: seed)
        // Stage load (Build 5): loads the VAE on demand; the caller in
        // `generateStaged` releases it after the reference stage.
        let vae = try loadVAE()
        return try vae.encodeChunked(clip.expandedDimensions(axis: 0), key: key, onWindow: onWindow)
    }
    /// The handler's peak clamp before the splice: a decode whose |peak| > 1 is scaled to 1.
    public static func clampPeak(_ audio: MLXArray) -> MLXArray {
        let a = audio.asType(.float32)
        let peak = abs(a).max().item(Float.self)
        return peak > 1 ? a / peak : a
    }
    /// `normalize_audio` after the peak clamp: `[S, 2]` fp32 host samples.
    public static func finish(_ audio: MLXArray, normalize: Bool, db: Double) -> MLXArray {
        var a = clampPeak(audio)
        if normalize, db <= 0 {
            let p = abs(a).max().item(Float.self)
            if p >= 1e-6 { a = a * Float(pow(10.0, db / 20.0) / Double(p)) }
        }
        return a
    }

    /// `get_lyric_timestamp`: the DiT's cross-attention at `t = 1 / steps` on `t·noise + (1 − t)·latents` → LRC.
    public func lyricTimestamps(latents: MLXArray, cache: CrossAttentionCache, context: MLXArray, lyricIDs: [Int], language: String,
                                duration: Double, steps: Int, noise: MLXArray) -> LyricTimestamps {
        lyricTimestamps(decoder: model.decoder, dtype: model.dtype, latents: latents, cache: cache, context: context,
                        lyricIDs: lyricIDs, language: language, duration: duration, steps: steps, noise: noise)
    }
    /// Build 29: the implementation, parameterised over the DiT so
    /// the split path runs it against the DECODER half. The
    /// whole-bundle entry point above delegates unchanged.
    public func lyricTimestamps(decoder: AceStepDiTModel, dtype: DType, latents: MLXArray, cache: CrossAttentionCache, context: MLXArray, lyricIDs: [Int], language: String,
                                duration: Double, steps: Int, noise: MLXArray) -> LyricTimestamps {
        let t = 1.0 / Double(steps)
        let x = (Float(t) * noise.asType(latents.dtype) + Float(1 - t) * latents).asType(dtype)
        let tArr = MLXArray([Float(t)]).asType(dtype)
        let wanted = Dictionary(uniqueKeysWithValues: LyricAligner.defaultHeads.map { ($0.layer, $0.heads) })
        let captured = decoder.crossAttentions(x, timestep: tArr, timestepR: tArr, contextLatents: context.asType(dtype), cache: cache, layers: wanted)
        let header = textTokenizer.encode(Self.lyricHeader(language: language), addSpecialTokens: false)
        let rows = LyricAligner.lyricRows(lyricIDs: lyricIDs, headerLength: header.count)
        let stack = LyricAligner.stack(captured, heads: LyricAligner.defaultHeads, rows: rows)
        return LyricAligner.align(stack: stack, tokens: Array(lyricIDs[rows]), duration: duration, tokenizer: textTokenizer)
    }

    // MARK: generate

    /// `progress(phase, done, total)` with phases `plan` (CoT tokens), `codes`, `encode` (VAE encode windows), `denoise`
    /// (steps), `decode` (VAE windows); `checkpoint` runs before every token / step / window and its error is rethrown unchanged.
    ///
    /// BUILD 5: the whole run is wrapped in MLX's `withError`, so an
    /// MLX/Metal error (e.g. a GPU submission refused because the app
    /// was backgrounded) comes back as a thrown Swift error instead of
    /// the default handler's `fatalError` trap (review fix 2). Every
    /// model is released and the MLX cache cleared on BOTH the success
    /// and error paths (fix 3).
    ///
    /// BUILD 7 (fail fast, keep the message): Build 5's `withError`
    /// only RECORDED the first MLX error and let the run continue on
    /// failed arrays until a message-less Swift trap (force unwrap /
    /// precondition) killed it — the 2026-11-27 full review's cause #1
    /// for "dies seconds after Generate". Now:
    ///   - the `ErrorBox` is threaded into every checkpoint (planner
    ///     tokens, DiT steps, VAE windows) and checked explicitly after
    ///     every model load, after the planner's phases and before the
    ///     NaN check, so the first MLX error aborts the run as a thrown
    ///     Swift error naming the real cause;
    ///   - a `withErrorHandler` around the whole run writes the FIRST
    ///     MLX message synchronously to `Documents/mlx-last-error.txt`
    ///     the moment MLX reports it — so even if a trap still fires
    ///     before the next checkpoint, the cause is on disk for the
    ///     next launch (and, with Build 7's file sharing, readable in
    ///     the Files app).
    public func generate(_ r: ACEStepRequest, progress: ((String, Int, Int) -> Void)? = nil, checkpoint: (() throws -> Void)? = nil) throws -> ACEStepSong {
        MLXErrorRecorder.beginRun()
        do {
            let song = try withErrorHandler({ message in
                MLXErrorRecorder.record(message)
            }, {
                try withError { box in
                    try generateStaged(r, progress: progress, checkpoint: {
                        try box.check()
                        try checkpoint?()
                    }, errorCheck: { try box.check() })
                }
            })
            releaseAllModels()
            return song
        } catch {
            releaseAllModels()
            throw error
        }
    }

    /// Build 29: the DiT stage against the SPLIT turbo (phone tier),
    /// the one-tap flow only (the caller refuses edits). The
    /// sequencing is the whole point of the split:
    ///
    ///   1. Load the CONDITIONS half (≈1,427 MB); compute `enc` and
    ///      `ctx` and EVALUATE both — evaluation is what frees them
    ///      from the half's weights (their graphs reach into the
    ///      encoder / detokenizer / silence until they are run).
    ///   2. Release the conditions half (weights + MLX cache).
    ///   3. Load the DECODER half (≈980 MB); `crossCache(enc)` —
    ///      the cache cannot be built in phase 1 (it needs the
    ///      decoder's condition_embedder + cross K/V projections,
    ///      SPLIT-BUNDLE-READY-2026-12-15) — then solve and LRC
    ///      exactly as the whole-bundle path does.
    ///   4. Release the decoder half; the caller decodes with the VAE.
    ///
    /// `enc` is tiny ([1, Lenc, 2048] ≈ 4 KB/token) and `ctx` is
    /// [1, frames, 128] — both survive the release cheaply. Expected
    /// peaks: conditions ≈1.66–1.78 GB, denoise ≈1.2–1.35 GB,
    /// against the phone's ≈2.46 GB limit the whole bundle's
    /// ≈2.85–2.95 GB could never meet.
    private func generateDiTStagedSplit(hidden: MLXArray, lyric: MLXArray, lyricIDs: [Int], references: MLXArray?,
                                        codes: [Int], duration: Double?, language: String, request r: ACEStepRequest,
                                        conditionsStarted t0: Date, timings: inout [String: Double],
                                        progress: ((String, Int, Int) -> Void)?,
                                        checkpoint: (() throws -> Void)?,
                                        errorCheck: (() throws -> Void)?) throws -> (frames: Int, latents: MLXArray, stamps: LyricTimestamps?) {
        var frames: Int
        var latents: MLXArray
        var stamps: LyricTimestamps? = nil
        // The DiT-stage locals (enc, the cross-attention cache, ctx,
        // noise) are scoped so they die before the VAE loads — the
        // Build 7 whole-bundle scoping rule, kept.
        do {
            let enc: MLXArray
            let ctx: MLXArray
            // The conditions phase in its own scope: the half's
            // module tree must be fully released — pipeline slot
            // AND this local — before the decoder half loads, or
            // ARC keeps its ≈1,427 MB resident through the denoise
            // and the split buys nothing.
            do {
                // The caller emitted the "load-dit" beat for this load.
                let part = try loadConditionsPart()
                try errorCheck?()
                let (e, _) = conditionsFromParts(textHidden: hidden, lyricEmbed: lyric, references: references)
                frames = max(128, codes.count * part.config.pool_window_size)
                let c = contextFromParts(codes: codes, frames: frames)
                // Evaluate BEFORE the release: enc/ctx must be plain
                // data, not lazy graphs over the half's weights.
                eval(e, c)
                try errorCheck?()
                timings["conditions"] = Date().timeIntervalSince(t0)
                enc = e; ctx = c
                releaseConditionsPart()
            }
            // The local `part` died with the block above; clear the
            // cache again so its freed buffers leave now, not at the
            // decoder's first allocation.
            Memory.clearCache()
            progress?("load-decoder", 0, 1)
            let decoderPart = try loadDecoderPart()
            try errorCheck?()
            let cache = decoderPart.decoder.crossCache(enc)
            eval(cache.layers.flatMap { [$0.0, $0.1] })
            try errorCheck?()

            // ---- the solve (the whole-bundle path's, verbatim) ----
            let t1 = Date()
            try checkpoint?()
            let noise = DiffusionSampler.noise(seed: r.seed, frames: frames, channels: decoderPart.config.audio_acoustic_hidden_dim)
            latents = try DiffusionSampler.solve(decoder: decoderPart.decoder, cache: cache, context: ctx, noise: noise, settings: r.sampler,
                                                 repaint: nil, cover: nil) { done, total in
                try checkpoint?()
                progress?("denoise", done, total)
            }
            timings["diffusion"] = Date().timeIntervalSince(t1)
            try errorCheck?()
            guard !isNaN(latents).any().item(Bool.self) else { throw ACEStepError.generation("the diffusion produced NaN latents") }

            // ---- LRC (against the decoder half) ----
            if r.timestamps {
                let t = Date()
                try checkpoint?()
                let total = duration ?? Double(frames) / 25
                stamps = lyricTimestamps(decoder: decoderPart.decoder, dtype: decoderPart.dtype, latents: latents, cache: cache, context: ctx,
                                         lyricIDs: lyricIDs, language: language, duration: total,
                                         steps: r.sampler.steps, noise: MLXRandom.normal(latents.shape, key: MLXRandom.key(r.lrcSeed)))
                timings["lrc"] = Date().timeIntervalSince(t)
            }
        } // end split DiT scope (enc / cache / ctx / noise die here)
        progress?("dit-done", 1, 1)
        releaseDecoderPart()
        return (frames, latents, stamps)
    }

    private func generateStaged(_ r: ACEStepRequest, progress: ((String, Int, Int) -> Void)? = nil, checkpoint: (() throws -> Void)? = nil, errorCheck: (() throws -> Void)? = nil) throws -> ACEStepSong {
        var timings: [String: Double] = [:]
        let started = Date()
        var encodeCalls = 0
        let encodeKey: (Int) -> MLXArray = { _ in defer { encodeCalls += 1 }; return Self.encodeKey(seed: r.seed, call: encodeCalls) }

        // ---- the plan: the planner's (text2music) or the request's (the direct-conditioned source tasks) ----
        var codes: [Int] = []
        var plan: PlannerResult? = nil
        var bpm = r.bpm, keyscale = r.keyscale ?? "", timesig = r.timesignature.map(String.init) ?? "", duration = r.duration
        var caption = r.caption
        var instruction = ACEStepConstants.coverInstruction
        var geometry: EditGeometry? = nil
        var source: MLXArray? = nil               // the padded source `[S, 2]`
        var target: MLXArray? = nil               // its latents `[1, T, 64]`
        var coverStrength = 1.0
        if let edit = r.edit {
            try checkpoint?()
            let t0 = Date()
            let loaded = try AudioLoader.stereo48k(edit.source)
            guard !AudioLoader.isSilence(loaded) else { throw ACEStepError.invalidInput("the source audio is silent") }
            let g = EditGeometry.make(sourceSeconds: Double(loaded.dim(0)) / Double(Self.sampleRate), kind: edit.kind)
            let padded = g.pad(loaded, sampleRate: Self.sampleRate)
            eval(padded)
            progress?("load-vae", 0, 1)
            // Stage load (Build 5): the VAE is needed for the source
            // encode; it is released after the reference encode below.
            let vae = try loadVAE()
            try errorCheck?()
            target = try vae.encodeChunked(padded.expandedDimensions(axis: 0), key: encodeKey) { done, total in
                try checkpoint?(); progress?("encode", done, total)
            }
            source = padded; geometry = g
            duration = g.sourceSeconds                           // `calculated_duration`: the unpadded source's length
            if case .cover(let s) = edit.kind { coverStrength = max(0, min(1, s)); instruction = ACEStepConstants.coverInstruction }
            else { instruction = ACEStepConstants.repaintInstruction }
            timings["encode"] = Date().timeIntervalSince(t0)
        } else {
            var user = UserMetadata()
            if let b = r.bpm, b > 0 { user.bpm = String(b) }
            if let k = r.keyscale?.trimmingCharacters(in: .whitespaces), !k.isEmpty, k.lowercased() != "n/a" { user.keyscale = k }
            if let t = r.timesignature { user.timesignature = String(t) }
            if let d = r.duration, d > 0 { user.duration = String(Int(d)) }
            try checkpoint?()
            // BUILD 7: label the load boundary — Build 6's killed row
            // could not distinguish "died loading the planner" from
            // "died writing codes" because the loads emitted no beats.
            progress?("load-planner", 0, 1)
            // Stage load (Build 5): planner only, released right after
            // the plan — Build 4 kept its ~1.7–2.4 GB resident through
            // the whole solve + decode for no reason.
            let planner = try loadPlanner()
            // BUILD 7: fail fast on a load-time MLX error instead of
            // prefilling on failed arrays.
            try errorCheck?()
            planner.random = MLXRandom.RandomState(seed: r.seed)
            let p = try planner.plan(caption: r.caption, lyrics: r.lyrics, targetDuration: r.duration, userMetadata: user, settings: r.planner,
                                     progress: { phase, done, total in progress?(phase, done, total) }, checkpoint: checkpoint)
            // BUILD 7: the plan's prefills are the run's first GPU
            // work (and first on-device JIT compiles) — check for a
            // recorded MLX error before trusting the codes.
            try errorCheck?()
            progress?("planner-done", 1, 1)
            timings["lm_phase1"] = p.phase1Seconds; timings["lm_phase2"] = p.phase2Seconds
            guard !p.codes.isEmpty else { throw ACEStepError.generation("the planner wrote no audio codes") }
            // `_update_metadata_from_lm` + `use_cot_caption`
            if bpm == nil, let b = p.metadata.bpm { bpm = b }
            if keyscale.isEmpty, let k = p.metadata.keyscale, k != "N/A" { keyscale = k }
            if timesig.isEmpty, let t = p.metadata.timesignature, t != "N/A" { timesig = t }
            if (duration ?? 0) <= 0, let d = p.metadata.duration { duration = Double(d) }
            if r.planner.useCotCaption, let c = p.metadata.caption { caption = c }
            codes = p.codes; plan = p
            releasePlanner()
        }
        // the DiT language is the request's (upstream reads `vocal_language`), or the planner's when the request left it open
        let language: String = {
            if let l = r.language, !l.isEmpty { return l }
            if let l = plan?.metadata.language, ACEStepConstants.validLanguages.contains(l), l != "unknown" { return l }
            return "en"
        }()

        // ---- the reference (after the source, in upstream's encode order) ----
        var references: MLXArray? = nil
        if let ref = r.referenceAudio {
            try checkpoint?()
            let t0 = Date()
            let loaded = try AudioLoader.stereo48k(ref)
            guard !AudioLoader.isSilence(loaded) else { throw ACEStepError.invalidInput("the reference audio is silent") }
            references = try referenceLatents(loaded, seed: r.seed, key: encodeKey) { done, total in try checkpoint?(); progress?("encode", done, total) }
            timings["reference"] = Date().timeIntervalSince(t0)
        }
        // Stage release (Build 5): the VAE's encode work (source and/or
        // reference) is done; it is not needed again until decode.
        releaseVAE()

        // ---- conditions + context ----
        let t0 = Date()
        try checkpoint?()
        // BUILD 7 (peak cut, review fix 4): the text encoder loads
        // FIRST and ALONE. Build 5/6 loaded it together with the DiT
        // and held both through conditions — the run's peak stage at
        // ~6.2–6.6 GB. The encoder's only products are `textHidden`
        // and `lyricEmbed`; both are computed and EVALUATED here, the
        // encoder is released, and only then does the DiT load
        // (≈ −1.1 GB at the peak). The tokenizer stays loaded (no
        // weights) — lyricTimestamps uses it after the solve.
        // Caveat: the cover path below calls `textHidden` again via
        // the on-demand accessor, which reloads the encoder while the
        // DiT is resident (the old co-residency, cover only — the app
        // never takes that path).
        progress?("load-text-encoder", 0, 1)
        _ = try loadTextEncoder()
        try errorCheck?()
        let metas = Self.metas(bpm: bpm, timesignature: timesig.isEmpty ? nil : timesig, keyscale: keyscale, duration: duration)
        let textIDs = textTokenizer.encode(Self.textPrompt(instruction: instruction, caption: caption, metas: metas), maxLength: 256)
        let lyricIDs = textTokenizer.encode(Self.lyricPrompt(lyrics: r.lyrics, language: language), maxLength: 2048)
        let lyric = lyricEmbed(lyricIDs)
        let hidden = textHidden(textIDs)
        eval(hidden, lyric)
        try errorCheck?()
        releaseTextEncoder()
        progress?("load-dit", 0, 1)
        var frames: Int
        var latents: MLXArray
        var stamps: LyricTimestamps? = nil
        if bundlesStored.isSplitDiT {
            // Build 29: the split DiT (phone tier) — the conditions
            // and decoder halves sequenced so they are never
            // resident together (see generateDiTStagedSplit).
            // One-tap only: the cover/repaint branches below need
            // the tokenizer's attention pooler, which the phone
            // catalogue does not carry — refuse them here, before
            // any half loads, rather than dying mid-stage.
            guard geometry == nil else {
                throw ACEStepError.invalidInput("the split DiT bundles serve text-to-music only; cover/repaint stay on the whole bundle")
            }
            (frames, latents, stamps) = try generateDiTStagedSplit(
                hidden: hidden, lyric: lyric, lyricIDs: lyricIDs, references: references,
                codes: codes, duration: duration, language: language, request: r,
                conditionsStarted: t0, timings: &timings,
                progress: progress, checkpoint: checkpoint, errorCheck: errorCheck)
        } else {
        _ = try loadModel()
        try errorCheck?()
        // BUILD 7: the DiT-stage locals (enc, the cross-attention
        // cache ≈0.23 GB, ctx, noise) are scoped to this block so
        // they die BEFORE the VAE loads, instead of adding ~0.25 GB
        // to the decode stage (review F-M3).
        do {
        let (enc, _) = conditions(textHidden: hidden, lyricEmbed: lyric, references: references)
        var ctx: MLXArray
        var repaintPlan: RepaintPlan? = nil
        var coverSwitch: CoverSwitch? = nil
        if let geometry, let target {
            // `_prepare_target_latents_and_wavs`: at least 128 frames, padded with the silence latent
            frames = max(128, target.dim(1))
            var tgt = target.asType(model.dtype)
            if tgt.dim(1) < frames { tgt = concatenated([tgt, silenceLatent(frames - tgt.dim(1))], axis: 1) }
            if geometry.isCover {
                ctx = context(latents: model.coverHints(tgt, silence: silence))
                if coverStrength < 1 {
                    // the non-cover pair: the default instruction's text, the silence context, a fresh cache
                    let nonCoverIDs = textTokenizer.encode(Self.textPrompt(instruction: ACEStepConstants.defaultDiTInstruction, caption: caption, metas: metas), maxLength: 256)
                    let (encNC, _) = conditions(textHidden: textHidden(nonCoverIDs), lyricEmbed: lyric, references: references)
                    let cacheNC = model.decoder.crossCache(encNC)
                    eval(encNC); eval(cacheNC.layers.flatMap { [$0.0, $0.1] })
                    coverSwitch = CoverSwitch(atStep: Int(Double(r.sampler.steps) * coverStrength), cache: cacheNC, context: context(latents: silenceLatent(frames)))
                }
            } else {
                let ranges = geometry.latentRanges(frames: frames, sampleRate: Self.sampleRate, hop: Self.hop)
                let masks = RepaintMasks.build(target: tgt, silence: silence, ranges: ranges)
                ctx = context(latents: masks.sourceLatents, chunkMask: masks.chunkMask)
                repaintPlan = RepaintPlan(mask: masks.repaintMask, cleanSource: tgt, crossfadeFrames: r.repaint.crossfadeFrames, injectionRatio: r.repaint.injectionRatio)
            }
        } else {
            frames = max(128, codes.count * model.config.pool_window_size)
            ctx = context(codes: codes, frames: frames)
        }
        let cache = model.decoder.crossCache(enc)
        eval(enc, ctx); eval(cache.layers.flatMap { [$0.0, $0.1] })
        try errorCheck?()
        timings["conditions"] = Date().timeIntervalSince(t0)

        // ---- the solve ----
        let t1 = Date()
        // BUILD 7 (lifecycle): checkpoint BEFORE the first DiT step's
        // GPU work, not only after each step — a stop that lands
        // during step 1 is now seen before the step, and any MLX
        // error recorded during conditions aborts here.
        try checkpoint?()
        let noise = DiffusionSampler.noise(seed: r.seed, frames: frames, channels: model.config.audio_acoustic_hidden_dim)
        latents = try DiffusionSampler.solve(decoder: model.decoder, cache: cache, context: ctx, noise: noise, settings: r.sampler,
                                                 repaint: repaintPlan, cover: coverSwitch) { done, total in
            try checkpoint?()
            progress?("denoise", done, total)
        }
        timings["diffusion"] = Date().timeIntervalSince(t1)
        // BUILD 7: check for a recorded MLX error BEFORE the NaN
        // check's `.item()` — on a failed array that read is itself a
        // message-less trap site (review T2).
        try errorCheck?()
        guard !isNaN(latents).any().item(Bool.self) else { throw ACEStepError.generation("the diffusion produced NaN latents") }

        // ---- LRC (the first conditions' cache and context, as the handler hands them to get_lyric_timestamp) ----
        if r.timestamps {
            let t = Date()
            try checkpoint?()
            let total = geometry == nil ? (duration ?? Double(frames) / 25) : Double(frames) / 25
            stamps = lyricTimestamps(latents: latents, cache: cache, context: ctx, lyricIDs: lyricIDs, language: language, duration: total,
                                     steps: r.sampler.steps, noise: MLXRandom.normal(latents.shape, key: MLXRandom.key(r.lrcSeed)))
            timings["lrc"] = Date().timeIntervalSince(t)
        }
        } // end DiT-stage scope (enc / cache / ctx / noise die here)
        progress?("dit-done", 1, 1)

        // Stage release (Build 5): the DiT model's work (conditions,
        // solve, LRC) is done. Releasing its ~4.5 GB of weights BEFORE
        // the VAE loads is the single biggest peak cut — Build 4
        // decoded with every model still resident.
        releaseModel()
        } // end whole-bundle DiT path (the split path ran above)

        // ---- the VAE, the splice, the finish ----
        let t2 = Date()
        try checkpoint?()
        progress?("load-vae", 0, 1)
        let vae = try loadVAE()
        try errorCheck?()
        var audio = try vae.decodeChunked(latents, chunk: r.vaeChunk, overlap: r.vaeOverlap) { done, total in
            try checkpoint?()
            progress?("decode", done, total)
        }[0]
        // BUILD 7: a decode-window MLX error must surface as this
        // run's error, not as garbage audio or a trap in the splice.
        try errorCheck?()
        progress?("vae-done", 1, 1)
        audio = Self.clampPeak(audio)
        if let geometry, let source, !geometry.isCover, r.repaint.injectionRatio > 0 || r.repaint.crossfadeFrames > 0 || r.repaint.waveformCrossfadeSeconds > 0 {
            // `do_wav_splice` = repaint_mode != "aggressive"
            audio = WaveformSplice.apply(pred: audio, source: source, ranges: geometry.ranges, sampleRate: Self.sampleRate, crossfadeSeconds: r.repaint.waveformCrossfadeSeconds)
        }
        audio = Self.finish(audio, normalize: r.normalize, db: r.normalizationDB)
        eval(audio)
        timings["vae"] = Date().timeIntervalSince(t2)
        timings["total"] = Date().timeIntervalSince(started)
        Memory.clearCache()
        return ACEStepSong(audio: audio.asArray(Float.self), codes: codes, metadata: plan?.metadata ?? PlannerMetadata(bpm: bpm, caption: caption, duration: duration.map { Int($0) }, keyscale: keyscale.isEmpty ? nil : keyscale, language: language, timesignature: timesig.isEmpty ? nil : timesig),
                           cotText: plan?.cotText ?? "", frames: frames, language: language, truncated: plan?.codesTruncated ?? false, timestamps: stamps, timings: timings)
    }
}
