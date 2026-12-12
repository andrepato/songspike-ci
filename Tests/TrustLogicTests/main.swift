import Foundation

// Build 11 host tests for the "Trust" logic: the Create block
// derivation (P0.1), the watchdog / hash-drain coordination
// (P0.3), the persisted create intent (P0.6) and the reported-
// source honesty rule (P0.5). Build 17 replaced the device
// capability gate (P0.4) checks with the no-gate proofs below:
// the gate is deleted, and these tests pin that no derivation
// can block on device/RAM again.
// Compiled on the host against the app sources (TrustLogic.swift,
// MusicEngine.swift, DownloadSource.swift — pure Foundation).
// Run: swiftc Sources/SongSpikeApp/TrustLogic.swift \
//        Sources/SongSpikeApp/MusicEngine.swift \
//        Sources/SongSpikeApp/DownloadSource.swift \
//        Tests/TrustLogicTests/main.swift -o /tmp/trust-tests && /tmp/trust-tests

var failures = 0
func check(_ condition: Bool, _ label: String) {
    if condition {
        print("PASS: \(label)")
    } else {
        print("FAIL: \(label)")
        failures += 1
    }
}

// MARK: - Build 17: the RAM gate is gone (replaces P0.4)

check(MusicTierChoice.tier(isPhone: true) == .int4,
      "tierChoice: phone → int4 (silent, automatic)")
check(MusicTierChoice.tier(isPhone: false) == .int8,
      "tierChoice: non-phone → int8 (silent, automatic)")

// No code path blocks on capability: CreateBlock has no device
// case at all (a compile-time fact — this suite would not build
// against a derivation that could produce one), and the FULL
// input matrix below derives only activity blocks. Together
// with the deleted DeviceCapability type, this is the host-side
// proof that nothing in the pure logic can refuse on RAM.
var matrixOK = true
for creating in [false, true] {
    for aceActive in [false, true] {
        for aceValidating in [false, true] {
            for gemmaActive in [false, true] {
                let block = CreateBlock.derive(
                    isCreating: creating, aceActive: aceActive,
                    aceValidating: aceValidating, gemmaActive: gemmaActive)
                switch (creating, aceActive || aceValidating, gemmaActive) {
                case (true, _, _):
                    matrixOK = matrixOK && block == .alreadyCreating
                case (false, true, _):
                    matrixOK = matrixOK && block == .musicModelsBusy
                case (false, false, true):
                    matrixOK = matrixOK && block == .writingModelBusy
                case (false, false, false):
                    matrixOK = matrixOK && block == .none
                }
            }
        }
    }
}
check(matrixOK, "createBlock: full 16-input matrix — activity blocks only, never a device block")

// MARK: - Create block derivation (P0.1)

check(CreateBlock.derive(isCreating: false,
                         aceActive: false, aceValidating: false,
                         gemmaActive: false) == .none,
      "createBlock: idle → none")
check(CreateBlock.derive(isCreating: true,
                         aceActive: false, aceValidating: false,
                         gemmaActive: false) == .alreadyCreating,
      "createBlock: creating wins over everything")
check(CreateBlock.derive(isCreating: false,
                         aceActive: true, aceValidating: false,
                         gemmaActive: true) == .musicModelsBusy,
      "createBlock: ACE busy beats Gemma busy")
check(CreateBlock.derive(isCreating: false,
                         aceActive: false, aceValidating: true,
                         gemmaActive: false) == .musicModelsBusy,
      "createBlock: ACE verification alone blocks as musicModelsBusy")
check(CreateBlock.derive(isCreating: false,
                         aceActive: false, aceValidating: false,
                         gemmaActive: true) == .writingModelBusy,
      "createBlock: Gemma busy alone → writingModelBusy")

// MARK: - Watchdog / hash-drain coordination (P0.3)

check(WatchdogLogic.decision(idleSeconds: 30, hasBegunFile: true, hasLiveTask: true,
                             pendingValidation: false, hashRunning: false,
                             drainAgeSeconds: 0) == .ok,
      "watchdog: 30 s idle → ok")
check(WatchdogLogic.decision(idleSeconds: 61, hasBegunFile: false, hasLiveTask: true,
                             pendingValidation: false, hashRunning: false,
                             drainAgeSeconds: 0) == .ok,
      "watchdog: no file begun yet → ok (startup grace)")
check(WatchdogLogic.decision(idleSeconds: 61, hasBegunFile: true, hasLiveTask: true,
                             pendingValidation: false, hashRunning: false,
                             drainAgeSeconds: 0) == .stall,
      "watchdog: idle with a live task and no validation → stall")
check(WatchdogLogic.decision(idleSeconds: 61, hasBegunFile: true, hasLiveTask: false,
                             pendingValidation: true, hashRunning: true,
                             drainAgeSeconds: 42) == .validationDrain,
      "watchdog: idle in the hash drain → validationDrain, never stalled")
check(WatchdogLogic.decision(idleSeconds: 61, hasBegunFile: true, hasLiveTask: false,
                             pendingValidation: true, hashRunning: false,
                             drainAgeSeconds: 42) == .validationDrain,
      "watchdog: pending validation between hash jobs still drains")
check(WatchdogLogic.decision(idleSeconds: 61, hasBegunFile: true, hasLiveTask: false,
                             pendingValidation: true, hashRunning: true,
                             drainAgeSeconds: WatchdogLogic.drainGraceSeconds + 1) == .stall,
      "watchdog: drain older than the grace → stall (bounded honesty)")
check(WatchdogLogic.decision(idleSeconds: 61, hasBegunFile: true, hasLiveTask: false,
                             pendingValidation: false, hashRunning: false,
                             drainAgeSeconds: 0) == .stall,
      "watchdog: idle, no task, no validation → stall")

// MARK: - Persisted create intent (P0.6)

let tempDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("trust-tests-\(UUID().uuidString)", isDirectory: true)
try! FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
check(PendingCreateStore.load(documentsDirectory: tempDir) == nil,
      "intent: empty store loads nil")
let intent = PendingCreateIntent(styleName: "Viking Metal", requestedAt: Date(timeIntervalSince1970: 1_700_000_000))
PendingCreateStore.save(intent, documentsDirectory: tempDir)
let loaded = PendingCreateStore.load(documentsDirectory: tempDir)
check(loaded?.styleName == "Viking Metal"
      && abs((loaded?.requestedAt.timeIntervalSince1970 ?? 0) - 1_700_000_000) < 1,
      "intent: save/load roundtrip preserves style + time")
PendingCreateStore.clear(documentsDirectory: tempDir)
check(PendingCreateStore.load(documentsDirectory: tempDir) == nil,
      "intent: clear removes the intent")
try? FileManager.default.removeItem(at: tempDir)

// MARK: - Reported source honesty (P0.5)

// Isolate UserDefaults: clear any winner the host may carry.
for key in ["downloadSourceWinner", "downloadSourceWinnerSpeed",
            "downloadProbeSpeedHF", "downloadProbeSpeedMirror"] {
    UserDefaults.standard.removeObject(forKey: key)
}
let mirrorRace = SourceRaceResult(
    source: .hfMirror, bytesPerSecond: 5_000_000, perSource: [.hfMirror: 5_000_000])
let liveMirror = SourceRacer.reportedSource(
    liveTaskSource: .hfMirror, lastRace: mirrorRace, runSource: .huggingFace)
check(liveMirror.source == .hfMirror,
      "reportedSource: live mirror task wins over an HF race/run default")
check(liveMirror.bytesPerSecond == 5_000_000,
      "reportedSource: measured speed for the live source is shown")
let liveHF = SourceRacer.reportedSource(
    liveTaskSource: .huggingFace, lastRace: mirrorRace, runSource: .hfMirror)
check(liveHF.source == .huggingFace && liveHF.bytesPerSecond < 0,
      "reportedSource: live HF task reported as HF; mirror's speed never shown for it")
let noLive = SourceRacer.reportedSource(
    liveTaskSource: nil, lastRace: mirrorRace, runSource: .huggingFace)
check(noLive.source == .hfMirror && noLive.bytesPerSecond == 5_000_000,
      "reportedSource: no live task → race state as before")


// MARK: - Build 12: per-song seed (P1 variety pack)

let seedDraws = (0..<200).map { _ in SongSeed.next() }
check(seedDraws.allSatisfy { (1...2_147_483_647).contains($0) },
      "seed: every draw inside the engine's positive range")
check(Set(seedDraws).count > 190,
      "seed: draws are effectively unique (no constant seed)")

// MARK: - Build 12: persisted variation rotation (P1 / A8)

let variationDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("variation-tests-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: variationDir, withIntermediateDirectories: true)
check(VariationStore.load(documentsDirectory: variationDir).counter == 0,
      "variation: fresh store starts at 0")
check(VariationStore.next(documentsDirectory: variationDir) == 1,
      "variation: first next() is 1")
check(VariationStore.next(documentsDirectory: variationDir) == 2,
      "variation: second next() is 2")
// A "relaunch" is a fresh load from disk — the rotation must
// continue, not restart (the Build ≤11 in-memory tapCount bug).
check(VariationStore.load(documentsDirectory: variationDir).counter == 2,
      "variation: persisted counter survives a fresh load (relaunch)")
check(VariationStore.next(documentsDirectory: variationDir) == 3,
      "variation: post-relaunch next() continues at 3")

// MARK: - Build 12: pending-wait coherence matrix
//
// intent x downloader states -> (blocker, phase, action).
// The Build 11 screenshot state is the first row: ACE ready,
// Gemma neither ready nor running, no in-process failure.
// Build 16: the helper's gemmaBegun defaults to TRUE — this
// matrix (and the Build 14/15 sections) models a writing-model
// download the user began in Models. The never-begun world has
// its own section at the end of this file.

func wait(
    aceReady: Bool = true, aceActive: Bool = false, aceValidating: Bool = false,
    aceFraction: Double = 1,
    gemmaReady: Bool = false, gemmaActive: Bool = false, gemmaValidating: Bool = false,
    gemmaFailure: String? = nil, gemmaFraction: Double = 0,
    gemmaBegun: Bool = true,
    autoRestartUsed: Bool = false, setupAcknowledged: Bool = true,
    chainArmed: Bool = true
) -> PendingWait? {
    PendingWaitLogic.derive(
        aceReady: aceReady, aceActive: aceActive, aceValidating: aceValidating,
        aceFraction: aceFraction, aceBytesDownloaded: 0, aceBytesTotal: 0,
        aceLiveBytesPerSecond: -1,
        gemmaReady: gemmaReady, gemmaActive: gemmaActive,
        gemmaValidating: gemmaValidating, gemmaFailure: gemmaFailure,
        gemmaFraction: gemmaFraction, gemmaBytesDownloaded: 0, gemmaBytesTotal: 0,
        gemmaLiveBytesPerSecond: -1,
        gemmaBegun: gemmaBegun,
        autoRestartUsed: autoRestartUsed, setupAcknowledged: setupAcknowledged,
        chainArmed: chainArmed)
}

let screenshotState = wait()
check(screenshotState?.blocker == .gemma
      && screenshotState?.phase == .stalled(reason: nil)
      && screenshotState?.action == .restartGemma
      && screenshotState?.autoStartIsTruthful == false,
      "wait: screenshot state (ACE ready, Gemma dead) -> gemma/stalled/restart, auto-start NOT truthful")
check(wait(autoRestartUsed: true)?.action == .surfaceStalled,
      "wait: dead Gemma wait after the one restart -> surface, never loop")
check(wait(setupAcknowledged: false)?.action == .surfaceStalled,
      "wait: dead wait before setup acknowledgement -> surface (honesty gate wins)")
let gemmaDL = wait(gemmaActive: true, gemmaFraction: 0.4)
check(gemmaDL?.phase == .downloading && gemmaDL?.action == .waitAuto
      && gemmaDL?.autoStartIsTruthful == true,
      "wait: Gemma downloading -> downloading/waitAuto, auto-start truthful")
let gemmaVer = wait(gemmaActive: true, gemmaValidating: true, gemmaFraction: 1)
check(gemmaVer?.phase == .verifying && gemmaVer?.action == .waitAuto,
      "wait: Gemma hash drain (fraction 1, validating) -> verifying phase, not downloading")
let gemmaFailed = wait(gemmaFailure: "Download stalled")
check(gemmaFailed?.phase == .stalled(reason: "Download stalled")
      && gemmaFailed?.action == .surfaceStalled,
      "wait: in-process Gemma failure -> stalled WITH reason, no auto-restart over it")
check(wait(gemmaReady: true) == nil,
      "wait: both ready -> no wait state (chain starts / Make it now)")
let aceDL = wait(aceReady: false, aceActive: true, aceFraction: 0.5, gemmaReady: false)
check(aceDL?.blocker == .aceStep && aceDL?.phase == .downloading && aceDL?.action == .waitAuto,
      "wait: ACE is the first blocker while it downloads (Gemma not reached)")
let aceVer = wait(aceReady: false, aceValidating: true, aceFraction: 1)
check(aceVer?.blocker == .aceStep && aceVer?.phase == .verifying,
      "wait: ACE validation scan -> verifying phase on the ACE blocker")
let aceDead = wait(aceReady: false)
check(aceDead?.blocker == .aceStep && aceDead?.action == .restartACE,
      "wait: ACE dead (not ready, not running) -> restartACE")
check(wait(aceReady: false, autoRestartUsed: true)?.action == .surfaceStalled,
      "wait: ACE dead after the one restart -> surface")
let aceFirst = wait(aceReady: false, gemmaActive: true)
check(aceFirst?.blocker == .aceStep,
      "wait: ACE named first even while Gemma happens to be active")

// MARK: - Build 14: restored (unarmed) waits are display-only
//
// The same downloader states as the matrix above, but with the
// intent RESTORED at launch (chainArmed == false): no action may
// promise or perform automation — the download landing starts
// nothing (.awaitUser, autoStartIsTruthful false), and a dead
// wait surfaces instead of restarting (.surfaceStalled). The
// blocker/phase derivation is unchanged: the wait is still named
// and truthful, it just never acts on its own.

let restoredScreenshot = wait(chainArmed: false)
check(restoredScreenshot?.blocker == .gemma
      && restoredScreenshot?.phase == .stalled(reason: nil)
      && restoredScreenshot?.action == .surfaceStalled
      && restoredScreenshot?.autoStartIsTruthful == false,
      "wait/unarmed: screenshot state -> gemma/stalled/SURFACE (no launch auto-restart)")
let restoredGemmaDL = wait(gemmaActive: true, gemmaFraction: 0.4, chainArmed: false)
check(restoredGemmaDL?.phase == .downloading && restoredGemmaDL?.action == .awaitUser
      && restoredGemmaDL?.autoStartIsTruthful == false,
      "wait/unarmed: Gemma downloading -> downloading/awaitUser, auto-start NOT truthful")
let restoredGemmaVer = wait(gemmaActive: true, gemmaValidating: true, gemmaFraction: 1, chainArmed: false)
check(restoredGemmaVer?.phase == .verifying && restoredGemmaVer?.action == .awaitUser,
      "wait/unarmed: Gemma verifying -> verifying/awaitUser")
let restoredAceDL = wait(aceReady: false, aceActive: true, aceFraction: 0.5, chainArmed: false)
check(restoredAceDL?.blocker == .aceStep && restoredAceDL?.action == .awaitUser,
      "wait/unarmed: ACE downloading -> awaitUser (its landing starts nothing)")
check(wait(aceReady: false, chainArmed: false)?.action == .surfaceStalled,
      "wait/unarmed: ACE dead -> surface, never restartACE")
check(wait(gemmaReady: true, chainArmed: false) == nil,
      "wait/unarmed: both ready -> no wait state (Make it now is the surface)")

// MARK: - Build 14: launch gate — init-order simulation
//
// The Build 13 defect, replayed against LaunchGate: the
// downloaders emit their current snapshot synchronously when the
// handlers attach during init, and the handler Tasks run only
// after init returns — so a completion can be delivered at ANY
// point relative to the restore flag. The fake handler below
// mirrors GenerationViewModel.advancePendingIntentIfPermitted:
// it consults the gate (and nothing else) before "starting" the
// chain. EVERY ordering must be safe without a user act; with a
// user act, the advance additionally requires the foreground.

final class FakeChain {
    var gate = LaunchGate()
    var intentParked = true
    private(set) var starts = 0
    /// A downloader .complete snapshot (or the didBecomeActive
    /// re-check) reaches the handler.
    func completionDelivered(appForeground: Bool) {
        if intentParked, gate.mayAdvanceChain(appForeground: appForeground) {
            starts += 1
            intentParked = false
        }
    }
    func restorePassEnded() { gate.finishRestore() }
    func userTapped() { gate.armByUser() }
}

// André's Build 13 launch, exactly: ACE already complete, the
// intent restored, Gemma's completion able to land at any time.
let launchReplay = FakeChain()
launchReplay.completionDelivered(appForeground: true)   // during init, before restore ends
launchReplay.restorePassEnded()
launchReplay.completionDelivered(appForeground: true)   // after init, foreground, NO user act
check(launchReplay.starts == 0,
      "gate: Build 13 init ordering + restored intent -> chain NEVER starts unasked")
launchReplay.completionDelivered(appForeground: false)  // background-wake completion
check(launchReplay.starts == 0,
      "gate: background completion for a restored intent -> still no start")
// The user now acts ("Make it now" / a fresh style tap): the
// very next delivery may advance — in the foreground.
launchReplay.userTapped()
launchReplay.completionDelivered(appForeground: false)
check(launchReplay.starts == 0,
      "gate: armed but backgrounded -> deferred, no background start")
launchReplay.completionDelivered(appForeground: true)   // didBecomeActive re-check
check(launchReplay.starts == 1,
      "gate: armed + foreground -> the advance happens exactly once")

// The in-session flow Build 12 shipped (tap first, downloads
// land later) is preserved: arm precedes restore-end here only
// as a paranoid ordering — the advance still waits for both.
let inSession = FakeChain()
inSession.userTapped()
inSession.completionDelivered(appForeground: true)      // before restore finished
check(inSession.starts == 0,
      "gate: armed before restore end -> no advance until restore finishes")
inSession.restorePassEnded()
inSession.completionDelivered(appForeground: true)
check(inSession.starts == 1,
      "gate: in-session tap + downloads land in foreground -> chain starts (Build 12 behaviour kept)")

// The gate's second lock: auto-restart of a dead download is an
// in-session-only act, independent of the derivation.
var restartGate = LaunchGate()
check(restartGate.mayAutoRestart == false,
      "gate: no auto-restart before restore ends")
restartGate.finishRestore()
check(restartGate.mayAutoRestart == false,
      "gate: no auto-restart for a restored intent (restore done, user has not acted)")
restartGate.armByUser()
check(restartGate.mayAutoRestart == true,
      "gate: auto-restart permitted only once the user has acted this session")

// MARK: - Build 15: pending-wait PRESENTATION (single source)
//
// Builds 12–14 derived the wait correctly and then let three
// surfaces compose its words independently: headline keyed on
// (blocker, phase) in one property, detail keyed on action in
// another, the banner offering a subset of the actions. André's
// 2026-12-08 screenshot is the failure: one card, headline "the
// writing-model download is not running", detail "SongSpike
// restarted it. Your Rock song starts automatically when it
// lands", and no Resume anywhere on the launch tab. The
// presentation is now ONE value (PendingWaitPresentation); the
// checks below assert the actual rendered headline, detail and
// action set TOGETHER, per state — including the negatives.

func presentation(
    _ wait: PendingWait?,
    styleName: String = "Rock",
    createReady: Bool = false
) -> PendingWaitPresentation? {
    PendingWaitPresentation.make(
        styleName: styleName, wait: wait, createReady: createReady)
}

// André's exact state, 2026-12-08: parked Rock intent RESTORED
// at launch, ACE ready, Gemma dead with no surviving reason.
let andreState = presentation(wait(chainArmed: false))
check(andreState?.headline
        == "Next: a Rock song — but the writing-model download is not running.",
      "presentation/André: headline names the dead writing-model wait")
check(andreState?.detail?.contains("restarted") == false,
      "presentation/André: detail must NOT claim a restart that never happened")
check(andreState?.detail?.contains("starts automatically") == false,
      "presentation/André: detail must NOT promise an auto-start the gate forbids")
check(andreState?.actions == [.resume(.gemma), .cancel],
      "presentation/André: the action set is Resume (Gemma) + Cancel — on EVERY surface")
check(andreState?.showsProgress == false,
      "presentation/André: a dead wait shows no progress bar")

// The same state with an in-process failure reason: the reason
// is carried, the negatives still hold.
let andreReason = presentation(wait(gemmaFailure: "Download stalled", chainArmed: false))
check(andreReason?.detail?.contains("Download stalled") == true
      && andreReason?.detail?.contains("starts automatically") == false
      && andreReason?.actions == [.resume(.gemma), .cancel],
      "presentation/André+reason: reason shown, no automation promised, Resume present")

// In-session dead wait (the user is watching; the app restarts
// it): the restart is stated as the ongoing act, never as the
// completed "restarted it" of the Build 14 screenshot.
let inSessionRestart = presentation(wait())
check(inSessionRestart?.headline
        == "Next: a Rock song — but the writing-model download is not running."
      && inSessionRestart?.detail?.contains("is restarting it") == true
      && inSessionRestart?.detail?.contains("restarted it") == false
      && inSessionRestart?.actions == [.cancel],
      "presentation/in-session restart: present-tense restart, no past-tense claim, Cancel only")

// In flight, asked for in this session: the one state where
// "starts automatically" is true — and it says so.
let inFlight = presentation(wait(gemmaActive: true, gemmaFraction: 0.4))
check(inFlight?.headline
        == "Next: a Rock song — waiting for the writing model (Gemma) to download."
      && inFlight?.detail?.contains("starts automatically") == true
      && inFlight?.showsProgress == true
      && inFlight?.actions == [.cancel],
      "presentation/downloading (armed): auto-start promised, progress shown")

// In flight, restored intent: lands and waits for the tap.
let inFlightRestored = presentation(wait(gemmaActive: true, gemmaFraction: 0.4, chainArmed: false))
check(inFlightRestored?.detail?.contains("starts automatically") == false
      && inFlightRestored?.detail?.contains("Make it now") == true
      && inFlightRestored?.actions == [.cancel],
      "presentation/downloading (restored): no auto-start promise; Make it now named")

// Verifying is its own presentation: headline says verifying,
// no progress bar, automation wording follows the action.
let verifying = presentation(wait(gemmaActive: true, gemmaValidating: true, gemmaFraction: 1))
check(verifying?.headline
        == "Next: a Rock song — the writing model is downloaded; its files are being verified."
      && verifying?.showsProgress == false,
      "presentation/verifying: verifying headline, no download progress bar")

// ACE-blocked states: the blocker is the music models, in
// headline and in the Resume's target alike.
let aceSurfaced = presentation(wait(aceReady: false, autoRestartUsed: true))
check(aceSurfaced?.headline
        == "Next: a Rock song — but the music-model download is not running."
      && aceSurfaced?.actions == [.resume(.aceStep), .cancel]
      && aceSurfaced?.detail?.contains("starts automatically") == false,
      "presentation/ACE dead (surfaced): music-model headline, Resume targets ACE, no auto-start")
let aceDownloading = presentation(wait(aceReady: false, aceActive: true, aceFraction: 0.5))
check(aceDownloading?.headline
        == "Next: a Rock song — waiting for the music models to download."
      && aceDownloading?.showsProgress == true,
      "presentation/ACE downloading: music-models headline with progress")

// Everything ready: the presentation is the offer itself.
let ready = presentation(wait(gemmaReady: true), createReady: true)
check(ready?.actions == [.makeItNow, .cancel]
      && ready?.detail?.contains("Make it now") == true,
      "presentation/ready: Make it now + Cancel offered, no wait wording")
let readyChecking = presentation(nil, createReady: false)
check(readyChecking?.headline
        == "Next: a Rock song — everything it needs is downloaded."
      && readyChecking?.actions == [.cancel],
      "presentation/ready-but-checking: parked offer stays visible, Cancel only until Make it now is real")

// The Gemma download block's landing caption — the same shared
// derivation the Create tab renders.
check(PendingWaitPresentation.gemmaLandingCaption(action: .waitAuto)
        .contains("starts automatically"),
      "landing caption/waitAuto: auto-start stated")
let landingRestored = PendingWaitPresentation.gemmaLandingCaption(action: .awaitUser)
check(!landingRestored.contains("starts automatically")
      && landingRestored.contains("Make it now"),
      "landing caption/awaitUser: no auto-start; Make it now named")
check(!PendingWaitPresentation.gemmaLandingCaption(action: nil)
        .contains("automatically"),
      "landing caption/no intent: nothing about automation is promised")
check(!PendingWaitPresentation.gemmaLandingCaption(action: .surfaceStalled)
        .contains("automatically"),
      "landing caption/stalled: nothing about automation is promised")

// MARK: - Build 16: the writing model is a Models download
//
// André's order (2026-12-09): the writing model downloads from
// the Models section, as part of setup — the first-Create-tap
// start "doesn't make sense". The derivation gains gemmaBegun:
// whether the user ever began that download in Models. The
// matrix above runs with gemmaBegun == true (the helper's
// default), so every Build 12–15 expectation stands for a BEGUN
// download. The checks below pin the never-begun world:
//
// 1. STATE-LEVEL: for EVERY combination of the other flags, a
//    never-begun Gemma wait derives .downloadInModels — never
//    .restartGemma. The view model's reconciliation starts a
//    download ONLY on .restartGemma/.restartACE, so this is
//    the guarantee that no Create-side path (a tap, a parked
//    intent, a launch reconciliation) can start the writing
//    model's download. Create never initiates it — by
//    derivation, not by discipline.
for armed in [true, false] {
    for restartUsed in [true, false] {
        for acknowledged in [true, false] {
            let w = wait(gemmaBegun: false, autoRestartUsed: restartUsed,
                         setupAcknowledged: acknowledged, chainArmed: armed)
            check(w?.blocker == .gemma && w?.action == .downloadInModels,
                  "wait/never-begun: armed=\(armed) restartUsed=\(restartUsed) ack=\(acknowledged) -> downloadInModels, never a start")
        }
    }
}
// A never-begun wait keeps the stalled PHASE (nothing is
// running — the presentation keys its headline off the action),
// and an in-process failure cannot occur for a download nobody
// started, so the reason stays nil by construction.
check(wait(gemmaBegun: false)?.phase == .stalled(reason: nil),
      "wait/never-begun: phase is stalled(nil) — not running, no invented reason")

// 2. The begun world is unchanged: a Models-started download
//    that stalls keeps the Resume semantics — in-session it
//    earns the one auto-restart; restored, it surfaces with
//    Resume (the André presentation checks above already assert
//    the begun+restored value; these pin the derivation).
check(wait(gemmaBegun: true)?.action == .restartGemma,
      "wait/begun, in-session: stalled Models-started download -> restartGemma (resume in place)")
check(wait(gemmaBegun: true, chainArmed: false)?.action == .surfaceStalled,
      "wait/begun, restored: stalled Models-started download -> surface with Resume")

// 3. PRESENTATION of the never-begun wait — the strings André
//    will actually read, asserted as one value with negatives.
let neverBegun = presentation(wait(gemmaBegun: false, chainArmed: false))
check(neverBegun?.headline
        == "Next: a Rock song — the writing model isn't downloaded yet.",
      "presentation/never-begun: headline says not-downloaded, not not-running")
check(neverBegun?.detail?.contains("Models tab") == true
      && neverBegun?.detail?.contains("Create never starts it") == true,
      "presentation/never-begun: detail names the Models download and Create's non-role")
check(neverBegun?.detail?.contains("starts automatically") == false
      && neverBegun?.detail?.contains("restarted") == false
      && neverBegun?.detail?.contains("Resume") == false,
      "presentation/never-begun: no auto-start promise, no restart claim, no Resume for a download that never began")
check(neverBegun?.actions == [.downloadInModels, .cancel],
      "presentation/never-begun: action set is Download in Models + Cancel — on EVERY surface")
check(neverBegun?.showsProgress == false,
      "presentation/never-begun: no progress bar for a download that isn't running")
check(PendingWaitAction.downloadInModels.title == "Download in Models",
      "presentation/never-begun: the action's button title is 'Download in Models'")
// The same value for an in-session (armed) never-begun wait:
// arming changes nothing — the model is downloaded in Models
// or not at all.
check(presentation(wait(gemmaBegun: false))?.actions == [.downloadInModels, .cancel]
      && presentation(wait(gemmaBegun: false))?.headline
        == "Next: a Rock song — the writing model isn't downloaded yet.",
      "presentation/never-begun (armed): identical value — a Create tap cannot improve on Models")

// 4. Build 17: the size in the detail is the ACTIVE writing
//    model's, passed in by the view model. Build 20: the active
//    model is the 1B on EVERY device again (the 270M experiment
//    ended — its output echoed the prompt's placeholders instead
//    of writing lyrics), so the iPhone surface now carries the
//    same "about 0.8 GB" as the default; the 270M's "about
//    0.2 GB" is no longer a label any surface presents for the
//    writing model. (The catalogue itself — GemmaBundle.current
//    == the 1B spec — is pinned in Tests/GemmaCatalogueTests.)
let phonePresentation = PendingWaitPresentation.make(
    styleName: "Rock", wait: wait(gemmaBegun: false, chainArmed: false),
    createReady: false, writingModelSizeLabel: "about 0.8 GB")
check(phonePresentation?.detail?.contains("about 0.8 GB") == true
      && phonePresentation?.detail?.contains("0.2 GB") == false,
      "presentation/never-begun (iPhone): detail carries the 1B size label (Build 20 — 270M reverted)")
check(neverBegun?.detail?.contains("about 0.8 GB") == true,
      "presentation/never-begun (default): detail carries the 1B size label")

// MARK: - Build 16: download summary derivation
//
// The Models screen's summary line: the ONE file being
// processed + its phase, derived from a multi-file snapshot's
// rows. The full list still exists behind "File details"; this
// is what the surface shows.

func summary(
    _ rows: [(String, String)],
    verifying: String? = nil,
    active: String? = nil
) -> DownloadSummary {
    DownloadSummary.derive(
        rows: rows.map { (name: $0.0, state: $0.1) },
        verifyingFileName: verifying, activeFileName: active)
}

let midDownload = summary([("config.json", "verified"),
                           ("model.safetensors", "downloading"),
                           ("tokenizer.json", "waiting")])
check(midDownload.currentFileName == "model.safetensors" && midDownload.phase == .downloading,
      "summary: the transferring file is current, phase downloading")
let drain = summary([("model.safetensors", "verifying"),
                     ("config.json", "verified")],
                    verifying: "model.safetensors")
check(drain.currentFileName == "model.safetensors" && drain.phase == .verifying,
      "summary: hash drain -> the file being verified is current, phase verifying")
let drainNoName = summary([("a.safetensors", "landed"),
                           ("b.safetensors", "verifying")])
check(drainNoName.currentFileName == "b.safetensors" && drainNoName.phase == .verifying,
      "summary: a verifying row is found even without the snapshot's verifying name")
let concurrent = summary([("landed.safetensors", "verifying"),
                          ("next.safetensors", "downloading")],
                         verifying: "landed.safetensors")
check(concurrent.currentFileName == "next.safetensors" && concurrent.phase == .downloading,
      "summary: a live transfer outranks a sibling's concurrent verification (verification is detail)")
let betweenFiles = summary([("a.safetensors", "partial"),
                            ("b.safetensors", "waiting")],
                           active: "a.safetensors")
check(betweenFiles.currentFileName == "a.safetensors" && betweenFiles.phase == .downloading,
      "summary: between row updates, the downloader's active file is the fallback")
let nothingRunning = summary([("a.safetensors", "waiting"),
                              ("b.safetensors", "waiting")])
check(nothingRunning.currentFileName == nil && nothingRunning.phase == nil,
      "summary: nothing in flight -> no current file invented")
check(summary([]).currentFileName == nil && summary([]).phase == nil,
      "summary: no files -> empty summary")

if failures > 0 {
    print("\n\(failures) FAILURE(S)")
    exit(1)
}
print("\nALL PASS")
