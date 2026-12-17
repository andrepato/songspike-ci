import Foundation

/// Planner quantisation tier — the only quality/size knob the spike
/// exercises. The raw values double as the picker labels' backing and as
/// the tier string written to the run log (SPIKE.md measurement sheet).
enum PlannerTier: String, Sendable, CaseIterable, Identifiable {
    case int8
    case int4

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .int8: return "int8 planner (default)"
        case .int4: return "int4 planner (smaller)"
        }
    }

    /// Bits for the engine's planner quantisation contract
    /// (ENGINE-NOTES.md: `plannerBits`): the value the pipeline
    /// validates against the planner bundle's config (and applies
    /// at load to a bf16 bundle). Build 29: the int4 tier's planner
    /// is the bf16 0.6B lite bundle, whose config carries NO
    /// quantization block — the ask is nil, so the engine loads it
    /// exactly as gated (PER 0.179), with no at-load conversion
    /// spike inside the phone's budget. The int8 tier's
    /// pre-quantised 1.7B bundle still validates against 8.
    var plannerBits: Int? {
        switch self {
        case .int8: return 8
        case .int4: return nil
        }
    }

    /// Build 22: the MLX buffer-cache ceiling for this tier, set by
    /// the engine adapter at the start of every run.
    ///
    /// Through Build 21 the adapter set 1 GiB for EVERY tier — the
    /// value the iPad measurements were taken with. The cache holds
    /// FREED buffers (they still count in phys_footprint until MLX
    /// returns them), so on the phone tier the allowance alone was
    /// ~40% of the whole per-app budget: André's second Build 20 run
    /// on the iPhone 13 was jetsam-killed DURING THE PLAN STAGE at
    /// 2,384 MB against a ≈2,462 MB limit — ~78 MB of headroom —
    /// with the 1.7 GB int4 planner as the only model loaded. The
    /// pipeline already clears the cache at every stage release, so
    /// what the ceiling bounds is within-stage accumulation (the
    /// planner's prefill debris is the plan-stage case). The phone
    /// tier caps it at 128 MiB: dead buffers go back to the OS
    /// promptly and the cache component of the footprint can never
    /// exceed 128 MB. The cost is more reallocation (speed, not
    /// correctness — MLX reallocates on demand); on a tier that is
    /// dying at 97% of its limit, survival outranks speed. The int8
    /// (iPad) tier keeps the measured 1 GiB.
    var mlxCacheLimitBytes: Int {
        switch self {
        case .int8: return 1 << 30
        case .int4: return 128 << 20
        }
    }

    /// Planner bundle for this tier on Hugging Face. Build 29: the
    /// int4 (phone) tier moves from the 1.7B int4 planner to the
    /// 0.6B LITE planner (bf16, 1.33 GB) — its measured gate PER
    /// 0.179 BEAT the 1.7B int4's 0.212 (ENGINE-NOTES), and the
    /// smaller plan working set is the plan-stage margin the
    /// iPhone 13 deaths review asked for (REVIEW-SYNTHESIS
    /// 2026-12-13, item 4: expected plan peak ≈1.9–2.1 GB). The
    /// engine already supports it (`.lite0_6B`); this is a
    /// catalogue change only. The int8 tier keeps the 1.7B int8.
    var plannerRepoID: String {
        switch self {
        case .int8: return "mlx-community/ACE-Step-1.5-planner-1.7B-8bit"
        case .int4: return "mlx-community/ACE-Step-1.5-planner-0.6B-bf16"
        }
    }

    /// Local folder name for this tier's planner. Build 24:
    /// DERIVED from the repo ID by the downloader's exact rule
    /// (BundleRepo.folderName — last path component), so the
    /// engine's path and the downloader's written path agree by
    /// construction; through Build 23 this was a hand-maintained
    /// literal that merely happened to agree. The derived values
    /// are unchanged: exactly `ACEStepBundles.plannerInt8Name` /
    /// `plannerInt4Name` in xocialize/mlx-ace-step-swift
    /// (verified 2026-11-16 against the engine source).
    var plannerFolderName: String {
        plannerRepoID.split(separator: "/").last.map(String.init) ?? plannerRepoID
    }

    /// Build 23: the DiT quantisation this tier asks the engine for.
    /// The int8 (iPad) tier keeps the bf16 DiT exactly as measured —
    /// nil, no quantisation anywhere. The int4 (phone) tier asks for
    /// 4 bits, satisfied NOT by quantising at load (the audit showed
    /// the conversion pass itself spikes inside the phone's ≈2,462 MB
    /// budget — LOAD-DIT-AUDIT-2026-12-13) but by the pre-quantised
    /// bundle below: its config.json carries the quantization block,
    /// the loader builds QuantizedLinears before the weights land,
    /// and the pipeline validates the bits match this ask.
    var ditBits: Int? {
        switch self {
        case .int8: return nil
        case .int4: return 4
        }
    }

    /// Turbo (DiT) bundle repo for this tier on Hugging Face. The
    /// int8 tier keeps the upstream bf16 turbo every measurement used.
    /// The int4 tier's repo is OUR pre-quantised 4-bit DiT — no
    /// upstream repo exists (the audit verified mlx-community ships
    /// pre-quantised planners only); it was produced offline from the
    /// pinned bf16 checkpoint by the engine's own quantisation rule
    /// (decoder Linears, group 64, 4-bit affine) and is hosted under
    /// André's account.
    ///
    /// Build 29: for the int4 tier this whole-bundle repo is
    /// RETIRED — the catalogue and the engine use the two split
    /// halves below (`ditRepoIDs`); this value remains only as the
    /// record of what Builds 23–28 downloaded (its folder is in
    /// ModelCleanup's historical set, reclaimed on first launch).
    var turboRepoID: String {
        switch self {
        case .int8: return "mlx-community/ACE-Step-1.5-turbo-bf16"
        case .int4: return "andrepato/ACE-Step-1.5-turbo-dit-4bit"
        }
    }

    /// Local folder name for this tier's turbo bundle. Build 24:
    /// derived from the repo ID by the downloader's exact rule
    /// (see plannerFolderName) — the values are unchanged
    /// ("ACE-Step-1.5-turbo-bf16" / "ACE-Step-1.5-turbo-dit-4bit").
    var turboFolderName: String {
        turboRepoID.split(separator: "/").last.map(String.init) ?? turboRepoID
    }

    // MARK: Build 29 — the split DiT (int4 tier)

    /// The split halves' repos: the whole 4-bit bundle, divided
    /// offline (`dit-4bit/split_bundle.py`, every tensor
    /// byte-identical) into the conditions half the one-tap
    /// conditions phase reads (encoder + detokenizer + FSQ
    /// quantizer, 1,426,833,681 B) and the decoder half (the DiT +
    /// null_condition_emb, 980,483,999 B). The cover/edit-only
    /// tokenizer weights (≈210 MB) are in NEITHER half — the phone
    /// catalogue drops them; cover/repaint stay on the whole
    /// bundle (int8 tier). The engine loads the halves in sequence
    /// and never holds both (ACEStepPipeline's split DiT path), so
    /// no DiT stage carries the whole 2,617 MB any more.
    static let ditConditionsRepoID = "andrepato/ACE-Step-1.5-turbo-dit-4bit-conditions"
    static let ditDecoderRepoID = "andrepato/ACE-Step-1.5-turbo-dit-4bit-decoder"

    /// Every DiT repo this tier's catalogue carries, in download
    /// order: one whole bundle (int8) or the two split halves
    /// (int4). The catalogue (`ModelBundles.repos`) is built from
    /// this — never from `turboRepoID` alone.
    var ditRepoIDs: [String] {
        switch self {
        case .int8: return [turboRepoID]
        case .int4: return [Self.ditConditionsRepoID, Self.ditDecoderRepoID]
        }
    }

    /// Split folder names, derived by the downloader's rule
    /// (Build 24) — "ACE-Step-1.5-turbo-dit-4bit-conditions" /
    /// "ACE-Step-1.5-turbo-dit-4bit-decoder". Only meaningful for
    /// the int4 tier; the engine adapter reads them only there.
    var ditConditionsFolderName: String {
        Self.ditConditionsRepoID.split(separator: "/").last.map(String.init) ?? Self.ditConditionsRepoID
    }
    var ditDecoderFolderName: String {
        Self.ditDecoderRepoID.split(separator: "/").last.map(String.init) ?? Self.ditDecoderRepoID
    }
}

/// Build 7: the mlx-swift version the vendored engine is pinned to
/// (vendor/mlx-ace-step-swift/Package.swift pins `.exact("0.32.3")`,
/// the version the engine was measured on). Written into launch.json
/// and named in the killed-run notes so every measurement is
/// attributable to an exact engine version — CI previously resolved
/// 0.33.0 silently under a `from:` requirement (review F-M4).
enum EngineVersions {
    static let mlxSwift = "0.32.3"
}

/// One generation request, engine-agnostic.
struct GenerationRequest: Sendable, Equatable {
    var caption: String
    var lyrics: String
    var language: String = "en"
    var durationSeconds: Int
    var seed: Int = 7
}

/// A progress beat from inside the engine. `stage` is the engine's own
/// phase name (plan / codes / denoise / decode on the direct API);
/// `fraction` is set when the engine reports done/total for the phase.
struct EngineProgress: Sendable {
    var stage: String
    var fraction: Double?
    /// Build 29: the MLX allocator's own stats (MB), sampled by the
    /// adapter on the engine thread at stage boundaries — the
    /// allocator-side counterpart of the view model's footprint
    /// samples, persisted per stage in the run record so the next
    /// death (if any) is measured from inside MLX too, not only by
    /// the 250 ms sampler the reviewers showed cannot see the
    /// killing peak. Nil on beats that carry no sample.
    var mlxActiveMB: Double? = nil
    var mlxCacheMB: Double? = nil
    var mlxPeakMB: Double? = nil
    /// Build 31: thermal pacing state, read from the pacer on the
    /// engine thread at the beat — paced seconds so far and the
    /// current thermal level's name. The view model merges them
    /// into the in-progress snapshot so a killed run's leftover
    /// shows how hot it ran and how much it paced.
    var thermalPacedSeconds: Double? = nil
    var thermalLevelName: String? = nil
    /// Build 31: the decode footprint curve (ring buffer, oldest →
    /// newest, MB) and the completed decode windows' peaks, on
    /// decode beats and the vae-done beat. The snapshot persists
    /// them at every write from the first decode beat on, so a
    /// death inside a decode window leaves that window's curve
    /// behind.
    var decodeCurveMB: [Double]? = nil
    var decodeWindowPeaksMB: [Double]? = nil
}

struct GenerationOutput: Sendable {
    var wavURL: URL
    /// Planner-chosen bpm / key / caption, as a printable summary.
    var metadataSummary: String
    /// Build 31: the thermal timeline for the run record
    /// (ThermalPacer.timelineSummary), nil when the adapter did
    /// not pace or observe (stub engine).
    var thermalTimeline: String? = nil
    /// Build 31: total seconds the pacer slept this run.
    var thermalPacedSeconds: Double? = nil
    /// Build 31: the final decode footprint curve + per-window
    /// peaks (DecodeCurveRecorder), nil when decode never ran.
    var decodeCurveMB: [Double]? = nil
    var decodeWindowPeaksMB: [Double]? = nil
}

enum MusicEngineError: Error, CustomStringConvertible {
    /// The engine library is not linked into this build, or the adapter
    /// reached a call site whose exact signature is still unverified.
    case notIntegrated(String)
    case bundlesMissing(URL)

    var description: String {
        switch self {
        case .notIntegrated(let why): return "Engine not integrated: \(why)"
        case .bundlesMissing(let dir): return "Model bundles not found at \(dir.path)"
        }
    }
}

/// Build 21: WHO or WHAT asked a run to stop — recorded by the
/// cancellation flag at the moment the stop is requested, never
/// inferred afterwards. Through Build 20 the flag carried two
/// anonymous bits and the run log labelled a stop by ELIMINATION:
/// any CancellationError that was not a background stop was written
/// up as "Cancelled from the UI", although no code recorded that a
/// user ever tapped anything. André's Build 20 run #4 (2026-12-12)
/// was recorded exactly that way and he stated plainly: "It was
/// not me that cancelled it." From this build the source is data,
/// set atomically with the stop bit (first stop wins), and every
/// label derives from it via `RunStopLabelling`.
enum RunStopSource: String, Codable, Equatable, Sendable {
    /// The Create tab's Cancel button, confirmed in its dialog.
    case userCancelCreate
    /// The run banner's Cancel button (Models / Songs tabs),
    /// confirmed in its dialog.
    case userCancelBanner
    /// The didEnterBackground observer: screen lock / app switch.
    case backgroundStop
    /// A stop bit was set without a recorded source. Kept as an
    /// explicit value so the labelling can say "not recorded"
    /// instead of guessing — the honest fallback, never a claim.
    case unrecorded

    /// The short truthful category for Diagnostics and the UI.
    var kindLabel: String {
        switch self {
        case .userCancelCreate, .userCancelBanner:
            return "User-cancelled"
        case .backgroundStop:
            return "Interrupted — the app left the foreground"
        case .unrecorded:
            return "Interrupted — stop source not recorded"
        }
    }

    /// The concrete provenance, for the record's detail text.
    var detailLabel: String {
        switch self {
        case .userCancelCreate:
            return "Cancel button on the Create tab (tap confirmed in the stop dialog)"
        case .userCancelBanner:
            return "Cancel button in the run banner (tap confirmed in the stop dialog)"
        case .backgroundStop:
            return "app entered background (screen lock / app switch)"
        case .unrecorded:
            return "no stop source was recorded"
        }
    }
}

/// Build 21: the run log's wording for a stopped run, derived
/// ONLY from the recorded stop source. Pure functions, pinned by
/// InterruptionDiagnosticsTests — in particular the rule that an
/// unrecorded stop is never written up as a user cancel.
enum RunStopLabelling {
    static func measurementNote(for source: RunStopSource) -> String {
        switch source {
        case .userCancelCreate:
            return "Cancelled by the user — Cancel button on the Create tab."
        case .userCancelBanner:
            return "Cancelled by the user — Cancel button in the run banner."
        case .backgroundStop:
            return "Stopped cleanly: app entered background (screen lock / app switch) mid-generation."
        case .unrecorded:
            return "Interrupted — the stop's source was not recorded, so this run is NOT labelled a user cancel. See the interruption record in Diagnostics."
        }
    }

    /// The run row's outcome word for a stopped run.
    static func outcome(for source: RunStopSource) -> String {
        switch source {
        case .userCancelCreate, .userCancelBanner:
            return "cancelled"
        case .backgroundStop, .unrecorded:
            return "interrupted"
        }
    }
}

/// Cooperative cancellation flag. The direct engine API polls a throwing
/// `checkpoint` closure before every planner token, DiT step and VAE
/// window (ENGINE-NOTES.md), so a shared flag is the cleanest bridge
/// between the UI's Cancel button and that closure.
final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    /// Build 21: the provenance of the FIRST stop request (see
    /// RunStopSource) and when it landed. Set under the same lock,
    /// in the same call that sets a stop bit, so a stop can never
    /// exist without its source being on record — the Build 20
    /// gap. First stop wins: a later request (e.g. a Cancel tap
    /// while a background stop is already draining) does not
    /// rewrite why the run actually stopped.
    private var sourceValue: RunStopSource?
    private var stopDateValue: Date?
    /// Build 5 (review fix 2): set when the app leaves the foreground
    /// (screen lock / app switch) mid-generation. The engine
    /// checkpoint throws on it exactly like a UI cancel, so the run
    /// stops cleanly BEFORE iOS refuses a background GPU submission
    /// and MLX turns that into a trap. Kept separate from `value` so
    /// the run log can say WHY the run stopped. Build 7: the trigger
    /// is didEnterBackground (with a background-task drain), not
    /// willResignActive — Control Center no longer kills runs.
    private var backgroundValue = false

    /// A user-confirmed cancel from the named surface. The
    /// source is required — there is no anonymous cancel any
    /// more (Build 21).
    func cancel(source: RunStopSource) {
        lock.lock()
        value = true
        if stopDateValue == nil {
            sourceValue = source
            stopDateValue = Date()
        }
        lock.unlock()
    }

    func requestBackgroundStop() {
        lock.lock()
        backgroundValue = true
        if stopDateValue == nil {
            sourceValue = .backgroundStop
            stopDateValue = Date()
        }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        value = false
        backgroundValue = false
        sourceValue = nil
        stopDateValue = nil
        lock.unlock()
    }

    /// Build 21: the recorded source of the stop that fired —
    /// `.unrecorded` when a stop bit is somehow set without one
    /// (defensive; every setter now records), so callers label
    /// from data instead of eliminating alternatives.
    var recordedStopSource: RunStopSource {
        lock.lock()
        defer { lock.unlock() }
        return sourceValue ?? .unrecorded
    }

    /// When the first stop was requested, if one was recorded.
    var recordedStopDate: Date? {
        lock.lock()
        defer { lock.unlock() }
        return stopDateValue
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value || backgroundValue
    }

    /// Whether the background bit is set. Build 21: the run
    /// paths branch on `recordedStopSource` instead; this stays
    /// for the flag's own documentation value in tests.
    var isBackgroundStopRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return backgroundValue
    }
}

/// The seam between the app and any song engine. The MLX implementation
/// is `MLXACEStepEngine`; everything else in the app talks only to this.
protocol MusicEngine: Sendable {
    /// Generates one song and writes it as a WAV at `outputURL`.
    /// `bundlesDirectory` is the directory the downloader filled with the
    /// four bundle folders for `tier`. `progress` is called from the
    /// generation thread; implementations must treat it as @Sendable.
    func generate(
        _ request: GenerationRequest,
        bundlesDirectory: URL,
        tier: PlannerTier,
        outputURL: URL,
        cancellation: CancellationFlag,
        progress: @escaping @Sendable (EngineProgress) -> Void
    ) async throws -> GenerationOutput
}
