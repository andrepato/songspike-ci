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
        case "andrepato/ACE-Step-1.5-turbo-dit-4bit-conditions",
             "andrepato/ACE-Step-1.5-turbo-dit-4bit-decoder":
            // BUILD 29 — PENDING UPLOAD, DO NOT SHIP ON THIS PIN.
            // The split halves are built and verified locally
            // (dit-4bit/split/: conditions model.safetensors
            // 1,426,833,681 B sha256 d1066ad8…, decoder 980,483,999 B
            // sha256 60ddcde9…) but NOT yet on Hugging Face: no HF
            // write credential exists on this VM (André's token was
            // used transiently for Build 23 and deliberately not
            // stored). Upload with dit-4bit/upload_split.py, then pin
            // the two returned commit SHAs here. Until then these
            // repos resolve to "main", which does not exist — a
            // Build 29 with this comment still in place must not be
            // uploaded to TestFlight.
            return "main"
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
