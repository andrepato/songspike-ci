import Foundation

// Build 11 host tests for the "Trust" logic: the device
// capability gate (P0.4), the Create block derivation (P0.1), the
// watchdog / hash-drain coordination (P0.3), the persisted create
// intent (P0.6) and the reported-source honesty rule (P0.5).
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

// MARK: - Device capability gate (P0.4)

check(DeviceCapability.evaluate(perAppLimitMB: 12_400) == .capable(preferredTier: .int8),
      "capability: 12.4 GB limit (iPad-class) → int8")
check(DeviceCapability.evaluate(perAppLimitMB: 7_000) == .capable(preferredTier: .int8),
      "capability: exactly the int8 floor → int8")
check(DeviceCapability.evaluate(perAppLimitMB: 6_999) == .capable(preferredTier: .int4),
      "capability: just under the int8 floor → int4")
check(DeviceCapability.evaluate(perAppLimitMB: 5_800) == .capable(preferredTier: .int4),
      "capability: exactly the int4 floor → int4")
check(DeviceCapability.evaluate(perAppLimitMB: 5_799) == .unsupported,
      "capability: just under the int4 floor → unsupported")
check(DeviceCapability.evaluate(perAppLimitMB: 2_400) == .unsupported,
      "capability: 2.4 GB limit (old/small device) → unsupported")
check(DeviceCapability.unsupported.isSupported == false
      && DeviceCapability.capable(preferredTier: .int4).isSupported,
      "capability: isSupported reflects the verdict")
check(DeviceCapability.capable(preferredTier: .int4).preferredTier == .int4
      && DeviceCapability.unsupported.preferredTier == nil,
      "capability: preferredTier exposed only when capable")

// MARK: - Create block derivation (P0.1)

check(CreateBlock.derive(isCreating: false, deviceSupported: true,
                         aceActive: false, aceValidating: false,
                         gemmaActive: false) == .none,
      "createBlock: idle + supported → none")
check(CreateBlock.derive(isCreating: true, deviceSupported: true,
                         aceActive: false, aceValidating: false,
                         gemmaActive: false) == .alreadyCreating,
      "createBlock: creating wins over everything")
check(CreateBlock.derive(isCreating: false, deviceSupported: false,
                         aceActive: true, aceValidating: false,
                         gemmaActive: false) == .deviceUnsupported,
      "createBlock: unsupported beats download states")
check(CreateBlock.derive(isCreating: false, deviceSupported: true,
                         aceActive: true, aceValidating: false,
                         gemmaActive: true) == .musicModelsBusy,
      "createBlock: ACE busy beats Gemma busy")
check(CreateBlock.derive(isCreating: false, deviceSupported: true,
                         aceActive: false, aceValidating: true,
                         gemmaActive: false) == .musicModelsBusy,
      "createBlock: ACE verification alone blocks as musicModelsBusy")
check(CreateBlock.derive(isCreating: false, deviceSupported: true,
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

if failures > 0 {
    print("\n\(failures) FAILURE(S)")
    exit(1)
}
print("\nALL PASS")
