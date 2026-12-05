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
