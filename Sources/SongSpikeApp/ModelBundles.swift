import Foundation

// Build 24: BundleRepo + ModelBundles extracted from
// ModelDownloader.swift (the Build 20 GemmaBundle precedent) so the
// catalogue compiles on the host — TierMemoryTests now exercises
// the REAL catalogue (coverage + path agreement), not a stand-in.
// Foundation-only by design: nothing here may grow a URLSession /
// UIKit dependency, or the host suites lose it again.

/// One Hugging Face bundle repo the engine loads. Every tier needs four:
/// the turbo DiT, one planner, the text encoder and the VAE
/// (ENGINE-NOTES.md, "Bundles").
struct BundleRepo: Sendable, Equatable {
    var repoID: String
    /// Approximate download size from the HF collection page. Kept for
    /// reference only — progress display uses the real byte sizes from
    /// the HF blobs API, never this estimate.
    var approxMegabytes: Double

    /// Local folder name = last path component of the repo ID.
    /// Verified 2026-11-16 against the engine source: the pipeline
    /// never looks bundles up by folder name — the adapter passes
    /// explicit per-bundle URLs (see MLXACEStepEngine), so the
    /// downloader's repo-name folders are fine as-is, including the
    /// text encoder, whose engine-side converter name
    /// (`Qwen3-Embedding-0.6B-bf16`) differs from its repo name.
    var folderName: String {
        repoID.split(separator: "/").last.map(String.init) ?? repoID
    }

    /// Build 10 (synthesis fix 9): the pinned HF revision every
    /// download URL for this repo uses.
    var revision: String { ModelBundles.revision(for: repoID) }

    /// Plain-words label for the download UI ("what is downloading").
    var displayName: String {
        // Build 29: the split halves are labelled as halves — both
        // contain "turbo", so these cases precede the generic one.
        if repoID.contains("turbo-dit-4bit-conditions") { return "Turbo model (conditions)" }
        if repoID.contains("turbo-dit-4bit-decoder") { return "Turbo model (decoder)" }
        if repoID.contains("turbo") { return "Turbo model" }
        if repoID.contains("planner") { return "Planner" }
        if repoID.contains("text-encoder") { return "Text encoder" }
        if repoID.contains("vae") { return "VAE" }
        return folderName
    }
}

enum ModelBundles {
    /// Build 10 (synthesis fix 9): pinned revisions for every
    /// bundle repo, verified live against the HF API on
    /// 2026-11-29. Downloads and plan fetches use
    /// `resolve/<revision>/…` — never a moving `main`.
    static func revision(for repoID: String) -> String {
        switch repoID {
        case "mlx-community/ACE-Step-1.5-turbo-bf16":
            return "017ae1ba083087d8ac3770d0b7d9e30fe9fc1081"
        case "andrepato/ACE-Step-1.5-turbo-dit-4bit":
            // Build 23: our pre-quantised 4-bit DiT, uploaded
            // 2026-12-13; blobs verified live against the staged
            // bundle at this revision (model.safetensors
            // 2,617,333,955 B, sha256 f482564d…a4081fa).
            return "93d7a28d274f8638435a94bceeec8470dd88839b"
        case "mlx-community/ACE-Step-1.5-planner-1.7B-8bit":
            return "1589858f8a022a81adeb37b19fe67e489dd54f32"
        case "mlx-community/ACE-Step-1.5-planner-1.7B-4bit":
            return "a952692042badfc224f41e07769e204c425c58a4"
        case "mlx-community/ACE-Step-1.5-planner-0.6B-bf16":
            // Build 29: the phone tier's lite planner; HEAD verified
            // live against the HF API on 2026-12-17 (model.safetensors
            // 1,325,804,056 B, config.json carries NO quantization
            // block — bf16, loaded as gated).
            return "a79448e90aac930467b2626d694f18d7eef73d64"
        case "andrepato/ACE-Step-1.5-turbo-dit-4bit-conditions":
            // Build 29: the conditions half of the split 4-bit DiT,
            // uploaded 2026-12-17 via the custom.huggingface
            // connector; blobs verified live against the staged
            // bundle at this revision (model.safetensors
            // 1,426,833,681 B, sha256 d1066ad8…a622fd).
            return "31d2bb44442cf00a43563143280852c7b97c3187"
        case "andrepato/ACE-Step-1.5-turbo-dit-4bit-decoder":
            // Build 29: the decoder half of the split 4-bit DiT,
            // uploaded 2026-12-17 via the custom.huggingface
            // connector; blobs verified live against the staged
            // bundle at this revision (model.safetensors
            // 980,483,999 B, sha256 60ddcde9…56b90).
            return "40f06a1082447e0aaebb851c5548e1f71ff233b8"
        case "mlx-community/ACE-Step-1.5-text-encoder-bf16":
            return "e765a284adc856556bc66b4f58cbec11ef088e3d"
        case "mlx-community/ACE-Step-1.5-vae-fp32":
            return "6c44ae6694bf4611f1bf3f5a495f59ab20b8172a"
        default:
            return "main"
        }
    }

    static func repos(for tier: PlannerTier) -> [BundleRepo] {
        // Build 23: the turbo repo is per-tier — int8 keeps the
        // upstream bf16 turbo; int4 downloads our pre-quantised
        // 4-bit DiT (2,617 MB instead of 4,788 MB: the decoder
        // Linears drop 3,020 MB → 849 MB; the encoder / FSQ /
        // non-layer remainder stays bf16, exactly as the
        // engine's own quantizeDiT predicate leaves it).
        // Build 29: the DiT entries now come from the tier's
        // `ditRepoIDs` — int8's one whole bundle, or int4's two
        // split halves (conditions 1,427 MB + decoder 980 MB,
        // never resident together). The planner entry follows the
        // tier too: int4's is now the 0.6B lite (≈1,380 MB with
        // its tokenizer files).
        var repos = tier.ditRepoIDs.map { repoID in
            BundleRepo(repoID: repoID, approxMegabytes: approxMegabytes(forDiTRepo: repoID, tier: tier))
        }
        repos.append(BundleRepo(repoID: tier.plannerRepoID, approxMegabytes: tier == .int8 ? 2_400 : 1_380))
        repos.append(BundleRepo(repoID: "mlx-community/ACE-Step-1.5-text-encoder-bf16", approxMegabytes: 1_100))
        repos.append(BundleRepo(repoID: "mlx-community/ACE-Step-1.5-vae-fp32", approxMegabytes: 600))
        return repos
    }

    /// Reference download sizes for the DiT repos (display only —
    /// progress uses the HF blobs API, never these).
    private static func approxMegabytes(forDiTRepo repoID: String, tier: PlannerTier) -> Double {
        switch repoID {
        case PlannerTier.ditConditionsRepoID: return 1_427
        case PlannerTier.ditDecoderRepoID: return 980
        default: return tier == .int8 ? 4_500 : 2_617
        }
    }

    /// Application Support/Models — the `bundlesDirectory` handed to the
    /// engine adapter. One subfolder per repo; both tiers share the
    /// text-encoder / VAE folders, while planners and (Build 23) the
    /// turbo bundles sit side by side per tier.
    /// The adapter resolves the four per-bundle URLs from this root
    /// (verified against the engine source 2026-11-16).
    static var modelsDirectory: URL {
        // Build 10 crash hardening: was a bare `[0]` subscript on
        // the FileManager URL list — non-empty on any real iOS
        // install, but a trap is the wrong failure mode for a
        // download-path accessor used by every bundle operation.
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Models", isDirectory: true)
    }

    static func repoDirectory(_ repo: BundleRepo) -> URL {
        modelsDirectory.appendingPathComponent(repo.folderName, isDirectory: true)
    }

    static func isDownloaded(_ repo: BundleRepo) -> Bool {
        FileManager.default.fileExists(
            atPath: repoDirectory(repo).appendingPathComponent(".complete").path
        )
    }

    static func isTierReady(_ tier: PlannerTier) -> Bool {
        repos(for: tier).allSatisfy(isDownloaded)
    }

    /// Build 24: true when a persisted download plan's repo set
    /// covers every repo this tier's catalogue requires. Pure (no
    /// disk, no downloader state) so the host tests pin it directly.
    ///
    /// Why it exists: Build 23 changed the int4 catalogue (turbo →
    /// andrepato/ACE-Step-1.5-turbo-dit-4bit), but a plan persisted
    /// by Build ≤22 still lists the old repo set — every file in it
    /// complete. Counting files over the plan alone therefore
    /// reported the tier "complete" while a catalogue repo had
    /// never been downloaded, and a run died mid-run on the missing
    /// bundle. Coverage is the missing half of completeness: a plan
    /// that does not name every catalogue repo cannot be complete,
    /// whatever its file counts say.
    static func planCoversCatalogue(plannedRepoIDs: [String], for tier: PlannerTier) -> Bool {
        repos(for: tier).allSatisfy { plannedRepoIDs.contains($0.repoID) }
    }
}


// MARK: - Persistent download state (moved from ModelDownloader.swift, Build 30)
//
// Build 30: DownloadStateFile / TierDownloadState / RepoDownloadState /
// FileDownloadState live here now — Foundation-only, like the
// catalogue — so the pure plan logic below compiles on the host and
// TierMemoryTests pins the REAL reconciliation (the Build 24
// extraction pattern; through Build 29 the structs sat in
// ModelDownloader.swift, which the host suites cannot compile).

// MARK: - Persistent download state

/// On-disk record of tier downloads, kept in Application Support next to
/// the bundles (`Models/download-state.json`) so a download survives
/// the app being backgrounded, terminated or relaunched. Written when
/// the plan is built, as files complete, and whenever resume data is
/// captured. The per-repo `.complete` markers keep their Build 1
/// meaning and are written from this state.
///
/// Build 3 keeps this format byte-compatible with Build 2 — André's
/// on-device state (turbo repo complete, planner part-done) is read
/// as-is, nothing already downloaded is fetched again. Build 4 adds
/// per-file integrity fields (expected SHA-256, hash-verified flag,
/// validation failure count) via a manual decoder that defaults
/// missing keys, so Build 2/3 state still loads unchanged.
struct DownloadStateFile: Codable, Sendable {
    /// Tier of the most recently started download — the one `restore()`
    /// auto-resumes on launch.
    var activeTier: String?
    var tiers: [String: TierDownloadState] = [:]
}

struct TierDownloadState: Codable, Sendable {
    var repos: [RepoDownloadState] = []
}

struct RepoDownloadState: Codable, Sendable {
    var repoID: String
    var files: [FileDownloadState] = []
}

struct FileDownloadState: Codable, Sendable {
    var name: String
    /// Real byte size from the HF blobs API; -1 while unknown.
    var size: Int64 = -1
    var completed: Bool = false
    var bytesDownloaded: Int64 = 0
    /// Resume data captured when the file's task was cancelled or
    /// failed (base64 in the JSON via Data's default Codable). A file
    /// with resume data resumes mid-file; without it, it restarts.
    var resumeData: Data?
    /// Build 10: the download source (DownloadSource rawValue) of
    /// the most recent task created for this file. Resume data is
    /// bound to its source's URL, so on a source switch the stale
    /// data is discarded and the file restarts from the current
    /// source (`SourceRacer.canUseResume`). Nil = pre-Build 10
    /// state, whose tasks only ever came from huggingface.co.
    var downloadSource: String? = nil
    /// Build 8: the file has landed on disk and passed the size and
    /// structural (safetensors header) checks, but its SHA-256 has
    /// NOT been verified yet. The completion path defers the hash so
    /// creating the NEXT file's background task is never blocked
    /// behind hashing gigabytes — critical when the completion is
    /// delivered in a short background relaunch wake. A pending file
    /// is skipped by the run's advance logic (its bytes are on disk)
    /// but is NOT complete: no `.complete` marker, not usable for
    /// generation, until the deferred validation marks it complete
    /// (or deletes and re-downloads it on a hash mismatch).
    var landedPendingValidation: Bool = false
    /// Expected SHA-256 from the HF blobs API (`lfs.sha256`), present
    /// for every LFS file in these repos — all the safetensors carry
    /// one (Build 4). Nil for small non-LFS files and for state
    /// written before the plan was refreshed by Build 4.
    var sha256: String? = nil
    /// The on-disk copy passed SHA-256 verification against `sha256`.
    /// Reset whenever the file is (re)downloaded or invalidated, so a
    /// file is hash-verified exactly once per landed copy.
    var hashVerified: Bool = false
    /// Times this file failed integrity validation (repair scan or
    /// the completion path). At 2 the automatic repair stops and the
    /// file waits for the manual Repair action, so a persistently
    /// bad download cannot loop forever.
    var integrityFailures: Int = 0

    // Manual Codable: the synthesized decoder throws on missing keys
    // even for properties with defaults, which would make Build 2/3
    // state files (no sha256 / hashVerified / integrityFailures)
    // unreadable. Every field decodes as decodeIfPresent with the
    // same defaults, so old state loads unchanged and good files are
    // never re-downloaded.
    private enum CodingKeys: String, CodingKey {
        case name, size, completed, bytesDownloaded, resumeData
        case sha256, hashVerified, integrityFailures
        case landedPendingValidation
        case downloadSource
    }

    init(name: String, size: Int64 = -1) {
        self.name = name
        self.size = size
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        size = try container.decodeIfPresent(Int64.self, forKey: .size) ?? -1
        completed = try container.decodeIfPresent(Bool.self, forKey: .completed) ?? false
        bytesDownloaded = try container.decodeIfPresent(Int64.self, forKey: .bytesDownloaded) ?? 0
        resumeData = try container.decodeIfPresent(Data.self, forKey: .resumeData)
        sha256 = try container.decodeIfPresent(String.self, forKey: .sha256)
        hashVerified = try container.decodeIfPresent(Bool.self, forKey: .hashVerified) ?? false
        integrityFailures = try container.decodeIfPresent(Int.self, forKey: .integrityFailures) ?? 0
        landedPendingValidation = try container.decodeIfPresent(Bool.self, forKey: .landedPendingValidation) ?? false
        downloadSource = try container.decodeIfPresent(String.self, forKey: .downloadSource)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(size, forKey: .size)
        try container.encode(completed, forKey: .completed)
        try container.encode(bytesDownloaded, forKey: .bytesDownloaded)
        try container.encodeIfPresent(resumeData, forKey: .resumeData)
        try container.encodeIfPresent(sha256, forKey: .sha256)
        try container.encode(hashVerified, forKey: .hashVerified)
        try container.encode(integrityFailures, forKey: .integrityFailures)
        try container.encode(landedPendingValidation, forKey: .landedPendingValidation)
        try container.encodeIfPresent(downloadSource, forKey: .downloadSource)
    }
}

// MARK: - Plan reconciliation and pure plan reads (Build 30)

extension ModelBundles {
    /// Build 30: the persisted plan, pruned to the tier's current
    /// catalogue — entries for repos the catalogue has retired are
    /// dropped; entries for catalogue repos are kept exactly as
    /// persisted (completed flags, resume data, hashes). Missing
    /// catalogue repos are NOT invented: only a plan build (which
    /// fetches the real file lists) may add a repo. Pure, so the
    /// host tests pin André's exact Build 29 state against it.
    ///
    /// Why: Build 24 made the completeness VERDICT catalogue-
    /// relative but nothing reconciled the plan's CONTENTS. When
    /// Build 29 retired the whole-bundle turbo + 1.7B planner,
    /// ModelCleanup deleted their folders while the plan still
    /// listed their 20 files as completed; the repair scan then
    /// invalidated them and started a repair run whose advance —
    /// catalogue-iterating — could never begin any of them, so
    /// the run idled in .downloading forever. With the plan pruned
    /// at load, the scan, the snapshot totals, the space gate and
    /// the advance all read the same reconciled plan, and the
    /// cleanup-vs-scan ordering stops mattering.
    static func reconciledPlan(_ plan: TierDownloadState, for tier: PlannerTier) -> TierDownloadState {
        let catalogue = Set(repos(for: tier).map(\.repoID))
        var reconciled = plan
        reconciled.repos = plan.repos.filter { catalogue.contains($0.repoID) }
        return reconciled
    }

    /// The next incomplete (repoID, fileName) in catalogue order —
    /// the pure core of the downloader's advance. Landed-pending-
    /// validation files are skipped: their bytes are on disk and
    /// only their deferred hash settles them. Iterates the
    /// CATALOGUE (never the plan's own repo list), so a stale plan
    /// entry can never be picked — the Build 29 wedge shape.
    static func nextIncompleteFile(
        in plan: TierDownloadState, for tier: PlannerTier
    ) -> (repoID: String, fileName: String)? {
        for repo in repos(for: tier) {
            guard let repoState = plan.repos.first(where: { $0.repoID == repo.repoID })
            else { continue }
            if let file = repoState.files.first(where: {
                !$0.completed && !$0.landedPendingValidation
            }) {
                return (repo.repoID, file.name)
            }
        }
        return nil
    }

    /// True while any landed file (in a catalogue repo) still
    /// awaits its deferred hash validation. A run must not finish
    /// while this holds — the pending files are not complete yet.
    static func planHasPendingValidation(_ plan: TierDownloadState, for tier: PlannerTier) -> Bool {
        for repo in repos(for: tier) {
            guard let repoState = plan.repos.first(where: { $0.repoID == repo.repoID })
            else { continue }
            if repoState.files.contains(where: { $0.landedPendingValidation }) {
                return true
            }
        }
        return false
    }

    /// Bytes still to fetch for the tier: sum over incomplete
    /// files of (size − already downloaded), over CATALOGUE repos
    /// only — a retired repo's files are never budgeted again,
    /// even in a plan that has not been pruned yet (the space
    /// gate's phantom 4.35 GB in the Build 29 wedge). Files with
    /// unknown size count as 0 (in practice only tiny metadata
    /// lacks a blobs-API size).
    static func remainingBytes(in plan: TierDownloadState, for tier: PlannerTier) -> Int64 {
        var remaining: Int64 = 0
        for repo in repos(for: tier) {
            guard let repoState = plan.repos.first(where: { $0.repoID == repo.repoID })
            else { continue }
            for file in repoState.files where !file.completed && file.size > 0 {
                remaining += max(0, file.size - file.bytesDownloaded)
            }
        }
        return remaining
    }
}
