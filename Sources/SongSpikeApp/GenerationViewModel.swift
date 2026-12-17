import Foundation
import UIKit

/// Drives the single spike screen: model download, generation with live
/// stage / elapsed / peak-memory readouts, and run logging.
///
/// Visible progress is a core feature of this app (André's rule: enough
/// visibility to tell a slow load from a stuck one), so the ticker below
/// samples the clock and the memory footprint for the whole run, not
/// just at the end.
@MainActor
final class GenerationViewModel: ObservableObject {

    // Inputs
    @Published var caption: String =
        "Female-fronted symphonic heavy metal, powerful gritty alto lead vocal, "
        + "slight rasp, huge layered chorus harmonies, double-kick drums, "
        + "distorted rhythm guitars, orchestral strings, anthemic, 150 BPM, D minor"
    @Published var lyrics: String =
        "[Verse]\nI was raised where the pine trees bend,\n"
        + "Where the winter writes its name in stone,\n"
        + "Every scar is a map, every storm is a friend,\n"
        + "And I learned how to sing alone.\n\n"
        + "[Chorus]\nRaise the hammer, raise the storm,\n"
        + "I was born where the cold winds form,\n"
        + "Sing for the fallen, sing for the free,\n"
        + "Valhalla is calling me."
    @Published var durationSeconds: Int = 60
    /// Build 10: download source preference — Auto races
    /// huggingface.co vs hf-mirror.com by measured on-device
    /// throughput; the other two pin a source. Persisted by
    /// SourceRacer; changing it pokes both downloaders so the next
    /// task created uses the new source.
    @Published var sourcePreference: DownloadSourcePreference = SourceRacer.preference() {
        didSet {
            SourceRacer.setPreference(sourcePreference)
            ModelDownloader.shared.noteSourcePreferenceChanged()
            GemmaDownloader.shared.noteSourcePreferenceChanged()
        }
    }
    /// Build 16: the tab bar's selection lives here so a
    /// pending-wait action can take the user to a tab — the
    /// "Download in Models" action of a never-downloaded writing
    /// model selects the Models tab (index 0). It never starts
    /// anything; it only moves the user to where the download
    /// deliberately lives.
    @Published var selectedTab: Int = 0
    @Published var tier: PlannerTier = .int8 {
        didSet {
            refreshModelsReady()
            downloader.repairScan(tier: tier)
        }
    }

    // Live run state
    @Published private(set) var isGenerating = false
    @Published private(set) var stageLabel = "Idle"
    @Published private(set) var stageFraction: Double?
    @Published private(set) var elapsedSeconds: Double = 0
    @Published private(set) var liveMemoryMB: Double = 0
    @Published private(set) var peakMemoryMB: Double = 0
    @Published private(set) var availableMemoryMB: Double = 0

    // Download state
    @Published private(set) var modelsReady = false
    @Published private(set) var downloadSnapshot = DownloadSnapshot.empty
    /// A model file the integrity checks found corrupt (Build 4):
    /// the models section names it and offers Repair, which
    /// re-downloads just that file.
    @Published private(set) var corruptFileName: String?

    // Build 9: Gemma one-button creation state.
    @Published private(set) var gemmaSnapshot = GemmaDownloadSnapshot.empty
    @Published private(set) var gemmaReady = GemmaBundle.isDownloaded
    /// Build 25: the most recent orphan cleanup (persisted by
    /// ModelCleanup, read back here and refreshed whenever a
    /// pass removes something) — Models shows what was
    /// reclaimed; nothing is ever deleted silently.
    @Published private(set) var lastCleanup: CleanupRecord?
    /// Build 25: per-bundle on-disk sizes + the Models total,
    /// measured off the main thread (see refreshModelStorage).
    @Published private(set) var modelStorage: ModelStorageSummary?
    /// Title of the last Gemma-written song (shown with the result).
    @Published private(set) var lastSongTitle: String?
    /// True while a Create-a-song chain (writing or performing) runs.
    @Published private(set) var isCreatingSong = false
    /// Build 11 (P0.6 / review A13): a Create tap that is waiting
    /// on downloads, as a PERSISTED intent — Build 10 kept this in
    /// memory only, so a relaunch during the writing-model
    /// download silently broke the "starts automatically" promise.
    /// The intent survives in Documents (PendingCreateStore).
    /// Build 14 (crash review #1): the resume is split by origin —
    /// an intent created by a tap in THIS process resumes on its
    /// own when the downloads land (foreground only); an intent
    /// RESTORED at launch never advances on its own and surfaces
    /// as a named wait / one-tap "Make it now" instead.
    @Published private(set) var pendingCreateStyle: SongStyle?
    /// Build 12: the pending intent's DERIVED wait state — which
    /// download blocks it (named), what that download is verifiably
    /// doing, and what the app does about it. Build 11 rendered
    /// the intent with one unconditional line ("it starts
    /// automatically when the downloads finish") even when the
    /// awaited Gemma download had died in a previous process and
    /// nothing was running — André's 2026-12-05 screenshot:
    /// bundles ready, Stage Idle, a song "waiting" on nothing.
    /// The wait is now derived (PendingWaitLogic, host-tested)
    /// and reconciled: a dead wait the user created in this
    /// session restarts its download once per launch, or says
    /// plainly that it stopped. Build 14: a RESTORED intent's
    /// wait is display-only — it never restarts and never
    /// auto-starts; it surfaces with Resume / "Make it now".
    @Published private(set) var pendingWait: PendingWait?
    /// Build 12: the one auto-restart a dead wait gets per launch
    /// (a restart that also dies must surface, not loop).
    private var pendingAutoRestartUsed = false
    /// Build 12 (P1 first-launch honesty): until the user has
    /// seen and accepted the setup statement (sizes, minutes per
    /// song, app-open contract), NO download starts — not from
    /// the models button, not from a Create tap. Existing users
    /// (models on disk, or the flag set) never see it.
    @Published private(set) var needsSetupIntro: Bool = false
    private static let setupAcknowledgedKey = "songspike.setupAcknowledged.v1"
    var setupAcknowledged: Bool {
        UserDefaults.standard.bool(forKey: Self.setupAcknowledgedKey)
            || modelsReady || gemmaReady
    }
    /// Build 10: the style the user picked in the Create sheet —
    /// the chain's one choice. Remembered across the writing-model
    /// download auto-continue.
    private var pendingStyle: SongStyle = .vikingMetal
    /// Build 11 (P0.1): the Create section's own feedback line —
    /// every createSong outcome that does not start the chain sets
    /// this (never a silent return, never only an error at the
    /// bottom of the Form). Cleared when a chain starts.
    @Published private(set) var createFeedback: String?
    /// Build 17 (iPhone freeze review, Claude F1 / Codex #5):
    /// the device's free storage, published — refreshed OFF the
    /// main thread, at most every 10 s (see refreshFreeSpace).
    /// Builds ≤ 16 queried `volumeAvailableCapacityForImportant
    /// UsageKey` synchronously inside ModelsView's body — twice
    /// per render, and renders republish up to ~4×/s during
    /// downloads — putting repeated blocking CacheDelete IPCs on
    /// the main thread of the launch tab. Views now read this
    /// stored value only; -1 means "not measured yet / could not
    /// be measured".
    @Published private(set) var freeSpaceBytes: Int64 = -1
    private var lastFreeSpaceRefresh = Date.distantPast
    /// Build 14 (crash review #1): the launch gate — the
    /// structural replacement for Build 11's `launchRestoreDone`
    /// boolean, which the review proved could never block the
    /// first snapshot (it was set at the end of init; the
    /// handlers' Tasks run only after init returns, so they
    /// always saw it true, and a restored intent started a full
    /// song run at launch, unasked). A parked intent now advances
    /// into the create chain only when the gate's three facts all
    /// hold — restore finished, the user acted in THIS process,
    /// and the app is in the foreground. See LaunchGate in
    /// TrustLogic.swift; the ordering is host-tested there.
    private var launchGate = LaunchGate()
    /// Build 10 (generation engagement): the song being created
    /// right now — title + full lyrics are published the moment
    /// Gemma's writing lands, so the user reads the song while
    /// ACE-Step performs it (display only).
    @Published private(set) var creatingTitle: String?
    @Published private(set) var creatingLyrics: String?
    /// Build 10: the created-songs list (My Songs) — every WAV in
    /// Documents/Outputs, newest first, with its Gemma title from
    /// the sidecar written at creation time when there is one.
    @Published private(set) var createdSongs: [CreatedSong] = []

    /// True while the background download session has a live run.
    var isDownloading: Bool { downloadSnapshot.isActive }

    /// Show the detailed download UI when a download is running, or
    /// when the selected tier has a partial download on disk.
    /// Build 11 (review A11): an ACTIVE run shows its progress even
    /// at fraction 1.0 — Build 10 hid it exactly then, so during
    /// the final hash drain the models section fell back to the
    /// "Download model bundles" button and read as if the download
    /// had been lost. (A completed tier never reaches here:
    /// modelsReady renders first.)
    var showDownloadProgress: Bool {
        let snapshot = downloadSnapshot
        guard snapshot.filesTotal > 0 else { return false }
        if snapshot.isActive { return true }
        guard snapshot.overallFraction < 1 else { return false }
        return snapshot.tierRawValue == tier.rawValue
    }

    // Results
    @Published private(set) var lastOutputURL: URL?
    @Published private(set) var lastMetadataSummary: String?
    @Published private(set) var lastMeasurementRow: String?
    @Published var errorMessage: String?
    /// Build 7: the previous run's "killed" row, surfaced at launch.
    /// Build 5/6 wrote the row to runs.csv/json but never showed it —
    /// a crashed run was invisible in the UI (review F-H2).
    @Published private(set) var killedRunNotes: String?
    /// Build 10: the previous process died during a DOWNLOAD —
    /// André's Build 9 "silently crashes while downloading" left
    /// no evidence because the Build 7 diagnostics only arm around
    /// generation. Captured by both downloaders from their
    /// persisted state at init; also recorded to
    /// Documents/download-deaths.jsonl.
    @Published private(set) var interruptedDownloadNotes: String?
    /// Build 18: the most recent failure's concrete record —
    /// persisted by the failing step (FailureDiagnostics) and
    /// read back here, so the Diagnostics section shows the
    /// actual reason (error, sub-step reached, model file
    /// state), not just "Failed". Loaded at launch too: the
    /// record survives the relaunch a failure often forces.
    @Published private(set) var lastFailure: FailureRecord?

    /// Build 21: the most recent STOPPED run's record — who or
    /// what asked for the stop, as recorded by the cancellation
    /// flag at request time (InterruptionDiagnostics). Build 20's
    /// run #4 was written up as "Cancelled from the UI" by
    /// elimination and André had not cancelled it; stops are
    /// recorded, not inferred, from this build. Loaded at launch
    /// like the failure record.
    @Published private(set) var lastInterruption: InterruptionRecord?

    let durationChoices = [30, 60, 180]

    private let engine: MusicEngine = MLXACEStepEngine()
    private let downloader = ModelDownloader.shared
    private let gemmaDownloader = GemmaDownloader.shared
    private let songwriter = GemmaSongwriter.shared
    private let cancellation = CancellationFlag()
    private var logger: RunLogger?
    private var ticker: Task<Void, Never>?
    /// Build 5 (fix 1): the in-progress run snapshot recorder.
    private lazy var inProgress = RunInProgressRecorder(documentsDirectory: documentsDirectory)
    /// Build 5 (fix 8): peak footprint per stage for the current run.
    private var stagePeakMB: [String: Double] = [:]
    /// Build 29: the MLX allocator's peak per stage, from the
    /// engine-thread samples riding the progress beats (the max the
    /// allocator reported while each stage was current).
    private var stageMLXPeakMB: [String: Double] = [:]
    /// Build 31: the latest decode curve + window peaks and the
    /// pacing totals, from the engine beats — merged into every
    /// in-progress snapshot write so the persisted record carries
    /// them even if the process dies before the run ends.
    private var latestDecodeCurveMB: [Double]?
    private var latestDecodeWindowPeaksMB: [Double]?
    private var latestThermalPacedSeconds: Double?
    private var latestThermalLevelName: String?
    private var lastRecorderWrite = Date.distantPast
    private var resignObserver: NSObjectProtocol?
    /// Build 14 (fix 2): the return-to-foreground observer — a
    /// parked intent whose start condition became true while the
    /// app was backgrounded is re-evaluated HERE, in the
    /// foreground, never in the background wake itself.
    private var foregroundObserver: NSObjectProtocol?
    /// Build 7 (lifecycle): the background-task assertion held while a
    /// background stop drains the in-flight GPU command buffer.
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    /// True while the launch/standalone integrity scan is running —
    /// the tier picker is disabled in this state too (fix 8).
    var isVerifying: Bool { downloadSnapshot.isValidating }

    // MARK: - Build 11: create intent (Build 17: capability gate removed)

    /// Build 17: the music download's plain-words size for THIS
    /// device's tier (the catalogue's approximate totals: int8
    /// ≈ 8.6 GB, int4 ≈ 7.9 GB) — one label, used by every
    /// surface that names the size, so the words never disagree.
    var musicSizeLabel: String { tier == .int8 ? "about 9 GB" : "about 8 GB" }
    var musicSizeShortLabel: String { tier == .int8 ? "≈ 9 GB" : "≈ 8 GB" }

    /// Why Create cannot start right now (P0.1) — the Create
    /// section renders this next to the button; the button itself
    /// is never replaced or silently greyed. Build 17: no device
    /// case exists (the RAM gate is gone, André's order).
    var createBlock: CreateBlock {
        CreateBlock.derive(
            isCreating: isCreatingSong || isGenerating,
            aceActive: downloadSnapshot.isActive,
            aceValidating: downloadSnapshot.isValidating,
            gemmaActive: gemmaSnapshot.isActive)
    }

    /// Build 17 (freeze review A1): refresh the published
    /// free-space value OFF the main thread, throttled to one
    /// query per 10 s no matter how often callers ask. The query
    /// itself (PreflightWarnings.freeDiskBytes) is a documented-
    /// slow CacheDelete IPC; it must never run inside a view
    /// body or on the snapshot path's caller thread again.
    func refreshFreeSpace() {
        guard Date().timeIntervalSince(lastFreeSpaceRefresh) > 10 else { return }
        lastFreeSpaceRefresh = Date()
        Task.detached(priority: .utility) { [weak self] in
            let value = PreflightWarnings.freeDiskBytes()
            await MainActor.run { self?.freeSpaceBytes = value }
        }
    }

    /// Build 15: the pending intent's ONE presentation —
    /// headline, detail and the complete action set, computed
    /// once from the derived wait (PendingWaitPresentation in
    /// TrustLogic.swift, string-tested on the host). Builds
    /// 12–14 kept the headline and the detail as two separate
    /// computed properties keyed on different slices of the
    /// wait (phase vs action), and the banner rendered its own
    /// subset of the actions — André's 2026-12-08 screenshot
    /// showed the result: one card saying the download "is not
    /// running" and "SongSpike restarted it… starts
    /// automatically" at the same time, with no Resume. Every
    /// surface now renders this single value.
    var pendingPresentation: PendingWaitPresentation? {
        guard let style = pendingCreateStyle else { return nil }
        return PendingWaitPresentation.make(
            styleName: style.name,
            wait: pendingWait,
            createReady: pendingCreateReady,
            writingModelSizeLabel: GemmaBundle.sizeLabel)
    }

    /// A restored/pending intent whose downloads are all ready:
    /// the Create section offers "Make it now".
    var pendingCreateReady: Bool {
        pendingCreateStyle != nil
            && modelsReady && gemmaReady
            && !downloadSnapshot.isActive && !downloadSnapshot.isValidating
            && !gemmaSnapshot.isActive
            && !isGenerating && !isCreatingSong
    }

    private func setPendingCreate(style: SongStyle) {
        pendingStyle = style
        pendingCreateStyle = style
        pendingAutoRestartUsed = false
        PendingCreateStore.save(
            PendingCreateIntent(styleName: style.name, requestedAt: Date()),
            documentsDirectory: documentsDirectory)
        recomputePendingWait()
    }

    private func clearPendingCreate() {
        pendingCreateStyle = nil
        pendingWait = nil
        PendingCreateStore.clear(documentsDirectory: documentsDirectory)
    }

    /// Build 16: was the writing-model download ever BEGUN —
    /// the user started it in Models at some point (a live or
    /// failed run, bytes on disk from a partial attempt), as
    /// opposed to never touched (idle, zero bytes, every file
    /// still waiting). PendingWaitLogic keys the Gemma wait's
    /// action on this: never-begun derives the Models-download
    /// action; begun-but-stalled keeps the Resume semantics.
    private var gemmaDownloadBegun: Bool {
        gemmaSnapshot.status != .idle
            || gemmaSnapshot.bytesDownloaded > 0
            || gemmaSnapshot.fileRows.contains {
                $0.bytesDownloaded > 0 || $0.state != "waiting"
            }
    }

    /// Build 12: derive the pending intent's wait state from the
    /// two downloaders' live snapshots, and RECONCILE it — a wait
    /// whose download is not running is acted on (one restart per
    /// launch, for an in-session intent), never just displayed.
    /// Build 14: the reconciliation is gated — a restored intent
    /// is display-only, so at launch this derives and publishes
    /// the wait but performs no action. Called from both snapshot
    /// handlers, from setPendingCreate, and at the end of launch
    /// restore (display-only there: the restores' own emissions
    /// drive the first derivation).
    private func recomputePendingWait(allowAction: Bool = true) {
        guard pendingCreateStyle != nil else {
            if pendingWait != nil { pendingWait = nil }
            return
        }
        let gemmaFailure: String? = {
            if case .failed(let message) = gemmaSnapshot.status { return message }
            return nil
        }()
        let wait = PendingWaitLogic.derive(
            aceReady: modelsReady,
            aceActive: downloadSnapshot.isActive,
            aceValidating: downloadSnapshot.isValidating,
            aceFraction: downloadSnapshot.overallFraction,
            aceBytesDownloaded: downloadSnapshot.bytesDownloaded,
            aceBytesTotal: downloadSnapshot.bytesTotal,
            aceLiveBytesPerSecond: downloadSnapshot.liveBytesPerSecond,
            gemmaReady: gemmaReady,
            gemmaActive: gemmaSnapshot.isActive,
            gemmaValidating: gemmaSnapshot.status == .validating,
            gemmaFailure: gemmaFailure,
            gemmaFraction: gemmaSnapshot.overallFraction,
            gemmaBytesDownloaded: gemmaSnapshot.bytesDownloaded,
            gemmaBytesTotal: gemmaSnapshot.bytesTotal,
            gemmaLiveBytesPerSecond: gemmaSnapshot.liveBytesPerSecond,
            gemmaBegun: gemmaDownloadBegun,
            autoRestartUsed: pendingAutoRestartUsed,
            setupAcknowledged: setupAcknowledged,
            // Build 14: only a wait the user created in THIS
            // session may derive automation (auto-start on land,
            // one auto-restart). A restored intent derives
            // display-only actions.
            chainArmed: launchGate.userArmed)
        if wait != pendingWait { pendingWait = wait }
        // Build 14: the gate is the second, independent lock —
        // even if a restart action were somehow derived for a
        // restored intent, it cannot execute before the user
        // has acted in this process.
        guard allowAction, launchGate.mayAutoRestart, let wait else { return }
        switch wait.action {
        case .restartGemma:
            // Build 16: reachable only for a download the user
            // began in Models (PendingWaitLogic derives
            // .downloadInModels for a never-begun one) — this
            // resumes THEIR download; it never begins one.
            pendingAutoRestartUsed = true
            gemmaDownloader.start(userInitiated: false)
        case .restartACE:
            pendingAutoRestartUsed = true
            downloadModels()
        case .waitAuto, .awaitUser, .surfaceStalled, .downloadInModels:
            break
        }
    }

    /// Build 15: perform one action of the shared pending-wait
    /// presentation — the single dispatch every surface's
    /// buttons call, so a Resume in the banner and a Resume in
    /// the Create block are the same act by construction.
    func performPendingAction(_ action: PendingWaitAction) {
        switch action {
        case .resume(.gemma):
            resumeGemmaDownload()
        case .resume(.aceStep):
            downloadModels()
        case .makeItNow:
            continuePendingCreate()
        case .downloadInModels:
            // Build 16: navigation only — the user is taken to
            // the Models tab, where the writing model's own
            // Download button starts the download on THEIR tap
            // there. Starting it from here would make Create
            // the initiator, which is exactly what André
            // removed (2026-12-09).
            selectedTab = 0
        case .cancel:
            cancelPendingCreate()
        }
    }

    /// The Create section's Cancel for a waiting intent.
    func cancelPendingCreate() {
        clearPendingCreate()
        createFeedback = nil
    }

    /// The Create section's Continue for a restored intent whose
    /// downloads are ready (P0.6): re-enters the normal flow.
    func continuePendingCreate() {
        guard let style = pendingCreateStyle else { return }
        createSong(style: style)
    }

    /// Build 14 (crash review #1 + #2): the ONLY path by which a
    /// downloader snapshot — or a return to the foreground — may
    /// advance a parked intent into the create chain. The
    /// LaunchGate decides, from facts that do not depend on
    /// snapshot timing: restore finished, the user acted in this
    /// process, and the app is in the foreground right now. A
    /// snapshot that arrives during init (the Build 13 ordering:
    /// the downloaders emit synchronously on handler attachment,
    /// the handler Tasks run after init) fails the first fact; a
    /// restored intent with no user act fails the second; a
    /// completion delivered in a background wake fails the third
    /// and is re-evaluated by the didBecomeActive observer when
    /// the user returns. Failing the gate is not an error — the
    /// handlers still publish the snapshot and derive the wait;
    /// only the advance is withheld.
    private func advancePendingIntentIfPermitted() {
        guard launchGate.mayAdvanceChain(appForeground: appIsActive),
              let style = pendingCreateStyle,
              !isGenerating, !isCreatingSong else { return }
        advanceCreateChain(style: style)
    }

    /// The app's foreground state, read on the main actor (the
    /// view model is @MainActor; the downloaders' `await` form
    /// exists because they read it off-actor).
    private var appIsActive: Bool {
        #if canImport(UIKit)
        return UIApplication.shared.applicationState == .active
        #else
        return true
        #endif
    }

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        sampleMemory()
        // Build 5 (fix 1): log the per-app memory limit at launch —
        // footprint + available IS the jetsam limit iOS enforces.
        let limitMB = liveMemoryMB + availableMemoryMB
        // Build 17 (André's order, 2026-12-12): the Build 11
        // capability gate is GONE — no RAM verdict is computed,
        // nothing is refused, and no RAM message exists anywhere
        // in the app. The music tier is chosen silently by
        // device kind (MusicTierChoice): phones use int4, iPads
        // int8. (The assignment is inside init, so the tier's
        // didSet does not fire; the repair scan below already
        // uses the chosen tier.) The measured limit still goes
        // to launch.json below — Diagnostics data, not a gate.
        let chosenTier = MusicTierChoice.tier(
            isPhone: DeviceInfo.modelIdentifier.hasPrefix("iPhone"))
        if chosenTier != tier { tier = chosenTier }
        refreshModelsReady()
        refreshCreatedSongs()
        refreshFreeSpace()
        // Build 18: surface the last recorded failure (if any)
        // in Diagnostics from the first frame — it persists on
        // disk across the relaunch a failure can force.
        lastFailure = FailureDiagnostics.latest(documentsDirectory: documentsDirectory)
        // Build 21: same for the last stopped run's record.
        lastInterruption = InterruptionDiagnostics.latest(documentsDirectory: documentsDirectory)
        // Build 25: same for the last storage cleanup's record.
        lastCleanup = CleanupDiagnostics.latest(documentsDirectory: documentsDirectory)
        print(String(format: "SongSpike launch: footprint %.0f MB, available %.0f MB, per-app limit ≈ %.0f MB",
                     liveMemoryMB, availableMemoryMB, limitMB))
        // Build 7: the same line persisted to Documents/launch.json —
        // print() goes nowhere on a TestFlight install, and the
        // effective limit under the increased-memory entitlement was
        // the central UNVERIFIED number of the Build 6 crash review.
        Self.writeLaunchBreadcrumb(
            documentsDirectory: documentsDirectory,
            footprintMB: liveMemoryMB, availableMB: availableMemoryMB, limitMB: limitMB)
        // Build 5 (fix 1): a leftover run-inprogress.json means the
        // previous process died mid-run (jetsam or trap — it never got
        // to delete the file). Convert it into a "killed" run row so
        // the crash at least leaves its last stage + footprint behind.
        if let leftover = RunInProgressRecorder.consumeLeftover(documentsDirectory: documentsDirectory) {
            let logger = runLogger()
            let record = RunRecord(
                id: 0, // replaced below via the logger's numbering
                date: leftover.startedAt,
                deviceModel: DeviceInfo.modelIdentifier,
                osVersion: DeviceInfo.osVersion,
                tier: leftover.tier,
                caption: "(killed run — caption not recorded)",
                seed: 7,
                durationSeconds: leftover.durationSeconds,
                coldOrWarm: "cold",
                wallSeconds: leftover.updatedAt.timeIntervalSince(leftover.startedAt),
                // Build 27: the peak-hold field (highest 250 ms
                // sample ever taken) outranks the per-stage peaks
                // when present — it is the number that can convict
                // a sub-second load spike. Build ≤26 leftovers may
                // carry neither, so fall back as before.
                peakMemoryMB: Self.killedRowPeakMB(leftover),
                thermalBefore: leftover.thermalState,
                thermalAfter: leftover.thermalState,
                batteryBeforePercent: nil,
                batteryAfterPercent: nil,
                outcome: "killed",
                outputFileName: nil,
                notes: "Process died mid-run (leftover run-inprogress.json). "
                    + "Last stage \(leftover.stage), footprint \(Int(leftover.footprintMB.rounded())) MB, "
                    + "limit ≈ \(Int(leftover.memoryLimitMB.rounded())) MB, app state \(leftover.appState). "
                    // Build 29: the kernel's exact peak from the
                    // snapshot's last write, when the dead process
                    // recorded one (Build 29+ snapshots) — the
                    // number that decides per-process-limit vs
                    // system-pressure when the JetsamEvent is not
                    // available.
                    + (leftover.kernelPeakMB.map {
                        "Kernel peak \(Int($0.rounded())) MB at last write. "
                      } ?? "")
                    // Build 31: the decode curve's verdict, when
                    // the dead run reached decode — the fatal
                    // window's peak and the curve's last samples
                    // are the transient evidence (or its absence).
                    + (leftover.decodePeakMB.map { peak in
                        let windows = (leftover.decodeWindowPeaksMB ?? [])
                            .map { "\(Int($0.rounded()))" }.joined(separator: "/")
                        let tail = (leftover.decodeCurveMB ?? []).suffix(12)
                            .map { "\(Int($0.rounded()))" }.joined(separator: ",")
                        return "Decode curve peak \(Int(peak.rounded())) MB"
                            + (windows.isEmpty ? "" : ", window peaks \(windows) MB")
                            + (tail.isEmpty ? "" : ", last samples [\(tail)] MB") + ". "
                      } ?? "")
                    + (leftover.thermalTimeline.map {
                        "Thermal: \($0). "
                      } ?? "")
                    + "mlx-swift \(EngineVersions.mlxSwift).",
                lastStage: leftover.stage,
                stagePeakMB: leftover.stagePeakMB,
                kernelPeakMB: leftover.kernelPeakMB,
                decodePeakMB: leftover.decodePeakMB,
                decodeWindowPeaksMB: leftover.decodeWindowPeaksMB,
                decodeCurveMB: leftover.decodeCurveMB,
                thermalPacedSeconds: leftover.thermalPacedSeconds,
                thermalTimeline: leftover.thermalTimeline
            )
            Task {
                var numbered = record
                numbered.id = await logger.nextRunNumber
                try? await logger.append(numbered)
                // Build 7: surface the killed row IN THE UI at
                // launch, prominently — stage reached + when + the
                // footprint/limit at death (review F-H2). Build 5/6
                // wrote the row to disk only, where file sharing
                // being off made it unreachable.
                self.killedRunNotes = numbered.notes
                self.lastMeasurementRow = RunLogger.measurementRow(numbered)
            }
        }
        // Build 10: surface a previous process death during a
        // download (either downloader), captured at their init
        // from persisted state — the download-phase counterpart of
        // the killed-run row above.
        let downloadDeathNotes = [
            downloader.previousInterruptionNote,
            gemmaDownloader.previousInterruptionNote,
        ].compactMap { $0 }
        if !downloadDeathNotes.isEmpty {
            interruptedDownloadNotes = downloadDeathNotes.joined(separator: "\n")
        }
        // Build 7 (lifecycle, review fix 5): stop on ENTERING THE
        // BACKGROUND, not on resign-active. Build 5/6 stopped on
        // willResignActive, which also fires for Control Center /
        // Notification Center / a Stage Manager focus change —
        // throwing away healthy runs — while a true backgrounding
        // raced the in-flight GPU command buffer. Now: on
        // didEnterBackground, hold a background-task assertion so
        // the engine can drain to its next checkpoint, then flag the
        // checkpoint so the run stops cleanly instead of dying on a
        // background GPU error. (Screen lock still stops the run:
        // lock → didEnterBackground.)
        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isGenerating else { return }
                self.beginBackgroundDrain()
                self.cancellation.requestBackgroundStop()
            }
        }
        // Build 14 (fix 2): on returning to the foreground,
        // re-derive the parked intent's wait and re-run the
        // gated advance — this is where a start condition that
        // became true in a background wake (downloads completed
        // while the app was suspended) takes effect, in the
        // foreground, for an intent the user armed this session.
        // An unarmed (restored) intent only refreshes its
        // display here; the gate withholds the advance.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshFreeSpace()
                self.recomputePendingWait()
                self.advancePendingIntentIfPermitted()
            }
        }
        wireDownloader()
        wireGemmaDownloader()
        // Build 14 (crash review, Codex #4): restore ownership is
        // the APP DELEGATE's alone — it restores both downloaders
        // in didFinishLaunching (which precedes this init) and on
        // background-URL-session wakes, where no view model may
        // exist. Builds ≤ 13 restored AGAIN here, doubling the
        // session attachment, task enumeration and snapshot
        // emissions in the launch window. The view model loses
        // nothing: attaching `onSnapshot` above emits each
        // downloader's current snapshot synchronously, so the
        // restored state arrives through the handlers exactly as
        // before — display-only, per the launch gate.
        // Build 4: validate what earlier builds called complete —
        // a corrupt file (André's turbo model) is repaired here,
        // before it can poison a generation.
        downloader.repairScan(tier: tier)
        // Build 11 (P0.6): restore a persisted create intent.
        // Build 14: the intent restores as DISPLAY ONLY — the
        // snapshot handlers cannot resume the chain from it
        // (the launch gate requires a user act in this process),
        // so it surfaces as a named wait, and as "Make it now"
        // when its downloads are ready. Build 11's comment here
        // promised exactly this; its `launchRestoreDone` guard
        // could not keep the promise (crash review #1).
        if let intent = PendingCreateStore.load(documentsDirectory: documentsDirectory),
           let style = SongStyle.all.first(where: { $0.name == intent.styleName }) {
            pendingStyle = style
            pendingCreateStyle = style
        }
        // Build 12 (P1 honesty): a fresh install sees the setup
        // statement before anything downloads. Anyone with models
        // on disk (or a past acknowledgement) never sees it.
        needsSetupIntro = !setupAcknowledged
        // Build 12: the restored intent's wait state is derived
        // for display now; the restores' snapshot emissions (they
        // arrive after this init) re-derive it through the
        // handlers — display-only, per the launch gate: a dead
        // wait no longer restarts its download from here.
        recomputePendingWait(allowAction: false)
        // Build 14: the restore pass ends HERE. Finishing it does
        // not arm anything — the gate still requires a user act
        // and the foreground before any snapshot may advance the
        // restored intent (LaunchGate).
        launchGate.finishRestore()
        // Build 25: the launch storage pass — reclaim folders
        // this device's catalogue no longer names (the old
        // bf16 turbo on a phone, the retired Gemma folders),
        // then measure what Models actually holds. Off the main
        // thread, after the restore pass; a live download run's
        // folders are protected (see runModelCleanup).
        runModelCleanup()
    }

    // MARK: - Storage cleanup (Build 25)

    /// One orphan-cleanup pass + storage re-measure, off the
    /// main thread. Runs at launch and after any download
    /// completes. The protection set is the folders a LIVE
    /// download run may be writing into — never a persisted
    /// plan's, whose stale entries are the cleanup's targets.
    /// A pass that removes something persists its record
    /// (CleanupDiagnostics) and republishes the Models picture;
    /// an empty pass only republishes the picture.
    private func runModelCleanup() {
        let tier = tier
        let documents = documentsDirectory
        var protected = downloader.activeRunFolderNames()
        if gemmaDownloader.isRunActive() {
            protected.insert(GemmaBundle.current.folderName)
        }
        Task.detached(priority: .utility) { [weak self] in
            let record = ModelCleanup.performCleanup(
                tier: tier, protected: protected)
            if let record {
                CleanupDiagnostics.record(record, documentsDirectory: documents)
            }
            let summary = ModelStorageSummary.measure(tier: tier)
            await MainActor.run {
                guard let self else { return }
                if let record {
                    self.lastCleanup = record
                    self.refreshFreeSpace()
                }
                self.modelStorage = summary
            }
        }
    }

    /// Re-measure the Models storage picture (the Models tab
    /// calls this on appearance; download completions get it
    /// via runModelCleanup).
    func refreshModelStorage() {
        let tier = tier
        Task.detached(priority: .utility) { [weak self] in
            let summary = ModelStorageSummary.measure(tier: tier)
            await MainActor.run {
                self?.modelStorage = summary
            }
        }
    }

    private func wireDownloader() {
        downloader.onSnapshot = { [weak self] snapshot in
            Task { @MainActor in
                guard let self else { return }
                // Build 10 (synthesis fix 5): publish only on
                // CHANGE (the snapshot is Equatable) and derive
                // readiness from the snapshot itself — Build 9
                // re-assigned + re-ran filesystem readiness checks
                // (fileExists per repo) on the main thread for
                // every progress tick. The disk check still runs
                // at launch and on tier change, and readiness drops
                // the moment a snapshot stops reporting complete
                // for the selected tier.
                if snapshot != self.downloadSnapshot {
                    self.downloadSnapshot = snapshot
                    if snapshot.tierRawValue == self.tier.rawValue {
                        // The snapshot's .complete is derived from
                        // the same per-file state the markers mirror
                        // (all files completed, none pending), so it
                        // tracks scan invalidations too.
                        self.modelsReady = snapshot.status == .complete
                    }
                }
                if snapshot.status == .complete {
                    self.corruptFileName = nil
                    // Build 11 (P0.6): a pending create intent
                    // resumes the chain the moment the music
                    // models land — the promise the Create tap
                    // made, kept across relaunches.
                    // Build 14 (crash review #1): that resume now
                    // goes through the launch gate. A snapshot
                    // delivered during launch restore, or for an
                    // intent restored from a previous session, or
                    // in a background wake, publishes and derives
                    // the wait but starts NOTHING — the advance
                    // happens only for an intent the user created
                    // in this process, in the foreground. (Builds
                    // ≤ 13 called createSong directly here, gated
                    // by the launchRestoreDone boolean the review
                    // proved always-true at first delivery.)
                    self.advancePendingIntentIfPermitted()
                }
                // Build 12: keep the intent's wait state (and its
                // reconciliation) in step with this downloader.
                self.refreshSetupIntro()
                self.recomputePendingWait()
                // Build 17: free space moves while downloads
                // land — keep the published value fresh (the
                // refresh itself is throttled + off-main).
                self.refreshFreeSpace()
            }
        }
        downloader.onFinished = { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                if case .failure(let error) = result {
                    self.errorMessage = "\(error)"
                }
                self.refreshModelsReady()
                // Build 25: a finished download is the other
                // moment the on-disk set can have drifted from
                // the catalogue — re-run the storage pass.
                self.runModelCleanup()
            }
        }
    }

    /// Build 9: Gemma download wiring. The snapshot drives the
    /// progress UI under the Create button; when a Create tap is
    /// waiting on this download, its completion starts the chain
    /// automatically and its failure surfaces the reason.
    /// Build 11 (P0.6): the wait is the PERSISTED intent now, and
    /// failures land in the Create section's own feedback line —
    /// not the general error (which rendered where the user who
    /// just tapped a style would never look).
    private func wireGemmaDownloader() {
        gemmaDownloader.onSnapshot = { [weak self] snapshot in
            Task { @MainActor in
                guard let self else { return }
                // Build 10 (synthesis fix 5): change-only publish.
                if snapshot != self.gemmaSnapshot {
                    self.gemmaSnapshot = snapshot
                    self.gemmaReady = GemmaBundle.isDownloaded
                }
                // Build 12: the wait state derives from EVERY
                // Gemma snapshot — including the .idle a relaunch
                // produces after a previous process's failure
                // (Build 11 only handled the terminal cases below,
                // so that .idle stranded the intent forever).
                self.refreshSetupIntro()
                self.recomputePendingWait()
                self.refreshFreeSpace()
                // Build 14 (crash review #1): the terminal cases
                // split by what they DO. A completion may advance
                // the chain — through the launch gate only, so a
                // restored intent or a background-wake completion
                // starts nothing. A failure starts no work either
                // way; it clears the intent and explains, exactly
                // as Build 12 did (a .failed status is an
                // in-process event — a previous process's failure
                // arrives as .idle, whose derived wait surfaces
                // above, so no launch path is hidden here).
                switch snapshot.status {
                case .complete:
                    // Build 25: the writing model's download
                    // completing is a download completion too —
                    // re-run the storage pass (idempotent; an
                    // empty pass only re-measures).
                    self.runModelCleanup()
                    self.advancePendingIntentIfPermitted()
                case .failed(let message):
                    if self.pendingCreateStyle != nil {
                        self.clearPendingCreate()
                        self.createFeedback = message
                    }
                case .insufficientSpace(let needed, let available):
                    if self.pendingCreateStyle != nil {
                        self.clearPendingCreate()
                        self.createFeedback = "Not enough free space for the writing model — "
                            + "it needs \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) more, "
                            + "but only \(ByteCountFormatter.string(fromByteCount: available, countStyle: .file)) is free."
                    }
                default:
                    break
                }
            }
        }
    }

    // MARK: - Paths

    private var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private var outputsDirectory: URL {
        let directory = documentsDirectory.appendingPathComponent("Outputs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func runLogger() -> RunLogger {
        if let logger { return logger }
        let created = RunLogger(documentsDirectory: documentsDirectory)
        logger = created
        return created
    }

    // MARK: - Download

    private func refreshModelsReady() {
        modelsReady = ModelBundles.isTierReady(tier)
    }

    func downloadModels() {
        // Build 17: no capability guard — the RAM gate is gone
        // (André's order); any device may download and try.
        // Build 12 (P1 honesty): the bundle download starts only
        // from the setup statement's own button until that has
        // been acknowledged — no path around it.
        guard !needsSetupIntro else {
            errorMessage = "See \u{201C}Before the first song\u{201D} at the top — "
                + "the download starts from there, once you've seen what it involves."
            return
        }
        errorMessage = nil
        downloader.start(tier: tier)
    }

    /// Build 12 (P1 honesty): the setup statement's one button —
    /// records the acknowledgement, then starts the bundle
    /// download the statement described.
    func acknowledgeSetupAndDownload() {
        UserDefaults.standard.set(true, forKey: Self.setupAcknowledgedKey)
        needsSetupIntro = false
        downloadModels()
    }

    /// Build 12: keep the intro's visibility current — it exists
    /// only while the setup is genuinely unacknowledged (the
    /// computed check also turns true-positive once models land).
    private func refreshSetupIntro() {
        let show = !setupAcknowledged
        if show != needsSetupIntro { needsSetupIntro = show }
    }

    /// Build 12: the models section's resume for a stopped
    /// writing-model download (the Gemma state now has its own
    /// visible line there — see ContentView).
    /// Build 17 (freeze review, Claude F6): the resume now goes
    /// through the SAME setup-acknowledgement guard as
    /// downloadGemma() — Builds ≤ 16 let this sibling path start
    /// the download with no guard at all.
    func resumeGemmaDownload() {
        guard !needsSetupIntro else {
            errorMessage = "See \u{201C}Before the first song\u{201D} at the top — "
                + "the downloads start from there, once you've seen what setup involves."
            return
        }
        errorMessage = nil
        gemmaDownloader.start()
    }

    /// Build 16: the Models tab's writing-model Download button
    /// — the ONLY first start of the Gemma download. André's
    /// order (2026-12-09): the writing model is a setup download
    /// that lives in Models; Builds ≤ 15 started it as a side
    /// effect of the first Create tap, which "doesn't make
    /// sense". The setup acknowledgement precedes it — the
    /// honesty section describes BOTH downloads as setup, and
    /// its acknowledgement unlocks both. (Build 17: the
    /// capability verdict that also preceded it is gone with
    /// the RAM gate.)
    func downloadGemma() {
        guard !needsSetupIntro else {
            errorMessage = "See \u{201C}Before the first song\u{201D} at the top — "
                + "the downloads start from there, once you've seen what setup involves."
            return
        }
        errorMessage = nil
        gemmaDownloader.start()
    }

    /// Re-downloads just the file the integrity checks named as
    /// corrupt (Build 4), through the downloader's normal
    /// storage-gated flow.
    func repairCorruptFile() {
        guard let name = corruptFileName else { return }
        corruptFileName = nil
        errorMessage = nil
        downloader.repairFile(tier: tier, fileName: name)
    }

    /// Cheap pre-generation integrity check (Build 4): structurally
    /// validate every safetensors on disk for the tier and return
    /// the first corrupt file's name. Reads only file headers, so it
    /// costs milliseconds — and it catches exactly the failure that
    /// reached the engine on André's device ("Invalid json header
    /// length") before the engine ever sees the file.
    private static func firstCorruptSafetensors(tier: PlannerTier) -> String? {
        for repo in ModelBundles.repos(for: tier) {
            let directory = ModelBundles.repoDirectory(repo)
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil) else { continue }
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where url.lastPathComponent.hasSuffix(".safetensors") {
                if !ModelIntegrity.validateSafetensorsHeader(at: url) {
                    return url.lastPathComponent
                }
            }
        }
        return nil
    }

    // MARK: - Generation

    func generate() {
        guard !isGenerating else { return }
        // Build 14 (crash review #2): the manual path obeys the
        // same foreground-only rule as the create chain — a GPU
        // run never starts while the app is backgrounded.
        #if canImport(UIKit)
        guard appIsActive else {
            errorMessage = "Songs are made with SongSpike open — "
                + "generation does not start in the background."
            return
        }
        #endif
        // Build 7 (review fix 6): never start a load while the
        // downloader is active or a validation/repair scan is running
        // — a scan can delete/replace the very files being loaded
        // (the Build 6 repair-scan race, F-M2). The button is also
        // disabled in these states; this guard is the backstop.
        guard !downloadSnapshot.isActive, !downloadSnapshot.isValidating else {
            errorMessage = "Wait for the model download / verification to finish before generating."
            return
        }
        // Build 10 (synthesis fix F19): the same gate for the
        // Gemma side — generation must not start while the writing
        // model is downloading or being hash-verified (its files
        // can be deleted/replaced by a failed validation).
        guard !gemmaSnapshot.isActive else {
            errorMessage = "Wait for the writing-model download / verification to finish before generating."
            return
        }
        // Build 24: recheck readiness against the disk right
        // before the guard — the published flag is snapshot-fed
        // and a stale one must never start a run (the Build 23
        // stale-plan death: the flag read true over a catalogue
        // repo that had never been downloaded).
        refreshModelsReady()
        guard modelsReady else {
            // Build 28 (iPad alignment): no tier name in the
            // user-facing sentence — the same state read
            // "int8 tier" on iPad and "int4 tier" on iPhone.
            errorMessage = "The music models are not downloaded yet."
            return
        }
        // Build 4 pre-flight: a corrupt model file gets a clear
        // message and a one-file Repair here, not a cryptic engine
        // error after the load starts.
        if let corrupt = Self.firstCorruptSafetensors(tier: tier) {
            corruptFileName = corrupt
            errorMessage = "A model file looks corrupted: \(corrupt). "
                + "Tap Repair to re-download just that file."
            return
        }
        let started = Date()
        let limitAtStartMB = beginRunSetup(stage: "Starting", started: started)
        runEnginePhase(
            caption: caption, lyrics: lyrics, extraNotes: "",
            started: started, limitAtStartMB: limitAtStartMB)
    }

    /// Shared run setup for the manual Generate path: state reset,
    /// idle timer, in-progress snapshot, ticker. The Gemma chain
    /// does the same setup itself (its first stage is the writing).
    @discardableResult
    private func beginRunSetup(stage: String, started: Date) -> Double {
        isGenerating = true
        errorMessage = nil
        lastOutputURL = nil
        lastMetadataSummary = nil
        stageLabel = stage
        stageFraction = nil
        elapsedSeconds = 0
        peakMemoryMB = 0
        stagePeakMB = [:]
        stageMLXPeakMB = [:]
        latestDecodeCurveMB = nil
        latestDecodeWindowPeaksMB = nil
        latestThermalPacedSeconds = nil
        latestThermalLevelName = nil
        cancellation.reset()
        // Build 5 (fix 2): keep the screen awake for the whole run —
        // an auto-lock mid-generation was one of the crash paths.
        UIApplication.shared.isIdleTimerDisabled = true
        // Build 5 (fix 1): start the in-progress snapshot; it is
        // updated per second + on stage changes and deleted when the
        // run ends in-process. A leftover at next launch = killed.
        // Build 7: the snapshot's begin values ARE the pre-generation
        // memory breadcrumb (footprint + available + limit, persisted
        // in Documents) — and the limit is also kept for the run row.
        sampleMemory()
        inProgress.begin(tier: tier.rawValue, durationSeconds: durationSeconds, stage: stage)
        startTicker(started: started)
        return liveMemoryMB + availableMemoryMB
    }

    /// The engine phase of a run: builds the request, runs the
    /// engine on a task, logs the run row and tears the run state
    /// down. Used by the manual path (via `generate()`) and by the
    /// Gemma chain (after the writing step has unloaded Gemma).
    /// Assumes the setup (ticker, idle timer, in-progress snapshot)
    /// has already happened under the same `started` clock.
    private func runEnginePhase(
        caption: String, lyrics: String, extraNotes: String,
        started: Date, limitAtStartMB: Double
    ) {
        let request = GenerationRequest(
            caption: caption,
            lyrics: lyrics,
            durationSeconds: durationSeconds,
            // Build 12 (P1 variety pack): a fresh seed per song —
            // Builds ≤ 11 defaulted to 7 for every generation, so
            // "Another" could sound like the same song (review
            // A7). The run record below logs request.seed, so
            // the draw stays traceable.
            seed: SongSeed.next()
        )
        let tier = tier
        // Build 5 (fix 8): honest labelling — the pipeline is rebuilt
        // (and now fully released) on EVERY run, so no run is "warm".
        let coldOrWarm = "cold"
        let thermalBefore = ProcessInfo.processInfo.thermalState
        let batteryBefore = Self.batteryPercent()
        let outputURL = outputsDirectory.appendingPathComponent(
            "song-\(Self.fileTimestamp(started))-\(tier.rawValue)-\(durationSeconds)s.wav"
        )

        Task {
            var outcome = "completed"
            var notes = ""
            var output: GenerationOutput?
            do {
                output = try await engine.generate(
                    request,
                    bundlesDirectory: ModelBundles.modelsDirectory,
                    tier: tier,
                    outputURL: outputURL,
                    cancellation: cancellation,
                    progress: { [weak self] beat in
                        Task { @MainActor in
                            guard let self else { return }
                            // Fix 1: a stage change is written to
                            // the in-progress snapshot immediately.
                            if beat.stage != self.stageLabel {
                                // Build 29: sample FRESH at the
                                // boundary, before the stage flips —
                                // the closing stage gets a final
                                // sample taken at its end, not the
                                // ticker's last tick (the stage-
                                // attribution lag both reviewers
                                // flagged), and the write below
                                // carries it. sampleMemory attributes
                                // the sample to the still-current
                                // (closing) stage, as it should.
                                self.sampleMemory()
                                self.inProgress.update(
                                    stage: beat.stage,
                                    footprintMB: self.liveMemoryMB,
                                    availableMB: self.availableMemoryMB,
                                    stagePeaks: self.stagePeakMB)
                            }
                            self.stageLabel = beat.stage
                            self.stageFraction = beat.fraction
                            // Build 29: the beat's MLX allocator
                            // sample belongs to the stage that just
                            // became current (the adapter reads it
                            // on the engine thread as the engine
                            // crosses into the stage).
                            if let mlxPeak = beat.mlxPeakMB {
                                self.stageMLXPeakMB[beat.stage] = max(
                                    self.stageMLXPeakMB[beat.stage] ?? 0, mlxPeak)
                            }
                            // Build 31: pacing totals + the decode
                            // curve ride the beats — keep the
                            // latest, and on a DECODE beat write
                            // the snapshot NOW (each decode beat is
                            // a window boundary; the persisted
                            // curve must include the window that
                            // just closed, not wait for the 1 Hz
                            // ticker).
                            if let paced = beat.thermalPacedSeconds {
                                self.latestThermalPacedSeconds = paced
                            }
                            if let level = beat.thermalLevelName {
                                self.latestThermalLevelName = level
                            }
                            if let curve = beat.decodeCurveMB {
                                self.latestDecodeCurveMB = curve
                            }
                            if let windows = beat.decodeWindowPeaksMB {
                                self.latestDecodeWindowPeaksMB = windows
                            }
                            if beat.stage == "decode" || beat.stage == "vae-done" {
                                self.sampleMemory()
                                self.inProgress.update(
                                    stage: beat.stage,
                                    footprintMB: self.liveMemoryMB,
                                    availableMB: self.availableMemoryMB,
                                    stagePeaks: self.stagePeakMB,
                                    decodeThermal: self.decodeThermalState())
                            }
                            // Build 11 (P0.2): no island popup for
                            // the create chain — foreground-only
                            // contract (see runGemmaChain). The
                            // in-app stage readouts above remain
                            // the chain's detailed feedback.
                        }
                    }
                )
            } catch is CancellationError {
                // Build 21: the stop's source is RECORDED data
                // (the flag captured it when the stop was
                // requested), never the Build ≤ 20 elimination
                // that called every non-background stop
                // "Cancelled from the UI" — the label André's
                // Build 20 run #4 carried although he had not
                // cancelled it. Outcome, note and the persisted
                // interruption record all derive from the one
                // recorded source via RunStopLabelling.
                let stopSource = cancellation.recordedStopSource
                outcome = RunStopLabelling.outcome(for: stopSource)
                notes = RunStopLabelling.measurementNote(for: stopSource)
                self.recordInterruption(stage: "performing")
                // Build 11 (P0.2): a background stop is explained
                // where the user will see it — Build 10 recorded
                // the reason only in the run row's notes and left
                // the UI on a bare "Cancelled".
                if stopSource == .backgroundStop {
                    let stoppedMessage = "Stopped because you left the app. "
                        + "Keep SongSpike open while a song is made — tap a style to start again."
                    if self.isCreatingSong {
                        self.createFeedback = stoppedMessage
                    } else {
                        self.errorMessage = stoppedMessage
                    }
                }
            } catch {
                outcome = "failed"
                notes = "\(error)"
                errorMessage = "\(error)"
                // Build 18: the performing stage records a
                // FailureRecord too (the writing stage's record
                // was the reported gap; this keeps Diagnostics
                // honest for whichever stage failed last). The
                // bundle file inventory lives in the download
                // plan, not a pinned catalogue, so the record
                // carries no per-file inventory for this stage.
                let nsError = error as NSError
                FailureDiagnostics.record(
                    FailureRecord(
                        date: ISO8601DateFormatter().string(from: Date()),
                        stage: "performing",
                        substep: self.stageLabel,
                        errorType: String(reflecting: type(of: error)),
                        errorDomain: nsError.domain,
                        errorCode: nsError.code,
                        errorDescription: "\(error)",
                        localizedDescription: error.localizedDescription,
                        modelRepoID: ModelBundles.repos(for: tier).map(\.repoID).joined(separator: ", "),
                        modelDisplayName: "ACE-Step (\(tier.rawValue) tier)",
                        modelFolder: ModelBundles.modelsDirectory.lastPathComponent,
                        downloadMarkerPresent: nil,
                        files: [],
                        mlxError: nil,
                        rawOutputFile: nil,
                        peakMemoryMB: self.peakMemoryMB,
                        availableMemoryMB: self.availableMemoryMB,
                        deviceModel: DeviceInfo.modelIdentifier,
                        osVersion: DeviceInfo.osVersion,
                        appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"),
                    documentsDirectory: self.documentsDirectory)
                self.lastFailure = FailureDiagnostics.latest(documentsDirectory: self.documentsDirectory)
                // Build 4 safety net: a load failure that names the
                // safetensors layer gets translated into the
                // corrupted-file message + Repair, with the corrupt
                // file identified by the same header check the
                // pre-flight uses.
                if "\(error)".lowercased().contains("safetensors"),
                   let corrupt = Self.firstCorruptSafetensors(tier: tier) {
                    corruptFileName = corrupt
                    errorMessage = "A model file looks corrupted: \(corrupt). "
                        + "Tap Repair to re-download just that file."
                }
                // Build 11 (P0.1): a create chain's engine failure
                // also lands in the Create section's feedback line.
                if self.isCreatingSong {
                    self.createFeedback = self.errorMessage
                }
            }

            ticker?.cancel()
            sampleMemory()
            // Build 5: the run ended in-process — remove the
            // in-progress snapshot and restore the idle timer.
            inProgress.finish()
            self.endBackgroundDrain()
            UIApplication.shared.isIdleTimerDisabled = false
            // Build 7: every run row names the effective per-app
            // limit measured at its start and the pinned engine
            // version (unless the row already carries richer notes).
            let limitNote = "Per-app limit ≈ \(Int(limitAtStartMB.rounded())) MB at run start; mlx-swift \(EngineVersions.mlxSwift)."
            // Build 31: the thermal + decode evidence lines — in
            // the notes so André's diagnostics paste carries them,
            // and in the record's own fields below for the sheet.
            // The thermal line appears only when the run paced or
            // peaked at serious+ (ThermalPacer.notesSummary's
            // rule, mirrored here from the output's fields); the
            // decode line whenever decode ran.
            var build31Notes: [String] = []
            if let output, let timeline = output.thermalTimeline,
               (output.thermalPacedSeconds ?? 0) > 0
                || timeline.contains("serious") || timeline.contains("critical") {
                build31Notes.append("Thermal timeline: \(timeline).")
            }
            if let output, let windows = output.decodeWindowPeaksMB, !windows.isEmpty {
                let peak = output.decodeCurveMB?.max()
                build31Notes.append(
                    "Decode: \(windows.count) windows, peaks "
                    + windows.map { "\(Int($0.rounded()))" }.joined(separator: "/")
                    + " MB" + (peak.map { ", curve peak \(Int($0.rounded())) MB" } ?? "") + ".")
            }
            notes = ([extraNotes, notes, limitNote] + build31Notes)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let wall = Date().timeIntervalSince(started)
            elapsedSeconds = wall
            let lastStage = stageLabel
            stageLabel = outcome == "completed" ? "Done" : outcome.capitalized

            if let output {
                lastOutputURL = output.wavURL
                lastMetadataSummary = output.metadataSummary
                // Build 10: a Gemma-created song gets a title
                // sidecar so the My Songs list can name it; the
                // list refreshes either way.
                if let title = self.creatingTitle {
                    Self.writeSongSidecar(title: title, style: self.pendingStyle.name, wavURL: output.wavURL)
                }
                self.refreshCreatedSongs()
            }

            // Log every run — completed, failed or cancelled.
            let logger = runLogger()
            let record = RunRecord(
                id: await logger.nextRunNumber,
                date: started,
                deviceModel: DeviceInfo.modelIdentifier,
                osVersion: DeviceInfo.osVersion,
                tier: tier.rawValue,
                caption: request.caption,
                seed: request.seed,
                durationSeconds: request.durationSeconds,
                coldOrWarm: coldOrWarm,
                wallSeconds: wall,
                peakMemoryMB: peakMemoryMB,
                thermalBefore: DeviceInfo.thermalStateName(thermalBefore),
                thermalAfter: DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState),
                batteryBeforePercent: batteryBefore,
                batteryAfterPercent: Self.batteryPercent(),
                outcome: outcome,
                outputFileName: output?.wavURL.lastPathComponent,
                notes: notes,
                lastStage: lastStage,
                stagePeakMB: stagePeakMB,
                // Build 29: the kernel's exact peak at run end
                // (the sampler's peakMemoryMB above stays the
                // 250 ms number every historical row carries) and
                // the MLX allocator's worst stage sample.
                kernelPeakMB: MemorySampler.kernelPeakFootprintBytes().map(MemorySampler.megabytes),
                mlxPeakMB: stageMLXPeakMB.values.max(),
                // Build 31: decode peaks + curve and the thermal
                // pacing record, straight from the engine output.
                decodePeakMB: output?.decodeCurveMB?.max(),
                decodeWindowPeaksMB: output?.decodeWindowPeaksMB,
                decodeCurveMB: output?.decodeCurveMB,
                thermalPacedSeconds: output?.thermalPacedSeconds,
                thermalTimeline: output?.thermalTimeline
            )
            do {
                try await logger.append(record)
                lastMeasurementRow = RunLogger.measurementRow(record)
            } catch {
                errorMessage = "Run finished but logging failed: \(error)"
            }

            isGenerating = false
            isCreatingSong = false
        }
    }

    // MARK: - Gemma one-button creation (Build 9)

    /// One tap on a style: Gemma writes a brand-new song in that
    /// style → Gemma unloads → ACE-Step performs it — or, when a
    /// download is still missing, the tap parks a persisted
    /// intent that waits for it (Build 16: a missing writing
    /// model is waited for, never downloaded from here). The
    /// style is the ONLY choice (Build 10); everything else
    /// stays automatic — per-tap variation rotates mood/theme
    /// inside the style.
    /// The user's own entry point: the style sheet's tap and the
    /// parked intent's "Make it now" (via continuePendingCreate)
    /// are the ONLY callers. Build 14 (crash review #1): a tap
    /// here is what ARMS the launch gate for this process — the
    /// snapshot handlers may then (and only then) advance the
    /// intent this tap parks, when its downloads land, in the
    /// foreground. Handlers never call this function; they call
    /// advancePendingIntentIfPermitted, which consults the gate
    /// and, when permitted, advanceCreateChain below.
    func createSong(style: SongStyle) {
        launchGate.armByUser()
        advanceCreateChain(style: style)
    }

    /// The create chain's branching, shared by the user's tap
    /// (via createSong) and by a permitted snapshot/foreground
    /// advance (via advancePendingIntentIfPermitted): wait on the
    /// downloads (persisted intent) or — everything ready — start
    /// the chain through the foreground choke point. Build 16:
    /// "wait" is all it can do about a missing writing model —
    /// this function no longer starts the Gemma download (the
    /// Models tab's Download button is its only start).
    private func advanceCreateChain(style: SongStyle) {
        pendingStyle = style
        // Build 11 (P0.1): EVERY outcome of a Create tap is visible
        // in the Create section. Build 10's first guard returned
        // silently and the rest wrote to an error section at the
        // bottom of the Form — a working picker felt broken. The
        // messages below are the whole contract: what is
        // happening, and what happens next.
        guard !isGenerating, !isCreatingSong else {
            createFeedback = "A song is already being made — it finishes here first."
            return
        }
        // Build 17: no capability check — the RAM gate is gone.
        // Build 12 (P1 honesty): until the setup statement has
        // been acknowledged, a Create tap points at it instead of
        // starting — or queueing an intent behind — a multi-GB
        // download the user hasn't seen the size of.
        if needsSetupIntro {
            createFeedback = "First, \u{201C}Before the first song\u{201D} at the top: "
                + "SongSpike downloads its music models (\(musicSizeLabel)) before the first song. "
                + "Nothing downloads until you tap the button there."
            return
        }
        if downloadSnapshot.isActive || downloadSnapshot.isValidating {
            // The music models are on their way: keep the promise
            // (persisted intent) and say so — the ACE snapshot
            // handler resumes the chain when they land.
            setPendingCreate(style: style)
            createFeedback = downloadSnapshot.isValidating && !downloadSnapshot.isActive
                ? "The music models are being verified — your \(style.name) song starts automatically when they're ready."
                : "The music models are still downloading — your \(style.name) song starts automatically when they're ready."
            return
        }
        // Build 10 (synthesis fix F19): while the writing model is
        // itself downloading or being verified, don't start (and
        // don't restart its download) — the chain continues on its
        // own when the download completes if a tap is waiting.
        if gemmaSnapshot.isActive {
            if GemmaBundle.isDownloaded {
                createFeedback = "The writing model is being verified — one moment."
            } else {
                setPendingCreate(style: style)
                createFeedback = "The writing model is still downloading — "
                    + "your \(style.name) song starts automatically when it lands."
            }
            return
        }
        // Build 24: same disk-truth recheck as generate() — the
        // create chain (createSong's branching, shared with the
        // permitted pending-intent advance) never trusts the
        // published flag alone at the moment a run would start.
        refreshModelsReady()
        guard modelsReady else {
            // The music models come first; their download has its
            // own progress UI in the bundles section. Build 11: the
            // intent is persisted, so the song starts on its own
            // when they land (Build 10 asked for a second tap).
            setPendingCreate(style: style)
            downloadModels()
            createFeedback = "Downloading the music models first — "
                + "your \(style.name) song starts automatically when they're ready."
            return
        }
        if let corrupt = Self.firstCorruptSafetensors(tier: tier) {
            corruptFileName = corrupt
            createFeedback = "A model file looks corrupted: \(corrupt). "
                + "Tap Repair in the Model bundles section to re-download just that file."
            return
        }
        guard GemmaBundle.isDownloaded else {
            // Build 16: the writing model is missing and Create
            // does NOT start its download — André's order
            // (2026-12-09): it downloads from the Models tab, as
            // part of setup. The intent is parked (persisted);
            // its derived wait names the missing model and
            // offers "Download in Models", and the feedback says
            // the same here. When the model lands (downloaded
            // deliberately in Models), the gated advance picks
            // the intent up exactly as for any other wait.
            // Builds ≤ 15 called gemmaDownloader.start() here —
            // the first-Create-tap surprise download André
            // removed.
            setPendingCreate(style: style)
            createFeedback = "The writing model isn't downloaded yet — "
                + "it downloads from the Models tab (\(GemmaBundle.sizeLabel)), as part of setup. "
                + "Your \(style.name) song is saved and waits until it's ready."
            return
        }
        createFeedback = nil
        startGemmaChainIfForeground(style: style)
    }

    /// Build 14 (crash review #2): the single choke point where
    /// a create chain actually starts its GPU work. A run never
    /// starts in the background: if the start condition became
    /// true in a background wake (downloads completed while the
    /// app was suspended), the intent stays parked and the
    /// didBecomeActive observer re-runs the gated advance when
    /// the user returns — the chain then starts here, in the
    /// foreground. The parked intent + the feedback line make
    /// the deferral visible, never silent.
    private func startGemmaChainIfForeground(style: SongStyle) {
        #if canImport(UIKit)
        guard appIsActive else {
            setPendingCreate(style: style)
            createFeedback = "Your \(style.name) song is ready to make — "
                + "it starts when SongSpike is in front of you."
            return
        }
        #endif
        clearPendingCreate()
        runGemmaChain(style: style)
    }

    private func runGemmaChain(style: SongStyle) {
        isCreatingSong = true
        lastSongTitle = nil
        creatingTitle = nil
        creatingLyrics = nil
        let started = Date()
        let limitAtStartMB = beginRunSetup(stage: "Writing song…", started: started)
        let documents = documentsDirectory
        let cancellation = self.cancellation
        // Build 11 (P0.2 — the background-generation contract,
        // decided per the general review's recommendation):
        // song creation is FOREGROUND-ONLY, honestly. Build 10
        // submitted a BGContinued island task for the chain — a
        // pill whose whole purpose is to be watched from elsewhere
        // — while leaving the app cancelled the song at the next
        // checkpoint: the popup invited exactly the action that
        // killed the work (and review A1 showed the pill was
        // completed on delivery in the common path anyway). Now:
        // no create pill; the Create section states the contract
        // ("songs are made with the app open"); leaving mid-chain
        // still stops cleanly at a checkpoint (the Build 7 drain),
        // and the stop is EXPLAINED in the Create section, never a
        // bare "Cancelled". Downloads keep their pill — transfers
        // genuinely continue in the background. Real background
        // generation (GPU continued task) is a separate future
        // spike, not this build.
        Task {
            do {
                let written = try await songwriter.writeSong(
                    documentsDirectory: documents,
                    style: style,
                    mlxCacheLimitBytes: tier.mlxCacheLimitBytes,
                    cancellation: cancellation,
                    stage: { [weak self] label in
                        Task { @MainActor in
                            self?.stageLabel = label
                        }
                    })
                // Gemma has fully unloaded inside writeSong — hand
                // its caption + lyrics to the ordinary engine phase.
                // Build 10 (engagement): publish title + lyrics NOW
                // so the user reads the song while it is performed.
                self.lastSongTitle = written.title
                self.creatingTitle = written.title
                self.creatingLyrics = written.lyrics
                self.runEnginePhase(
                    caption: written.caption,
                    lyrics: written.lyrics,
                    extraNotes: "Written by \(GemmaBundle.displayName) (\(style.name)) — \u{201C}\(written.title)\u{201D}.",
                    started: started,
                    limitAtStartMB: limitAtStartMB)
            } catch is CancellationError {
                // Build 11 (P0.2): a background stop during writing
                // is EXPLAINED, not a bare "Cancelled" — the user
                // left, the contract says the song stops, and the
                // Create section says exactly that. A UI cancel
                // (message nil) stays the plain "Cancelled" stage.
                // Build 21: the branch is chosen from the
                // RECORDED stop source, and the stop is persisted
                // as an interruption record whichever branch it
                // takes — a writing-stage stop leaves the same
                // evidence an engine-stage stop does.
                let stopSource = cancellation.recordedStopSource
                self.recordInterruption(stage: "writing")
                if stopSource == .backgroundStop {
                    finishFailedChain(
                        message: "Stopped because SongSpike left the foreground. "
                            + "Songs are made with the app open — tap a style to start again.",
                        started: started)
                } else if stopSource == .unrecorded {
                    finishFailedChain(
                        message: "The song stopped, but what stopped it was not recorded — "
                            + "the interruption record in Diagnostics holds what was captured. "
                            + "Tap a style to start again.",
                        started: started,
                        stageWord: "Interrupted")
                } else {
                    finishFailedChain(message: nil, started: started)
                }
            } catch let error as GemmaWriterError {
                finishFailedChain(message: error.userMessage, started: started)
            } catch {
                finishFailedChain(message: "The writing step failed — tap to try again.", started: started)
            }
        }
    }

    /// Tears down a run whose writing step failed or was cancelled
    /// before the engine phase began. (Writing failures are also
    /// recorded in gemma-writing-log.jsonl by the songwriter.)
    /// Build 18: on a real failure the songwriter has ALSO
    /// persisted a FailureRecord — pull it into the published
    /// state so the Diagnostics section shows the concrete
    /// reason immediately, not after a relaunch.
    private func finishFailedChain(message: String?, started: Date, stageWord: String? = nil) {
        ticker?.cancel()
        sampleMemory()
        if message != nil {
            lastFailure = FailureDiagnostics.latest(documentsDirectory: documentsDirectory)
        }
        inProgress.finish()
        endBackgroundDrain()
        UIApplication.shared.isIdleTimerDisabled = false
        elapsedSeconds = Date().timeIntervalSince(started)
        // Build 21: an unrecorded stop is labelled "Interrupted",
        // not forced into the Cancelled/Failed pair.
        stageLabel = stageWord ?? (message == nil ? "Cancelled" : "Failed")
        if let message {
            // Build 11 (P0.1): writing-step failures surface in
            // the Create section's own feedback line — Build 10
            // sent them to the general error at the bottom of the
            // Form, where the user who just tapped a style would
            // never see them.
            createFeedback = message
        }
        isGenerating = false
        isCreatingSong = false
    }

    /// Build 21: a user cancel names its surface — the flag
    /// records the source with the stop, so the run log and the
    /// interruption record can state it as fact. Both call sites
    /// are behind a confirmation dialog (see CreateView /
    /// RunStatusBanner): reaching this function means the user
    /// tapped Cancel AND confirmed the stop.
    func cancelGeneration(source: RunStopSource) {
        cancellation.cancel(source: source)
        stageLabel = "Cancelling…"
    }

    /// Build 21: persist the stopped run's interruption record
    /// (stage + the stage label reached + the flag's recorded
    /// source + memory/device) and surface it in Diagnostics.
    /// Called from both stages' CancellationError catches, at
    /// teardown — the moment the stop is known.
    private func recordInterruption(stage: String) {
        let record = InterruptionRecord(
            date: ISO8601DateFormatter().string(from: Date()),
            stage: stage,
            stageLabel: stageLabel,
            source: cancellation.recordedStopSource,
            peakMemoryMB: peakMemoryMB,
            availableMemoryMB: availableMemoryMB,
            deviceModel: DeviceInfo.modelIdentifier,
            osVersion: DeviceInfo.osVersion,
            appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")
        InterruptionDiagnostics.record(record, documentsDirectory: documentsDirectory)
        lastInterruption = InterruptionDiagnostics.latest(documentsDirectory: documentsDirectory)
    }

    func copyMeasurementRow() {
        guard let row = lastMeasurementRow else { return }
        UIPasteboard.general.string = row
    }

    // MARK: - Created songs (Build 10)

    /// One entry in the My Songs list.
    struct CreatedSong: Identifiable, Equatable {
        var id: URL { url }
        var url: URL
        /// Gemma title from the sidecar, when the song was created
        /// by the Create chain and carries one.
        var title: String?
        var styleName: String?
        var createdAt: Date
        var displayTitle: String { title ?? url.deletingPathExtension().lastPathComponent }
    }

    /// Build 12 (P1 My Songs): total bytes the library holds —
    /// shown in the section footer (review O5: songs were kept
    /// forever as multi-MB WAVs with no total and no delete).
    @Published private(set) var createdSongsTotalBytes: Int64 = 0

    /// Rebuilds the list from Documents/Outputs: every WAV, newest
    /// first, with its sidecar title/style when present. Songs from
    /// before Build 10 have no sidecar and list by file name.
    func refreshCreatedSongs() {
        let directory = outputsDirectory
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        var total: Int64 = 0
        createdSongs = entries
            .filter { $0.pathExtension.lowercased() == "wav" }
            .map { url in
                let sidecar = Self.readSongSidecar(wavURL: url)
                let values = try? url.resourceValues(
                    forKeys: [.contentModificationDateKey, .fileSizeKey])
                total += Int64(values?.fileSize ?? 0)
                return CreatedSong(
                    url: url,
                    title: sidecar?.title,
                    styleName: sidecar?.style,
                    createdAt: values?.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.createdAt > $1.createdAt }
        createdSongsTotalBytes = total
    }

    /// Build 12 (P1 My Songs): delete a song — the WAV and its
    /// title sidecar. If it was the on-screen result, the result
    /// clears too (it would point at a missing file).
    func deleteSong(_ song: CreatedSong) {
        try? FileManager.default.removeItem(at: song.url)
        try? FileManager.default.removeItem(at: Self.sidecarURL(for: song.url))
        if lastOutputURL == song.url {
            lastOutputURL = nil
            lastSongTitle = nil
            lastMetadataSummary = nil
        }
        refreshCreatedSongs()
    }

    /// Build 12 (P1 My Songs): rename a song — the sidecar title
    /// is what the list (and the result headline) shows; the file
    /// name itself never changes.
    func renameSong(_ song: CreatedSong, to newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Self.writeSongSidecar(
            title: trimmed, style: song.styleName ?? "", wavURL: song.url)
        if lastOutputURL == song.url { lastSongTitle = trimmed }
        refreshCreatedSongs()
    }

    /// Build 12 (P1 Keep/Another): the result's ♥ Keep — the song
    /// is already in My Songs (every finished WAV is listed
    /// there); Keep simply closes the result so the loop returns
    /// to Create. The run's measurement row stays in runs.csv;
    /// clearing it here keeps the "Last run" evidence section for
    /// runs that produced NO output, which is its purpose.
    func keepLastSong() {
        lastOutputURL = nil
        lastSongTitle = nil
        lastMetadataSummary = nil
        lastMeasurementRow = nil
        creatingTitle = nil
        creatingLyrics = nil
        refreshCreatedSongs()
    }

    private static func sidecarURL(for wavURL: URL) -> URL {
        wavURL.deletingPathExtension().appendingPathExtension("song.json")
    }

    private static func writeSongSidecar(title: String, style: String, wavURL: URL) {
        let fields: [String: Any] = [
            "title": title,
            "style": style,
            "createdAt": ISO8601DateFormatter().string(from: Date()),
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: fields, options: [.sortedKeys]) else { return }
        try? data.write(to: sidecarURL(for: wavURL), options: [.atomic])
    }

    private static func readSongSidecar(wavURL: URL) -> (title: String, style: String?)? {
        guard let data = try? Data(contentsOf: sidecarURL(for: wavURL)),
              let object = try? JSONSerialization.jsonObject(with: data),
              let fields = object as? [String: Any],
              let title = fields["title"] as? String else {
            return nil
        }
        // Build 12: a rename of a pre-sidecar song writes an
        // empty style — read that back as no style, not a blank.
        let style = (fields["style"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (title, style)
    }

    // MARK: - Launch breadcrumb + background drain (Build 7)

    /// Build 7: persist the launch memory breadcrumb to
    /// `Documents/launch.json` (footprint / available / effective
    /// per-app limit, device, OS, build, pinned mlx-swift version).
    /// Overwritten at every launch; readable in the Files app.
    private static func writeLaunchBreadcrumb(
        documentsDirectory: URL, footprintMB: Double, availableMB: Double, limitMB: Double
    ) {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let fields: [String: Any] = [
            "launchedAt": ISO8601DateFormatter().string(from: Date()),
            "deviceModel": DeviceInfo.modelIdentifier,
            "osVersion": DeviceInfo.osVersion,
            "build": build,
            "footprintMB": footprintMB,
            "availableMB": availableMB,
            // Build 17: still recorded as DATA (Diagnostics) —
            // the Build 11 "capability" verdict field is gone
            // with the gate; nothing reads this number to
            // refuse anything.
            "perAppLimitMB": limitMB,
            "mlxSwiftVersion": EngineVersions.mlxSwift,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: fields, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(
            to: documentsDirectory.appendingPathComponent("launch.json"),
            options: [.atomic])
    }

    /// Hold a background-task assertion while a background stop
    /// drains: the engine reaches its next checkpoint (per-token /
    /// per-step / per-window) and throws there, instead of iOS
    /// suspending the process mid-command-buffer.
    private func beginBackgroundDrain() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "SongSpike generation drain"
        ) { [weak self] in
            Task { @MainActor in
                self?.endBackgroundDrain()
            }
        }
    }

    private func endBackgroundDrain() {
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    // MARK: - Ticker / sampling

    private func startTicker(started: Date) {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.elapsedSeconds = Date().timeIntervalSince(started)
                self.sampleMemory()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func sampleMemory() {
        if let footprint = MemorySampler.footprintBytes() {
            let mb = MemorySampler.megabytes(footprint)
            liveMemoryMB = mb
            peakMemoryMB = max(peakMemoryMB, mb)
            if isGenerating {
                stagePeakMB[stageLabel] = max(stagePeakMB[stageLabel] ?? 0, mb)
            }
        }
        availableMemoryMB = MemorySampler.megabytes(MemorySampler.availableBytes())
        // Build 5 (fix 1): per-second in-progress snapshot writes
        // (the ticker itself runs at 250 ms for the UI readouts).
        // Build 27: during load stages the write throttle drops to
        // every tick — load bursts are exactly where a kill lands
        // between 1 Hz writes (the load-planner death) — and every
        // write now merges the 250 ms in-memory stage peaks, so the
        // persisted record is peak-hold, not write-tick-sampled.
        let inLoadStage = stageLabel.hasPrefix("load-") || stageLabel == "prefill"
        let writeInterval: TimeInterval = inLoadStage ? 0 : 1
        if isGenerating, Date().timeIntervalSince(lastRecorderWrite) >= writeInterval {
            lastRecorderWrite = Date()
            inProgress.update(stage: stageLabel, footprintMB: liveMemoryMB,
                              availableMB: availableMemoryMB, stagePeaks: stagePeakMB,
                              decodeThermal: decodeThermalState())
        }
    }

    /// Build 31: the snapshot merge bundle from the latest engine
    /// beats (nil fields keep the snapshot's previous values). The
    /// timeline line is rebuilt from the pacer's counters the
    /// beats carried: current level + paced total — the full
    /// transition history lands in the run record at run end via
    /// the engine's output; the snapshot's line is the so-far
    /// summary a killed run leaves behind.
    private func decodeThermalState() -> RunInProgressRecorder.DecodeThermalState {
        var state = RunInProgressRecorder.DecodeThermalState()
        state.curveMB = latestDecodeCurveMB
        state.windowPeaksMB = latestDecodeWindowPeaksMB
        state.thermalPacedSeconds = latestThermalPacedSeconds
        if let level = latestThermalLevelName {
            var line = "now \(level)"
            if let paced = latestThermalPacedSeconds, paced > 0 {
                line += "; paced \(String(format: "%.1f", paced))s so far"
            }
            state.thermalTimeline = line
        }
        return state
    }

    /// Build 27: the killed row's peak — the snapshot's peak-hold
    /// (250 ms samples) when the dead process recorded one, else
    /// the best per-stage peak, else the last footprint.
    private static func killedRowPeakMB(_ leftover: RunInProgressSnapshot) -> Double {
        let held = max(leftover.stagePeakMB.values.max() ?? 0,
                       leftover.peakFootprintMB ?? 0)
        return held > 0 ? held : leftover.footprintMB
    }

    // MARK: - Helpers

    private static func batteryPercent() -> Int? {
        let level = UIDevice.current.batteryLevel
        guard level >= 0 else { return nil }
        return Int((level * 100).rounded())
    }

    private static func fileTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
