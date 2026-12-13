import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Build 10: download sources for the same Hugging Face repo paths,
/// and the racing that picks between them. Ported from PersonaSpike's
/// device-proven implementation (André's standing fastest-source
/// requirement, 2026-11-26): huggingface.co's CDN anycasts to a
/// European edge from Switzerland; hf-mirror.com is the community
/// mirror and mirrors HF paths 1:1. The app races them with a real
/// sample download and downloads from whichever is measurably faster
/// on *this* device's *current* network — SongSpike previously took
/// huggingface.co direct at whatever speed that gave, which on
/// André's iPad was super slow.
///
/// Integrity is source-independent: whichever source wins, landed
/// files still pass the same pinned / HF-published SHA-256 checks
/// before they may count as downloaded (Builds 4/8/9 discipline).
enum DownloadSource: String, CaseIterable, Sendable {
    case huggingFace
    case hfMirror

    /// Host name, also the short UI label.
    var label: String {
        switch self {
        case .huggingFace: return "huggingface.co"
        case .hfMirror: return "hf-mirror.com"
        }
    }

    var host: String { label }

    /// A repo file, byte-identical on both sources (the mirror
    /// mirrors HF paths 1:1). Failable on purpose (Build 10 crash
    /// hardening): file names reach here from the HF plan API, and
    /// a name with characters a raw URL string cannot hold must
    /// surface as the caller's plain error, never as a force-unwrap
    /// trap mid-download. URLComponents percent-encodes the path;
    /// for the plain ASCII names these repos actually use, the
    /// resulting URL is identical to the old string construction.
    /// Build 10 (synthesis fix 9): every URL is pinned to a repo
    /// revision (`resolve/<commit>/…`) — an unpinned `main` URL
    /// means an upstream change guarantees a hash mismatch AFTER
    /// gigabytes have downloaded. The mirror serves the identical
    /// pinned paths.
    func fileURL(repoID: String, revision: String, file: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/\(repoID)/resolve/\(revision)/\(file)"
        return components.url
    }

    /// The blobs-API plan endpoint for a repo, pinned to the same
    /// revision — a run's plan fetch and its file downloads use the
    /// SAME chosen source AND revision.
    func planURL(repoID: String, revision: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/api/models/\(repoID)/revision/\(revision)"
        components.queryItems = [URLQueryItem(name: "blobs", value: "true")]
        return components.url
    }

    /// Which source a URL belongs to (nil for anything else). Used
    /// to recognise live tasks after a relaunch regardless of the
    /// source they were created from.
    static func source(for url: URL?) -> DownloadSource? {
        guard let host = url?.host else { return nil }
        return allCases.first { $0.host == host }
    }
}

/// The user's source preference: race automatically (the default),
/// or pin one source. Persisted in UserDefaults; changed from the
/// existing download UI area — no new screens.
enum DownloadSourcePreference: String, CaseIterable, Sendable {
    case auto
    case huggingFace
    case hfMirror

    var label: String {
        switch self {
        case .auto: return "Auto (fastest)"
        case .huggingFace: return "Hugging Face"
        case .hfMirror: return "Mirror (hf-mirror.com)"
        }
    }

    /// The pinned source, or nil in Auto (race decides).
    var forcedSource: DownloadSource? {
        switch self {
        case .auto: return nil
        case .huggingFace: return .huggingFace
        case .hfMirror: return .hfMirror
        }
    }
}

/// Outcome of one source race (or of applying a manual override).
struct SourceRaceResult: Sendable, Equatable {
    var source: DownloadSource
    /// Measured throughput of the winner in bytes/second;
    /// -1 = not measured (override with no prior measurement, or
    /// every probe failed and the default was kept).
    var bytesPerSecond: Double
    /// Per-source measurements (bytes/second, -1 = probe failed).
    /// Empty when an override short-circuited the race.
    var perSource: [DownloadSource: Double]

    static func formatSpeed(_ bytesPerSecond: Double) -> String {
        bytesPerSecond > 0
            ? String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
            : ""
    }

    var speedText: String { Self.formatSpeed(bytesPerSecond) }
}

/// The racer: probe, winner selection, persistence. All state lives
/// in UserDefaults (shared by both SongSpike downloaders — same
/// device, same network, one winner), so the UI can show the last
/// winner + measured speed across relaunches.
enum SourceRacer {
    static let preferenceKey = "downloadSourcePreference"
    static let winnerKey = "downloadSourceWinner"
    static let winnerSpeedKey = "downloadSourceWinnerSpeed"

    /// The probe downloads at most this many bytes per source
    /// (a ranged request for the first 8 MB of a large model file),
    /// time-boxed by the request timeout — short, and it never
    /// delays a run by more than the probes themselves.
    static let probeRangeBytes = 8_388_608
    static let probeTimeoutSeconds: TimeInterval = 20

    struct SampleFile: Sendable, Equatable {
        var repoID: String
        /// Pinned revision the probe downloads from (fix 9).
        var revision: String
        var name: String
        /// Planned byte size; -1 while unknown.
        var size: Int64
    }

    // MARK: - Preference + persisted winner

    static func preference() -> DownloadSourcePreference {
        UserDefaults.standard.string(forKey: preferenceKey)
            .flatMap(DownloadSourcePreference.init(rawValue:)) ?? .auto
    }

    static func setPreference(_ preference: DownloadSourcePreference) {
        UserDefaults.standard.set(preference.rawValue, forKey: preferenceKey)
    }

    static func persistedWinner() -> (source: DownloadSource, bytesPerSecond: Double)? {
        guard let raw = UserDefaults.standard.string(forKey: winnerKey),
              let source = DownloadSource(rawValue: raw) else {
            return nil
        }
        return (source, UserDefaults.standard.double(forKey: winnerSpeedKey))
    }

    /// The source a new task should use when no race has run yet in
    /// this process: the manual override, else the persisted race
    /// winner, else huggingface.co.
    static func activeSource() -> DownloadSource {
        preference().forcedSource ?? persistedWinner()?.source ?? .huggingFace
    }

    // MARK: - Pure decision logic (host-tested)

    /// Winner from measured throughputs: the fastest source wins;
    /// ties and all-failed keep huggingface.co (the first case).
    /// A failed probe measures -1, so an unreachable source is
    /// excluded by measurement, never by assumption.
    static func pickWinner(_ measured: [DownloadSource: Double]) -> DownloadSource {
        var winner: DownloadSource = .huggingFace
        var winnerSpeed = -Double.infinity
        for source in DownloadSource.allCases {
            let speed = measured[source] ?? -1
            if speed > winnerSpeed {
                winner = source
                winnerSpeed = speed
            }
        }
        return winner
    }

    /// Resume data is bound to the URL it was captured from: it may
    /// only resume a task on the SAME source. Nil provenance means
    /// pre-Build 10 data, which only ever came from huggingface.co.
    /// On a source switch the caller discards the stale data and
    /// starts the file fresh from the current source — completed,
    /// hash-verified files are never affected (the hash decides,
    /// not the source).
    static func canUseResume(resumeSourceRaw: String?, current: DownloadSource) -> Bool {
        let origin = resumeSourceRaw.flatMap(DownloadSource.init(rawValue:)) ?? .huggingFace
        return origin == current
    }

    /// The probe sample: the largest candidate, so the ranged
    /// request has a full sample range to measure. Nil when there
    /// is nothing to download.
    static func probeSample(from candidates: [SampleFile]) -> SampleFile? {
        candidates.max { $0.size < $1.size }
    }

    /// What the UI shows: the effective source right now, and the
    /// best known measured speed for it (-1 = unmeasured).
    static func displayState(
        runSource: DownloadSource?,
        lastRace: SourceRaceResult?
    ) -> (source: DownloadSource, bytesPerSecond: Double) {
        if let forced = preference().forcedSource {
            if let lastRace, lastRace.source == forced {
                return (forced, lastRace.bytesPerSecond)
            }
            if let winner = persistedWinner(), winner.source == forced {
                return (forced, winner.bytesPerSecond)
            }
            return (forced, -1)
        }
        // Build 11 (review A5): an UNMEASURED race (every probe
        // failed, winner kept by default) must not shadow a real
        // measurement from an earlier race — the Build 10 display
        // could replace a measured mirror win with "huggingface.co,
        // unmeasured" after one bad background-wake race.
        if let lastRace, lastRace.bytesPerSecond > 0 {
            return (lastRace.source, lastRace.bytesPerSecond)
        }
        if let runSource {
            if let winner = persistedWinner(), winner.source == runSource {
                return (runSource, winner.bytesPerSecond)
            }
            return (runSource, -1)
        }
        if let winner = persistedWinner() {
            return winner
        }
        if let lastRace {
            return (lastRace.source, lastRace.bytesPerSecond)
        }
        return (.huggingFace, -1)
    }

    /// Build 11 (P0.5 / review A4): the source the UI may REPORT —
    /// the source of the run's LIVE task when there is one. Build
    /// 10 reported the race state, so the UI could name the mirror
    /// while the bytes actually came from huggingface.co (tasks
    /// created before the race finished keep their creation
    /// source). A live task's own host is the truth; its speed is
    /// shown only when a measurement exists FOR THAT source.
    static func reportedSource(
        liveTaskSource: DownloadSource?,
        lastRace: SourceRaceResult?,
        runSource: DownloadSource?
    ) -> (source: DownloadSource, bytesPerSecond: Double) {
        if let liveTaskSource {
            if let lastRace, lastRace.source == liveTaskSource,
               lastRace.bytesPerSecond > 0 {
                return (liveTaskSource, lastRace.bytesPerSecond)
            }
            if let winner = persistedWinner(), winner.source == liveTaskSource,
               winner.bytesPerSecond > 0 {
                return (liveTaskSource, winner.bytesPerSecond)
            }
            return (liveTaskSource, -1)
        }
        return displayState(runSource: runSource, lastRace: lastRace)
    }

    // MARK: - Probing

    /// One source's real throughput: a ranged sample download of
    /// the first `probeRangeBytes` of a large model file, timed.
    /// Returns bytes/second, or -1 when the source did not deliver
    /// a usable sample (unreachable, error status, too few bytes).
    static func probe(url: URL) async -> Double {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-\(probeRangeBytes - 1)", forHTTPHeaderField: "Range")
        request.timeoutInterval = probeTimeoutSeconds
        let start = Date()
        let outcome: (data: Data, response: URLResponse)? =
            await withCheckedContinuation { continuation in
                URLSession.shared.dataTask(with: request) { data, response, _ in
                    if let data, let response {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(returning: nil)
                    }
                }.resume()
            }
        guard let outcome,
              let http = outcome.response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              outcome.data.count > 100_000 else {
            return -1
        }
        let seconds = max(0.05, Date().timeIntervalSince(start))
        return Double(outcome.data.count) / seconds
    }

    /// Race both sources against `sample` and persist the winner +
    /// its measured speed. With a manual override there is nothing
    /// to race: the pinned source wins and any earlier measurement
    /// of it is carried as the displayed speed.
    static func race(sample: SampleFile) async -> SourceRaceResult {
        if let forced = preference().forcedSource {
            let carried = persistedWinner()?.source == forced
                ? persistedWinner()?.bytesPerSecond ?? -1 : -1
            return SourceRaceResult(source: forced, bytesPerSecond: carried, perSource: [:])
        }
        var measured: [DownloadSource: Double] = [:]
        for source in DownloadSource.allCases {
            if let url = source.fileURL(repoID: sample.repoID, revision: sample.revision, file: sample.name) {
                measured[source] = await probe(url: url)
            } else {
                measured[source] = -1
            }
        }
        let winner = pickWinner(measured)
        let result = SourceRaceResult(
            source: winner,
            bytesPerSecond: measured[winner] ?? -1,
            perSource: measured)
        // Build 11 (review A5): persist ONLY a measured outcome.
        // Build 10 persisted even an all-failed race (winner =
        // huggingface.co at −1 by default), so one bad race —
        // e.g. probes attempted inside a short background wake —
        // overwrote a real earlier measurement with an unmeasured
        // default. An all-failed race now changes nothing on disk.
        if result.bytesPerSecond > 0 {
            UserDefaults.standard.set(winner.rawValue, forKey: winnerKey)
            UserDefaults.standard.set(result.bytesPerSecond, forKey: winnerSpeedKey)
            // Build 10 (download detail): persist BOTH sources'
            // measured probe speeds so the UI can show them side
            // by side, not just the winner's.
            for (source, speed) in measured where speed > 0 {
                UserDefaults.standard.set(speed, forKey: probeSpeedKey(for: source))
            }
        }
        return result
    }

    static let probeSpeedHFKey = "downloadProbeSpeedHF"
    static let probeSpeedMirrorKey = "downloadProbeSpeedMirror"

    static func probeSpeedKey(for source: DownloadSource) -> String {
        source == .huggingFace ? probeSpeedHFKey : probeSpeedMirrorKey
    }

    /// The last race's measured probe speed per source in
    /// bytes/second (-1 = never measured). Honest display only:
    /// these are the probe's numbers, not a bulk-throughput promise.
    static func probeSpeeds() -> (hf: Double, mirror: Double) {
        let defaults = UserDefaults.standard
        let hf = defaults.object(forKey: probeSpeedHFKey) as? Double ?? -1
        let mirror = defaults.object(forKey: probeSpeedMirrorKey) as? Double ?? -1
        return (hf, mirror)
    }
}

/// Build 26: degraded-source failover decisions — the pure logic
/// behind the bundle downloader's mid-run source re-evaluation.
///
/// Why this exists (André's Build 25 screenshot, 2026-12-13): a
/// fresh install's first run raced the sources, hf-mirror.com won
/// the probe at 2.3 MB/s — and then delivered the 2.6 GB turbo
/// file at a sustained 0.2 MB/s, "about 10.4 h left". Nothing in
/// Builds ≤25 could react: the race ran exactly once, at run
/// start; its probe is a ranged download of the FIRST
/// `probeRangeBytes` of a file — a burst sample that says nothing
/// about sustained bulk throughput; and the only mid-run health
/// check, the stall watchdog, fires on ZERO byte progress, which
/// a crawling source never produces. The run was pinned to a
/// one-off burst measurement for hours.
///
/// The policy here: while a file is in flight, the downloader
/// keeps a window of byte-counter samples; when the SUSTAINED
/// rate over that window is degraded — under an absolute floor,
/// or under a quarter of the speed the current source was chosen
/// at — it re-races (fresh probes, same `SourceRacer.race`), and
/// switches the run to the other source only when the fresh probe
/// beats the sustained rate by a wide margin. Gates (minimum task
/// age, minimum remaining bytes, cooldown, per-run attempt cap)
/// keep the mechanism from thrashing: switching costs the live
/// file's partial bytes (resume data is source-bound by design),
/// so it must be rare and clearly worth it. Completed,
/// hash-verified files are never affected — a switch changes
/// where FUTURE bytes come from, nothing already landed.
enum SourceFailover {
    /// How much history the sustained-rate window needs: samples
    /// must span at least this long inside `windowSeconds`.
    static let windowSeconds: TimeInterval = 120
    static let minimumSpanSeconds: TimeInterval = 60
    /// A file must have been in flight at least this long before
    /// its source can be judged — startup transients (TLS, CDN
    /// cache misses, task adoption) are not a verdict.
    static let minimumTaskAgeSeconds: TimeInterval = 120
    /// Below this sustained rate a multi-GB download is degraded
    /// by any measure: 0.5 MB/s needs ~3.5 h for 6 GB.
    static let absoluteFloorBytesPerSecond: Double = 500_000
    /// Also degraded: sustained delivery under this fraction of
    /// the speed the source was chosen at (its race probe).
    static let probeFraction: Double = 0.25
    /// The other source's FRESH probe must beat the sustained
    /// rate by at least this factor before the run switches —
    /// the switch discards the live file's partial progress, so
    /// a marginal win is not worth it.
    static let switchAdvantage: Double = 2.0
    /// Not worth switching when this little remains: the current
    /// file's restart cost would eat the gain.
    static let minimumRemainingBytes: Int64 = 256 * 1024 * 1024
    /// Minimum spacing between failover races in one run.
    static let cooldownSeconds: TimeInterval = 300
    /// Hard cap per run: after this many failover races the run
    /// keeps whatever source it has — the network is what it is,
    /// and repeated switching only burns partial files.
    static let maxAttemptsPerRun = 3

    /// The sustained transfer rate from (time, cumulative bytes)
    /// samples: oldest-to-newest delta across the samples inside
    /// the window ending at `now`. Nil when the samples inside
    /// the window span less than `minimumSpanSeconds` — not
    /// enough evidence to judge a source by.
    static func sustainedRate(
        samples: [(at: Date, bytes: Int64)], now: Date
    ) -> Double? {
        let windowStart = now.addingTimeInterval(-windowSeconds)
        let inside = samples.filter { $0.at >= windowStart && $0.at <= now }
        guard let first = inside.first, let last = inside.last,
              last.at.timeIntervalSince(first.at) >= minimumSpanSeconds,
              last.bytes > first.bytes else {
            return nil
        }
        return Double(last.bytes - first.bytes) / last.at.timeIntervalSince(first.at)
    }

    /// Degraded = delivering under the absolute floor, or under
    /// `probeFraction` of the speed this source was chosen at.
    /// An unknown probe speed (-1) disables the relative half —
    /// the absolute floor still applies.
    static func isDegraded(sustainedRate: Double, chosenProbeSpeed: Double) -> Bool {
        if sustainedRate < absoluteFloorBytesPerSecond { return true }
        if chosenProbeSpeed > 0
            && sustainedRate < probeFraction * chosenProbeSpeed { return true }
        return false
    }

    /// Whether a failover race may start now. All gates must
    /// hold: a live file old enough to judge, enough bytes left
    /// to repay a switch, no race already in flight, the per-run
    /// cap unspent, and the cooldown since the last race over.
    static func shouldEvaluate(
        now: Date,
        taskAgeSeconds: TimeInterval,
        remainingBytes: Int64,
        attemptsThisRun: Int,
        lastAttemptAt: Date?,
        evaluationInFlight: Bool
    ) -> Bool {
        guard !evaluationInFlight else { return false }
        guard taskAgeSeconds >= minimumTaskAgeSeconds else { return false }
        guard remainingBytes >= minimumRemainingBytes else { return false }
        guard attemptsThisRun < maxAttemptsPerRun else { return false }
        if let lastAttemptAt,
           now.timeIntervalSince(lastAttemptAt) < cooldownSeconds {
            return false
        }
        return true
    }

    /// Switch only to a DIFFERENT source whose fresh probe is a
    /// real measurement and beats the sustained rate by
    /// `switchAdvantage` or more.
    static func shouldSwitch(
        raceWinner: DownloadSource,
        current: DownloadSource,
        raceSpeed: Double,
        sustainedRate: Double
    ) -> Bool {
        guard raceWinner != current, raceSpeed > 0 else { return false }
        return raceSpeed >= switchAdvantage * sustainedRate
    }
}

/// Build 10: evidence when the previous process vanished during a
/// download. André's Build 9 report was "app silently crashes while
/// downloading" — no dialog, no error — and the Build 7 diagnostics
/// (MetricKit payloads, the killed-run row) only arm around
/// GENERATION runs, so a download-phase death left nothing behind.
///
/// Both downloaders now detect the interruption deterministically
/// from their persisted state at init (a run was marked active and
/// never reached a finish/stop path), record it here — one JSON
/// line per detection in `Documents/download-deaths.jsonl`, the
/// same Documents family as the MetricKit payloads, reachable via
/// file sharing — and surface it in the UI at launch. The wording
/// is honest: the state proves the process ended mid-download
/// (crash, jetsam, force-quit or system termination), not which
/// of those it was; MetricKit's payload, when iOS delivers one,
/// is what separates a trap from a jetsam.
enum DownloadDeathRecorder {
    static func record(downloader: String, detail: String) {
        guard let documents = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }
        let line: [String: Any] = [
            "date": ISO8601DateFormatter().string(from: Date()),
            "downloader": downloader,
            "detail": detail,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: line, options: [.sortedKeys]) else {
            return
        }
        let url = documents.appendingPathComponent("download-deaths.jsonl")
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.write(contentsOf: Data("\n".utf8))
        } else {
            var lineData = data
            lineData.append(Data("\n".utf8))
            try? lineData.write(to: url, options: [.atomic])
        }
    }
}

