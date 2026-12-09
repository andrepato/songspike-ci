import Foundation

/// Build 11 (P0 "Trust"): the pure decision logic behind the
/// general review's trust fixes, kept Foundation-only so the exact
/// shipping code is host-tested (Tests/TrustLogicTests) — no
/// device, no SwiftUI, no network.
///
/// The review's core complaint was not missing features but states
/// the user could not see or act on: a Create button that was
/// silently dead, a capability question answered only after a
/// 9.4 GB download, a watchdog that called a hash drain a stall.
/// Each decision below exists so the UI can say, in advance and in
/// plain language, what is true.

// MARK: - Device capability gate (P0.4 / review A6)

/// Can this device actually RUN song generation — answered from
/// the measured per-app memory limit BEFORE any model download
/// starts. Build 10 had no ACE-Step gate at all: the tier was
/// hard-fixed at int8, so a 4–6 GB phone could download ~9.4 GB of
/// models and only learn at the first jetsam that it could never
/// run them (review A6). The gate now picks the tier the device
/// can hold, or refuses openly.
///
/// The thresholds are engineering estimates from the staged
/// engine's measured shape (Build 5 review: all-resident peak
/// ~16 GB; staged load/release peak estimated ~6–8 GB at int8 —
/// the int4 planner trims roughly a gigabyte of that). They are
/// labelled estimates, not device measurements; launch.json
/// records the evaluated limit + verdict on every device so the
/// first real runs can correct them with evidence.
enum DeviceCapability: Equatable, Sendable {
    /// Generation can run; the planner tier this device should
    /// use (chosen automatically — there is no tier picker).
    case capable(preferredTier: PlannerTier)
    /// Generation cannot run on this device. Downloads are
    /// refused up front rather than into a dead end.
    case unsupported

    /// Per-app limit (MB) the int8 tier needs, estimated.
    static let int8MinimumLimitMB: Double = 7_000
    /// Per-app limit (MB) the int4 tier needs, estimated.
    static let int4MinimumLimitMB: Double = 5_800

    static func evaluate(perAppLimitMB: Double) -> DeviceCapability {
        if perAppLimitMB >= int8MinimumLimitMB {
            return .capable(preferredTier: .int8)
        }
        if perAppLimitMB >= int4MinimumLimitMB {
            return .capable(preferredTier: .int4)
        }
        return .unsupported
    }

    var isSupported: Bool {
        if case .capable = self { return true }
        return false
    }

    var preferredTier: PlannerTier? {
        if case .capable(let tier) = self { return tier }
        return nil
    }
}

// MARK: - Create reachability (P0.1)

/// Why Create cannot start a chain right now, derived from the
/// live states — so the Create section can SAY the reason in place
/// instead of the button being replaced, greyed without a word, or
/// the tap dying at a silent guard (the review's picker verdict:
/// the sheet was fine; everything around it was invisible).
enum CreateBlock: Equatable, Sendable {
    case none
    /// A song is already being written / performed.
    case alreadyCreating
    /// This device cannot run generation at all (capability gate).
    case deviceUnsupported
    /// The music models are downloading or being verified.
    case musicModelsBusy
    /// The writing model is downloading or being verified.
    case writingModelBusy

    static func derive(
        isCreating: Bool,
        deviceSupported: Bool,
        aceActive: Bool,
        aceValidating: Bool,
        gemmaActive: Bool
    ) -> CreateBlock {
        if isCreating { return .alreadyCreating }
        if !deviceSupported { return .deviceUnsupported }
        if aceActive || aceValidating { return .musicModelsBusy }
        if gemmaActive { return .writingModelBusy }
        return .none
    }
}

// MARK: - Watchdog vs hash drain (P0.3 / review A3)

enum WatchdogDecision: Equatable, Sendable {
    /// Progress is fine (or the idle window has not elapsed).
    case ok
    /// No live transfer, but landed files are still being
    /// hash-verified — that IS the run progressing. Build 10's
    /// watchdog could declare this state "stalled" 60 s after the
    /// last byte landed, while up to ~8.6 GB of deferred hashes
    /// drained on the serial hash queue (review A3).
    case validationDrain
    /// Genuinely stuck: over the idle window with no transfer, no
    /// active hash and no young drain to account for it.
    case stall
}

enum WatchdogLogic {
    /// How long a post-download hash drain may run before the
    /// watchdog stops believing in it (seconds). Beyond this with
    /// no hash actively progressing, the run is treated as stuck.
    static let drainGraceSeconds: Double = 600

    static func decision(
        idleSeconds: Double,
        hasBegunFile: Bool,
        hasLiveTask: Bool,
        pendingValidation: Bool,
        hashRunning: Bool,
        drainAgeSeconds: Double?
    ) -> WatchdogDecision {
        guard idleSeconds > 60, hasBegunFile else { return .ok }
        // The drain is believed while it is YOUNG — whether a hash
        // is running right now (hashRunning) or the scheduler is
        // between jobs. Past the grace the run is stuck either
        // way: a single hash job on the largest file finishes in
        // well under ten minutes on any supported device, so an
        // older drain means the scheduler wedged, not slow work.
        if !hasLiveTask && pendingValidation,
           (drainAgeSeconds ?? 0) < drainGraceSeconds {
            return .validationDrain
        }
        return .stall
    }
}

// MARK: - Persisted create intent (P0.6 / review A13)

/// A Create tap that is waiting on downloads, persisted to disk —
/// Build 10 kept the "your song starts automatically" promise in
/// memory only, so a relaunch during the writing-model download
/// silently broke it (review A13). The intent now survives: when
/// the downloads complete it resumes the chain, and if the app is
/// relaunched with everything ready it surfaces as a one-tap
/// Continue in the Create section instead of vanishing.
struct PendingCreateIntent: Codable, Equatable, Sendable {
    /// The picked style's display name (resolved against the
    /// style catalogue on load; an unknown name drops the intent).
    var styleName: String
    var requestedAt: Date
}

// MARK: - Per-song seed (Build 12 / P1 variety pack)

/// Every generation gets a FRESH random seed. Builds ≤ 11 used
/// the GenerationRequest default of 7 for every song ever made —
/// same seed + a similar caption is how "Another" (and a different
/// genre pick) could come back sounding like the same song
/// (review A7). The seed is still recorded in the run record, so
/// traceability survives; it is just no longer a constant.
enum SongSeed {
    static func next() -> Int {
        Int.random(in: 1...2_147_483_647)
    }
}

// MARK: - Persisted writing variation (Build 12 / P1 variety pack)

/// The Gemma writing variation counter, persisted to disk.
/// Builds ≤ 11 kept it in memory (GemmaSongwriter.tapCount), so
/// every cold start reset the mood/theme rotation to its first
/// pairing — the same "new" song ingredients after every relaunch
/// (review A8). Persisted, the rotation advances across launches
/// exactly as it does within a session.
struct VariationState: Codable, Equatable, Sendable {
    var counter: Int = 0
}

enum VariationStore {
    static let fileName = "variation-state.json"

    static func fileURL(documentsDirectory: URL) -> URL {
        documentsDirectory.appendingPathComponent(fileName)
    }

    static func load(documentsDirectory: URL) -> VariationState {
        guard let data = try? Data(contentsOf: fileURL(documentsDirectory: documentsDirectory)),
              let state = try? JSONDecoder().decode(VariationState.self, from: data) else {
            return VariationState()
        }
        return state
    }

    static func save(_ state: VariationState, documentsDirectory: URL) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: fileURL(documentsDirectory: documentsDirectory), options: [.atomic])
    }

    /// Advance the rotation and persist the new value; returns the
    /// variation to use for this song.
    static func next(documentsDirectory: URL) -> Int {
        var state = load(documentsDirectory: documentsDirectory)
        state.counter += 1
        save(state, documentsDirectory: documentsDirectory)
        return state.counter
    }
}

// MARK: - Pending-wait coherence (Build 12)

/// Which unfinished download a pending create intent is actually
/// waiting on — NAMED, never the generic plural "the downloads".
enum PendingBlocker: Equatable, Hashable, Sendable {
    case aceStep
    case gemma
}

/// What the awaited download is verifiably doing right now.
enum PendingPhase: Equatable, Sendable {
    /// A transfer is running; progress figures are live.
    case downloading
    /// Bytes are all on disk; hashes are being checked.
    case verifying
    /// NOT running, NOT complete: the wait is dead. The reason is
    /// the downloader's own failure message when one survives in
    /// this process, else nil (a previous process's failure
    /// message does not persist — that gap is what stranded
    /// André's Rock intent in Build 11).
    case stalled(reason: String?)
}

/// What the app does about the wait — derived, so the UI copy and
/// the reconciliation action can never disagree.
enum PendingAction: Equatable, Sendable {
    /// Genuinely in flight AND the user asked for this song in
    /// this session: "starts automatically" is truthful.
    case waitAuto
    /// Genuinely in flight, but the intent was RESTORED at launch
    /// (Build 14): the download lands, and then nothing starts —
    /// the intent surfaces as "Make it now". A restored intent
    /// never advances on a downloader snapshot, however the
    /// launch ordering falls out (crash review #1).
    case awaitUser
    /// Dead wait: restart the Gemma download (once per launch).
    /// Build 16: reachable only when the download was actually
    /// begun (in Models, by the user) — a never-begun download
    /// derives `.downloadInModels` instead, so no path from a
    /// Create-side wait can start it.
    case restartGemma
    /// Dead wait: restart the ACE-Step download (once per launch).
    case restartACE
    /// Build 16: the writing model was NEVER downloaded — not a
    /// stall, a missing setup step. André's order (2026-12-09):
    /// the writing model downloads from the Models section, as
    /// part of setup; Create never starts it. The wait's action
    /// is therefore not a restart and not a resume — it points
    /// at the Models download, and the intent waits.
    case downloadInModels
    /// Dead wait, already auto-restarted once this launch (or the
    /// setup intro has not been acknowledged, or the intent was
    /// restored at launch and the user has not acted): say so
    /// plainly and let the user act — never loop, never lie
    /// about automation.
    case surfaceStalled
}

struct PendingWait: Equatable, Sendable {
    var blocker: PendingBlocker
    var phase: PendingPhase
    var action: PendingAction
    /// Live progress of the blocker (0…1); -1 while unmeasurable.
    var fraction: Double
    var bytesDownloaded: Int64
    var bytesTotal: Int64
    var liveBytesPerSecond: Double

    /// "Starts automatically when it lands" may only be said
    /// while this is true.
    var autoStartIsTruthful: Bool { action == .waitAuto }
}

/// Derives the pending intent's wait state from the two
/// downloaders' primitive states. Returns nil when nothing is
/// awaited (both ready — the caller starts or offers the chain).
///
/// Build 14 adds `chainArmed`: whether the user created the
/// intent in THIS process. A restored intent (not armed) derives
/// display-only actions — `.awaitUser` while its download is in
/// flight, `.surfaceStalled` when it is dead — because launch
/// and restore never start work (see LaunchGate below).
///
/// Build 16 adds `gemmaBegun`: whether the writing-model
/// download was ever begun (the user started it in Models —
/// bytes on disk, a live or failed run, anything but the
/// never-touched idle state). A never-begun Gemma wait derives
/// `.downloadInModels` under every flag combination: the
/// writing model is a setup download now, and no Create-side
/// derivation may start it (André, 2026-12-09).
///
/// Build 12 exists because Build 11 never derived this: the
/// intent waited on "the downloads" as an undifferentiated whole,
/// the Gemma downloader's failure lived only in process memory,
/// and after a relaunch the intent could wait forever on a
/// download that was not running, with the UI still promising it
/// "starts automatically when the downloads finish" (André's
/// 2026-12-05 screenshot: ACE ready, Gemma missing, Stage Idle,
/// nothing on screen downloading).
enum PendingWaitLogic {
    static func derive(
        aceReady: Bool,
        aceActive: Bool,
        aceValidating: Bool,
        aceFraction: Double,
        aceBytesDownloaded: Int64,
        aceBytesTotal: Int64,
        aceLiveBytesPerSecond: Double,
        gemmaReady: Bool,
        gemmaActive: Bool,
        gemmaValidating: Bool,
        gemmaFailure: String?,
        gemmaFraction: Double,
        gemmaBytesDownloaded: Int64,
        gemmaBytesTotal: Int64,
        gemmaLiveBytesPerSecond: Double,
        gemmaBegun: Bool,
        autoRestartUsed: Bool,
        setupAcknowledged: Bool,
        chainArmed: Bool
    ) -> PendingWait? {
        if !aceReady {
            if aceActive || aceValidating {
                return PendingWait(
                    blocker: .aceStep,
                    // Verifying is its own phase (P1): the final
                    // hash drain (all bytes landed, checks running)
                    // and standalone validation scans. Mid-download
                    // per-file checks still read as downloading.
                    phase: (aceValidating && !aceActive)
                        || (aceValidating && aceFraction >= 0.999)
                        ? .verifying : .downloading,
                    // Build 14: "starts automatically" requires
                    // an in-session request — a restored intent's
                    // download landing starts nothing by itself.
                    action: chainArmed ? .waitAuto : .awaitUser,
                    fraction: aceFraction,
                    bytesDownloaded: aceBytesDownloaded,
                    bytesTotal: aceBytesTotal,
                    liveBytesPerSecond: aceLiveBytesPerSecond)
            }
            return PendingWait(
                blocker: .aceStep,
                phase: .stalled(reason: nil),
                // Build 14: a restored intent's dead wait never
                // auto-restarts either — it surfaces with a
                // Resume / Make-it-now action instead.
                action: (autoRestartUsed || !setupAcknowledged || !chainArmed) ? .surfaceStalled : .restartACE,
                fraction: aceFraction,
                bytesDownloaded: aceBytesDownloaded,
                bytesTotal: aceBytesTotal,
                liveBytesPerSecond: -1)
        }
        if !gemmaReady {
            if gemmaActive || gemmaValidating {
                return PendingWait(
                    blocker: .gemma,
                    phase: (gemmaValidating && gemmaFraction >= 0.999)
                        || (gemmaValidating && !gemmaActive)
                        ? .verifying : .downloading,
                    action: chainArmed ? .waitAuto : .awaitUser,
                    fraction: gemmaFraction,
                    bytesDownloaded: gemmaBytesDownloaded,
                    bytesTotal: gemmaBytesTotal,
                    liveBytesPerSecond: gemmaLiveBytesPerSecond)
            }
            return PendingWait(
                blocker: .gemma,
                phase: .stalled(reason: gemmaFailure),
                // Build 16: a writing-model download that was
                // never begun is not a stall at all — it is a
                // setup step the user has not taken. It derives
                // the Models-download action under EVERY flag
                // combination (armed or restored, restart unused
                // or spent): no derivation from a Create-side
                // wait may start this download, so the one
                // auto-restart and the Resume semantics below
                // apply only to a download the user DID begin
                // in Models.
                // A failure delivered in THIS process (reason
                // present) is handled by the snapshot handler's
                // own clear-and-explain path — never auto-restart
                // over it. A reason-less stall of a BEGUN download
                // is a previous process's death: that one gets
                // the restart — but only when the user created
                // the wait in this session (Build 14: a restored
                // intent's dead wait surfaces instead of
                // restarting).
                action: !gemmaBegun
                    ? .downloadInModels
                    : gemmaFailure != nil || autoRestartUsed || !setupAcknowledged || !chainArmed
                    ? .surfaceStalled : .restartGemma,
                fraction: gemmaFraction,
                bytesDownloaded: gemmaBytesDownloaded,
                bytesTotal: gemmaBytesTotal,
                liveBytesPerSecond: -1)
        }
        return nil
    }
}

// MARK: - Pending-wait presentation (Build 15)

/// One action a surface may offer for a pending intent. The SET
/// is part of the presentation value: a surface renders exactly
/// these actions, never a subset it composes itself.
enum PendingWaitAction: Equatable, Hashable, Sendable {
    /// Restart the named blocker's download (a dead wait's
    /// user-driven restart — the launch gate forbids the app
    /// doing this on its own for a restored intent).
    case resume(PendingBlocker)
    /// Everything the intent needs is downloaded: start the
    /// chain now, on the user's tap.
    case makeItNow
    /// Build 16: the writing model was never downloaded — send
    /// the user to the Models tab, where its Download button
    /// lives. This action NEVER starts the download itself:
    /// Create (and every surface rendering the wait) must not
    /// be able to initiate it (André, 2026-12-09).
    case downloadInModels
    /// Drop the parked request.
    case cancel

    /// The button title — part of the presentation, so every
    /// surface's button for the same action reads the same.
    var title: String {
        switch self {
        case .resume(.gemma): return "Resume writing-model download"
        case .resume(.aceStep): return "Resume music-model download"
        case .makeItNow: return "Make it now"
        case .downloadInModels: return "Download in Models"
        case .cancel: return "Cancel"
        }
    }
}

/// Build 15: THE presentation of a pending intent's wait —
/// headline, detail and the complete action set, computed ONCE
/// from the derived wait (PendingWaitLogic) plus the
/// everything-ready fact. Every surface that shows this state —
/// the RunStatusBanner on Models and Songs, the Create tab's
/// pending block, the Models writing-model entry — renders THIS
/// value. No surface composes its own detail text or its own
/// subset of actions for the wait again.
///
/// Builds 12–14 each fixed the derivation they were aimed at and
/// left sibling renderings deriving the same state their own
/// way. André's 2026-12-08 screenshot (Build 14, Models tab) is
/// the proof: one card whose headline said the writing-model
/// download "is not running" while its own detail line claimed
/// "SongSpike restarted it. Your Rock song starts automatically
/// when it lands" — the headline was keyed on (blocker, phase),
/// the detail on action, in two separate computed properties,
/// and the restart copy asserted as a completed fact something
/// the derivation could not guarantee at render time; the same
/// card offered only Cancel, the Resume living on another tab.
/// Keying every string on the FULL wait (blocker × phase ×
/// action) in this one value makes that class of disagreement
/// unrepresentable, and the host tests assert the rendered
/// strings themselves (Tests/TrustLogicTests).
struct PendingWaitPresentation: Equatable, Sendable {
    var headline: String
    var detail: String?
    var actions: [PendingWaitAction]
    /// The blocker is mid-transfer: surfaces show its live
    /// progress figures (from the wait) under the headline.
    var showsProgress: Bool

    /// The one construction — called only for a parked intent,
    /// and always returns its presentation. `wait == nil` means
    /// both downloads are ready: the offer is "Make it now" when
    /// the chain can start this moment (`createReady`), and a
    /// cancellable parked note in the brief window where the
    /// files are all on disk but a final check is still running
    /// (Build 14 showed a headline-less Cancel there; the state
    /// stays reachable, now with its headline).
    static func make(
        styleName: String,
        wait: PendingWait?,
        createReady: Bool
    ) -> PendingWaitPresentation? {
        guard let wait else {
            return PendingWaitPresentation(
                headline: "Next: a \(styleName) song — everything it needs is downloaded.",
                detail: createReady
                    ? "Tap \u{201C}Make it now\u{201D} and your \(styleName) song starts."
                    : nil,
                actions: createReady ? [.makeItNow, .cancel] : [.cancel],
                showsProgress: false)
        }
        let headline: String
        switch (wait.blocker, wait.phase) {
        case (.aceStep, .downloading):
            headline = "Next: a \(styleName) song — waiting for the music models to download."
        case (.aceStep, .verifying):
            headline = "Next: a \(styleName) song — the music models are downloaded; their files are being verified."
        case (.gemma, .downloading):
            headline = "Next: a \(styleName) song — waiting for the writing model (Gemma) to download."
        case (.gemma, .verifying):
            headline = "Next: a \(styleName) song — the writing model is downloaded; its files are being verified."
        case (.aceStep, .stalled(_)):
            headline = "Next: a \(styleName) song — but the music-model download is not running."
        case (.gemma, .stalled(_)):
            // Build 16: a never-begun writing-model download is
            // not "not running" — it was never started, because
            // starting it is a Models-tab setup act, not
            // something a dead download did. The headline says
            // the plainer truth for that action.
            headline = wait.action == .downloadInModels
                ? "Next: a \(styleName) song — the writing model isn't downloaded yet."
                : "Next: a \(styleName) song — but the writing-model download is not running."
        }
        let detail: String
        let actions: [PendingWaitAction]
        switch wait.action {
        case .waitAuto:
            // In flight AND asked for in this session: the
            // auto-start promise is the derivation's own truth.
            detail = "It starts automatically when that finishes — no need to tap again."
            actions = [.cancel]
        case .awaitUser:
            // In flight, but the intent was restored at launch:
            // the landing starts nothing by itself.
            detail = "This request was saved before SongSpike was last closed, "
                + "so nothing starts on its own. When this finishes, "
                + "tap \u{201C}Make it now\u{201D} and your \(styleName) song starts."
            actions = [.cancel]
        case .restartGemma, .restartACE:
            // The reconciliation performs this restart in the
            // same pass that publishes the wait — stated as the
            // ongoing act it is, never as a completed fact the
            // render cannot verify (the Build 14 screenshot's
            // "SongSpike restarted it" over a download that was
            // not, in the end, running).
            detail = "That download had stopped. SongSpike is restarting it — "
                + "your \(styleName) song starts automatically when it lands."
            actions = [.cancel]
        case .downloadInModels:
            // Build 16: the writing model is a setup download
            // that lives in Models. The words name the one
            // action offered — go to Models and download it
            // there — and promise nothing automatic: the song
            // waits, saved, until the model is ready and the
            // user says "Make it now".
            detail = "The writing model (about 0.8 GB) is part of setup — "
                + "it downloads from the Models tab, and Create never starts it. "
                + "Your \(styleName) song stays saved here until it's ready."
            actions = [.downloadInModels, .cancel]
        case .surfaceStalled:
            // A dead wait the app will not restart on its own:
            // the words name exactly the actions offered below
            // them — Resume and Cancel, on EVERY surface.
            if case .stalled(let reason) = wait.phase, let reason {
                detail = "It stopped: \(reason) "
                    + "Tap Resume to restart the download, or Cancel to drop the request."
            } else {
                detail = "It stopped and did not restart on its own. "
                    + "Tap Resume to restart the download, or Cancel to drop the request."
            }
            actions = [.resume(wait.blocker), .cancel]
        }
        return PendingWaitPresentation(
            headline: headline,
            detail: detail,
            actions: actions,
            showsProgress: wait.phase == .downloading)
    }

    /// What happens when the writing-model download lands,
    /// stated from the wait's derived action — the Create tab's
    /// Gemma download block used to compose this itself (Build
    /// 14); it now renders this shared derivation. The three
    /// truths, kept separate: an in-session wait auto-starts, a
    /// restored wait lands and waits for "Make it now", and
    /// with no wait parked nothing is promised.
    static func gemmaLandingCaption(action: PendingAction?) -> String {
        switch action {
        case .waitAuto:
            return "Continues in the background if you leave the app. "
                + "Your song starts automatically when the download finishes."
        case .awaitUser:
            return "Continues in the background if you leave the app. "
                + "When it lands, tap Make it now — a saved request never starts on its own."
        default:
            return "Continues in the background if you leave the app."
        }
    }
}

enum PendingCreateStore {
    static let fileName = "pending-create.json"

    static func fileURL(documentsDirectory: URL) -> URL {
        documentsDirectory.appendingPathComponent(fileName)
    }

    static func load(documentsDirectory: URL) -> PendingCreateIntent? {
        guard let data = try? Data(contentsOf: fileURL(documentsDirectory: documentsDirectory)),
              let intent = try? JSONDecoder().decode(PendingCreateIntent.self, from: data) else {
            return nil
        }
        return intent
    }

    static func save(_ intent: PendingCreateIntent, documentsDirectory: URL) {
        guard let data = try? JSONEncoder().encode(intent) else { return }
        try? data.write(to: fileURL(documentsDirectory: documentsDirectory), options: [.atomic])
    }

    static func clear(documentsDirectory: URL) {
        try? FileManager.default.removeItem(at: fileURL(documentsDirectory: documentsDirectory))
    }
}

// MARK: - Launch gate (Build 14 / crash review #1 + #2)

/// Build 14: the structural replacement for Build 11's
/// `launchRestoreDone` boolean — the guard the 2026-12-06 crash
/// review proved can never work. The boolean was set as the last
/// line of `GenerationViewModel.init`, but both downloaders emit
/// their current snapshot synchronously when their handlers are
/// attached during that same init, and the handlers' work runs in
/// Tasks that can only execute after init returns — so the first
/// handler run always saw the flag already true, and a restored
/// intent started a full Gemma + ACE-Step run at launch, unasked.
///
/// This gate makes the invariant independent of that scheduling
/// race BY CONSTRUCTION. A downloader snapshot (or a return to
/// the foreground) may advance a parked intent into the create
/// chain only when ALL THREE hold:
///
///   1. `restoreFinished` — the launch restore pass is over;
///   2. `userArmed` — the user has acted in THIS process (a
///      style tap, or "Make it now" on a surfaced intent);
///   3. the app is in the foreground at the moment of advance.
///
/// Snapshots arriving before (1) — the exact Build 13 init
/// ordering — fail the gate. Snapshots arriving after (1) with
/// no (2) fail it too: a restored intent is DISPLAY ONLY, and
/// surfaces as a named wait + "Make it now" (the Build 11
/// promise, now actually enforced). Condition (3) is crash
/// review #2: a run whose start condition becomes true in a
/// background wake waits for the next foregrounding instead of
/// starting GPU work in the background.
///
/// The gate is a value type with no inputs but the three facts,
/// so the host tests drive it through the init-order event
/// sequences directly (Tests/TrustLogicTests).
struct LaunchGate: Equatable, Sendable {
    private(set) var restoreFinished = false
    private(set) var userArmed = false

    /// Called once, at the end of the launch restore pass.
    mutating func finishRestore() { restoreFinished = true }

    /// Called ONLY from the user's own entry points (style tap,
    /// "Make it now") — never from a handler, a restore, or a
    /// timer.
    mutating func armByUser() { userArmed = true }

    /// The one question a snapshot/foreground handler asks
    /// before advancing a parked intent into the create chain.
    func mayAdvanceChain(appForeground: Bool) -> Bool {
        restoreFinished && userArmed && appForeground
    }

    /// May the pending-wait reconciliation perform its one
    /// auto-restart of a dead download? Only for a wait the user
    /// created in this session, after restore — a restored
    /// intent's dead wait surfaces instead (PendingWaitLogic
    /// derives `.surfaceStalled` for it; this is the second,
    /// independent lock on the same door).
    var mayAutoRestart: Bool { restoreFinished && userArmed }
}

// MARK: - Download summary (Build 16)

/// What a model entry's summary line names: the ONE file being
/// processed right now, and what is being done to it.
enum DownloadPhase: Equatable, Sendable {
    case downloading
    case verifying
}

/// Build 16: the summary-level view of a multi-file download,
/// derived purely from the snapshot's per-file rows — André's
/// order (2026-12-09): the Models screen no longer lists every
/// file per row ("that's too much"); it answers "what is it
/// doing right now?" with the current file's name + phase, on
/// top of the overall bytes/percent/speed the entry already
/// shows. The full per-file list still exists — one tap away,
/// behind the entry's "File details" disclosure, rendered from
/// the same rows this summary derives from.
///
/// Priority is deliberate: a live transfer is the headline act,
/// so a row in the "downloading" state wins even while a landed
/// sibling is being hash-verified alongside it (the downloaders
/// chain the next file first and verify landed files
/// concurrently — that verification is detail, in the
/// disclosure). With no transfer running, the file being
/// verified is the current one (the final hash drain). The
/// downloader's own active-file name is the fallback for states
/// the rows don't mark (e.g. a file between row updates).
/// Nothing current → both fields nil, and the entry shows no
/// current-file line at all rather than inventing one.
struct DownloadSummary: Equatable, Sendable {
    var currentFileName: String?
    var phase: DownloadPhase?

    static func derive(
        rows: [(name: String, state: String)],
        verifyingFileName: String?,
        activeFileName: String?
    ) -> DownloadSummary {
        if let downloading = rows.first(where: { $0.state == "downloading" }) {
            return DownloadSummary(currentFileName: downloading.name, phase: .downloading)
        }
        if let verifyingFileName {
            return DownloadSummary(currentFileName: verifyingFileName, phase: .verifying)
        }
        if let verifying = rows.first(where: { $0.state == "verifying" }) {
            return DownloadSummary(currentFileName: verifying.name, phase: .verifying)
        }
        if let activeFileName {
            return DownloadSummary(currentFileName: activeFileName, phase: .downloading)
        }
        return DownloadSummary(currentFileName: nil, phase: nil)
    }
}
