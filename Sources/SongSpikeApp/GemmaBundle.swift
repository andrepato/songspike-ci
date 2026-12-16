import Foundation

/// Build 9: the Gemma songwriting model — an OPTIONAL, separate
/// download from the ACE-Step bundles, delivered to the same
/// background-download standard Build 8 set for the main bundles:
///
/// - a background URLSession with its own stable identifier
///   (`com.andrepato.songspike.gemma-downloads`), so transfers
///   continue while the app is backgrounded or terminated and are
///   re-adopted on the next launch;
/// - progress + resume state persisted to disk (state file
///   `Models/gemma-download-state.json`) as files land and as
///   resume data is captured;
/// - a storage pre-flight gate before the run starts (remaining
///   bytes vs the volume's available capacity, plus the same
///   512 MB safety margin as the bundle downloader);
/// - every file SHA-256-verified against the publisher's hash
///   before it may count as downloaded — the `.complete` marker is
///   written only when every file has landed AND verified;
/// - a stall watchdog (no byte progress for ~60 s cancels the task
///   into a visible stopped state, never a silent hang).
///
/// It is deliberately a separate session/state from
/// `ModelDownloader`: the ACE-Step path is proven across eight
/// builds and this feature must not be able to break it. The file
/// list, byte sizes and SHA-256 hashes below were verified live
/// against the Hugging Face API on 2026-11-29 (repo revision
/// 2d44e83dc9e80843d22fb941d3d699a0b1351aa6) — pinned in code, so a
/// silent upstream change fails the hash check instead of being
/// trusted.
///
/// Build 10: downloads race huggingface.co vs hf-mirror.com like
/// the bundle downloader (`DownloadSource.swift`) — the run starts
/// by probing both sources with a ranged sample of the weights
/// file, tasks are created from the measured winner (or the manual
/// override), the snapshot shows winner + measured speed, and
/// resume data is source-bound exactly as in `ModelDownloader`.
/// The pinned hashes below are verified regardless of source.
/// Build 10: the songwriting model became the SMALLEST Gemma text
/// model published as MLX 4-bit by mlx-community at the time —
/// `gemma-3-1b-it-4bit` (~772 MB total vs the 4B's 2.6 GB; André's
/// order: smaller download, less memory, doubly so on iPhone).
///
/// Build 17 (André's order, 2026-12-12: "add the smallest Gemma
/// model for writing on iPhone") made the catalogue PER-DEVICE:
/// iPhones got `gemma-3-270m-it-4bit` (~190 MB total), iPads
/// kept the 1B.
///
/// Build 20 (André's "Go" to the revert, 2026-12-12): the 270M
/// experiment is OVER. Its raw on-device output — seen in full
/// via Build 19's "What the model wrote" view — mostly echoed
/// the prompt's placeholders ("(four short lines)", "Four short
/// lines") instead of writing lyrics, repeated one refrain line,
/// and looped the same block until cut off; Build 18's failure
/// record had already pinned its failure to the parse sub-step
/// with the download 9/9 verified and memory fine. The 270M is
/// below the floor for songwriting. EVERY device now uses the
/// 1B — the proven writer — so the catalogue is a single spec
/// again. The 270M spec is deleted from the catalogue entirely:
/// a 270M folder already downloaded onto a phone (Builds 17–19)
/// is simply never referenced again — not by the downloader,
/// not by `isDownloaded`, not by storage accounting, and not by
/// the diagnostics file inventory (all of which read `current`).
/// Its files are left on disk untouched; nothing deletes them.
enum GemmaBundle {

    struct File: Sendable, Equatable {
        var name: String
        var size: Int64
        /// HF-published LFS SHA-256; nil for small non-LFS files
        /// (size check only, same as the bundle repos' metadata).
        var sha256: String?
        /// Plain-words label for the detailed download list.
        var label: String {
            if name == "model.safetensors" { return "Gemma weights" }
            if name.hasPrefix("tokenizer") || name == "special_tokens_map.json" {
                return "Tokenizer"
            }
            return "Model config"
        }
    }

    struct Spec: Sendable {
        var repoID: String
        var revision: String
        /// Human label used in the writing-run log.
        var displayName: String
        /// The model's folder under Models/ — also the repo's
        /// last path component for both specs.
        var folderName: String
        /// Plain-words size for setup / wait copy ("about 0.8 GB").
        var sizeLabel: String
        /// Short form for button/row labels ("≈ 0.8 GB").
        var sizeShortLabel: String
        /// Persisted download-state file name. The 1B keeps the
        /// historical name, so existing devices' state (iPads,
        /// and every pre-Build 17 install) is untouched. The
        /// 270M's own state file from Builds 17–19 is orphaned
        /// by Build 20 exactly like its model folder: never read
        /// again, never deleted.
        var stateFileName: String
        var files: [File]
        var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
    }

    /// The 1B — the writing model on EVERY device since
    /// Build 20 (and the pre-Build 17 default everywhere).
    static let writingSpec = Spec(
        repoID: "mlx-community/gemma-3-1b-it-4bit",
        revision: "2d44e83dc9e80843d22fb941d3d699a0b1351aa6",
        displayName: "Gemma 3 1B IT (MLX 4-bit)",
        folderName: "gemma-3-1b-it-4bit",
        sizeLabel: "about 0.8 GB",
        sizeShortLabel: "≈ 0.8 GB",
        stateFileName: "gemma-download-state.json",
        files: [
            File(name: "config.json", size: 1_098, sha256: nil),
            File(name: "added_tokens.json", size: 35, sha256: nil),
            File(name: "special_tokens_map.json", size: 662, sha256: nil),
            File(name: "model.safetensors.index.json", size: 50_542, sha256: nil),
            File(name: "tokenizer_config.json", size: 1_156_999, sha256: nil),
            File(name: "tokenizer.model", size: 4_689_074,
                 sha256: "1299c11d7cf632ef3b4e11937501358ada021bbdf7c47638d13c0ee982f2e79c"),
            File(name: "tokenizer.json", size: 33_384_568,
                 sha256: "4667f2089529e8e7657cfb6d1c19910ae71ff5f28aa7ab2ff2763330affad795"),
            File(name: "model.safetensors", size: 732_577_304,
                 sha256: "229f1dfe07d60d4af01e7b2e356b3d33f00c2c1c1b02394d7b3a70e6700405de"),
        ])

    /// The spec EVERY device uses (Build 20): the 1B, full
    /// stop. There is no per-device branch any more — the 270M
    /// phone spec was removed from the catalogue outright, so
    /// no code path can select it, and the songwriter's
    /// small-tier prompt branch went with it.
    static var current: Spec { writingSpec }

    // The active spec, forwarded — every existing call site
    // (downloader, songwriter, view model, views) reads these.
    static var repoID: String { current.repoID }
    static var revision: String { current.revision }
    static var displayName: String { current.displayName }
    static var sizeLabel: String { current.sizeLabel }
    static var sizeShortLabel: String { current.sizeShortLabel }
    static var files: [File] { current.files }

    static var totalBytes: Int64 { current.totalBytes }

    static var directory: URL {
        ModelBundles.modelsDirectory.appendingPathComponent(current.folderName, isDirectory: true)
    }

    /// Build 10: the file's URL on the given download source (the
    /// race winner / override) — the mirror serves identical paths.
    /// Failable like the underlying construction (Build 10 crash
    /// hardening): the pre-Build 10 code force-unwrapped a raw
    /// `URL(string:)` here; a nil now surfaces as the run's plain
    /// failure instead of a trap.
    static func downloadURL(for file: File, source: DownloadSource) -> URL? {
        source.fileURL(repoID: repoID, revision: revision, file: file.name)
    }

    /// Build 28: whether a persisted download-state entry's
    /// "completed + hash-verified" claim may be trusted for THIS
    /// catalogue. The state file (`stateFileName`) is shared
    /// across catalogue generations BY DESIGN (see Spec above),
    /// and Build 9's 4B catalogue had exactly these eight file
    /// NAMES with different sizes/hashes — so a state file
    /// completed under the 4B catalogue names every current file
    /// "complete" although the current folder is empty. A claim
    /// is trustworthy only when the file is on disk in the
    /// CURRENT folder at the CURRENT pinned size. (Files that
    /// are genuinely identical across catalogues — the tokenizer
    /// files share size AND hash — pass this check and are
    /// correctly trusted; the weights, config and index differ
    /// in size and fail it.) The downloader reconciles its
    /// persisted state through this check at init and never
    /// treats state alone as settled (GemmaDownloader.start
    /// also requires `isDownloaded` — the disk truth — before
    /// its settled early-return; the Build 24 stale-plan lesson,
    /// Gemma edition: André's iPad carried a completed 4B state
    /// file into Build 27, the 4B folder itself was reclaimed by
    /// Build 25's cleanup, and every tap on the writing model's
    /// Download button then no-opped against the stale state
    /// with no error — "download writing model button doesn't
    /// work", 2026-12-16.)
    static func settledEntryIsTrustworthy(diskSize: Int64?, file: File) -> Bool {
        diskSize == file.size
    }

    /// Downloaded = marker present AND the weights file is on disk
    /// at its verified size (the marker is only ever written after
    /// every hash has passed; the size re-check is belt and braces).
    static var isDownloaded: Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.appendingPathComponent(".complete").path) else {
            return false
        }
        let weights = directory.appendingPathComponent("model.safetensors")
        let size = (try? fm.attributesOfItem(atPath: weights.path))?[.size] as? Int64
        return size == files.last?.size
    }
}
