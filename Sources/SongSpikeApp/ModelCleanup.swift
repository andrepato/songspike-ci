import Foundation

/// Build 25: catalogue-relative orphan cleanup — the storage
/// optimisation André asked for on 2026-12-13 ("Can you optimize
/// now the Space taken by the app — It should take less space
/// no?").
///
/// He was right. Build 23 switched the phone (int4) tier's turbo
/// from `mlx-community/ACE-Step-1.5-turbo-bf16` (≈4.79 GB on
/// disk) to `andrepato/ACE-Step-1.5-turbo-dit-4bit` (2.62 GB) —
/// but nothing ever deleted the old bundle, so a phone that had
/// downloaded both carried ≈7.4 GB of turbo alone. The same
/// pattern left the `gemma-3-270m-it-4bit` folder (≈190 MB)
/// behind when Build 20 removed the 270M from the catalogue
/// ("its files are left on disk untouched; nothing deletes
/// them" — GemmaBundle.swift), and the Build 9 writing model
/// `gemma-3-text-4b-it-4bit` (≈2.60 GB) behind when Build 10
/// replaced it with the 1B. The 4-bit switch was supposed to
/// make the app smaller; stale bundles ate the win.
///
/// THE RULE (deliberately narrow — this deletes user data's
/// neighbours, so it must be provably conservative):
///
///   - Only DIRECTORIES directly under Models/ are candidates.
///   - A directory is removed only when its name is one of the
///     folder names this app itself has EVER used (the known
///     set: both tiers' catalogues, the current Gemma, and the
///     historical Gemma folders) — an unknown or unrelated
///     folder is never selected, whatever it is.
///   - A directory in THIS device's tier catalogue (plus the
///     current Gemma folder) is always kept — computed from
///     this device's tier only, so the other tier's bundles on
///     THIS device are orphans, while the same folders on a
///     device of that tier are its catalogue and kept there.
///   - A directory in the protected set (folders a live
///     download run may be writing into right now) is never
///     selected. A persisted plan alone does NOT protect: a
///     stale plan's completed folders are exactly what this
///     cleanup exists to reclaim (Build 24's lesson).
///
/// Every removal is recorded (CleanupDiagnostics:
/// Documents/cleanup-diagnostics.jsonl + last-cleanup.json,
/// shareable from Create → Diagnostics) and surfaced in Models
/// — visible, never silent.
///
/// Pure Foundation, following the ModelBundles / GemmaBundle
/// extraction precedent, so the host tests exercise the real
/// selection logic (StorageCleanupTests).

/// One removed folder: its name and the bytes it held.
struct CleanupRemovedFolder: Codable, Equatable, Sendable {
    var name: String
    var bytes: Int64
}

/// One cleanup pass that removed at least one folder.
struct CleanupRecord: Codable, Equatable, Sendable {
    /// ISO-8601 timestamp of the pass.
    var date: String
    /// The tier whose catalogue the keep set was computed from.
    var tier: String
    var removed: [CleanupRemovedFolder]
    var totalBytes: Int64 { removed.reduce(0) { $0 + $1.bytes } }

    /// One line for the Models storage section.
    var oneLine: String {
        "Cleaned up \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))"
            + " of old models (\(removed.map(\.name).joined(separator: ", ")))"
    }

    /// The full record as plain text — the share file carries
    /// the same words.
    var detailText: String {
        var lines = [
            "When: \(date)",
            "Tier: \(tier)",
            "Removed \(removed.count) folder(s), "
                + ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
                + " reclaimed:",
        ]
        for folder in removed {
            lines.append("  - \(folder.name): "
                + ByteCountFormatter.string(fromByteCount: folder.bytes, countStyle: .file))
        }
        return lines.joined(separator: "\n")
    }
}

enum ModelCleanup {

    /// Gemma folders from retired catalogues — written by
    /// builds whose catalogues no longer name them:
    /// `gemma-3-text-4b-it-4bit` (Build 9's writing model,
    /// replaced by the 1B in Build 10) and
    /// `gemma-3-270m-it-4bit` (the phone writing model of
    /// Builds 17–19, removed from the catalogue in Build 20).
    static let historicalGemmaFolderNames: [String] = [
        "gemma-3-text-4b-it-4bit",
        "gemma-3-270m-it-4bit",
    ]

    /// ACE-Step folders from retired catalogues (Build 29):
    /// `ACE-Step-1.5-turbo-dit-4bit` — the phone tier's whole
    /// 4-bit turbo of Builds 23–28 (≈2.62 GB), replaced by the
    /// split conditions/decoder halves; and
    /// `ACE-Step-1.5-planner-1.7B-4bit` — the phone planner of
    /// Builds ≤28 (≈1.73 GB), replaced by the 0.6B lite planner.
    /// Without this list the Build 29 catalogue change would
    /// strand ≈4.35 GB on every phone that ever downloaded the
    /// old set: `knownFolderNames` is computed from the CURRENT
    /// catalogues, so a retired name drops out of the known set
    /// the moment the catalogue moves — the historical list is
    /// what keeps a retired folder selectable as an orphan (the
    /// Gemma precedent above, same reasoning).
    static let historicalACEFolderNames: [String] = [
        "ACE-Step-1.5-turbo-dit-4bit",
        "ACE-Step-1.5-planner-1.7B-4bit",
    ]

    /// Every folder name this app has ever written under
    /// Models/: both tiers' ACE-Step catalogues, the current
    /// Gemma folder, the historical Gemma folders, and the
    /// historical ACE-Step folders (Build 29). Anything
    /// outside this set is not ours to delete.
    static var knownFolderNames: Set<String> {
        var names = Set<String>()
        for tier in PlannerTier.allCases {
            for repo in ModelBundles.repos(for: tier) {
                names.insert(repo.folderName)
            }
        }
        names.insert(GemmaBundle.current.folderName)
        names.formUnion(historicalGemmaFolderNames)
        names.formUnion(historicalACEFolderNames)
        return names
    }

    /// The folders THIS device must keep: its own tier's
    /// catalogue plus the current writing model.
    static func keepFolderNames(for tier: PlannerTier) -> Set<String> {
        var names = Set(ModelBundles.repos(for: tier).map(\.folderName))
        names.insert(GemmaBundle.current.folderName)
        return names
    }

    /// The pure selection: which of the folders present on disk
    /// are orphans for this tier. Known, not kept, not
    /// protected — sorted so records and tests are stable.
    static func orphanFolderNames(
        existing: [String],
        tier: PlannerTier,
        protected: Set<String>
    ) -> [String] {
        let keep = keepFolderNames(for: tier)
        let known = knownFolderNames
        return existing
            .filter { known.contains($0) && !keep.contains($0) && !protected.contains($0) }
            .sorted()
    }

    /// Total bytes of a directory tree (files only, following
    /// no symlinks out — bundle folders are plain files).
    static func folderSize(at url: URL, fileManager: FileManager = .default) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(
                forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true, let size = values?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    /// One cleanup pass over `modelsDirectory`: scan, select,
    /// measure, remove. Returns the record when at least one
    /// folder was removed; nil when there was nothing to do (an
    /// empty pass writes no record — the log stays meaningful).
    /// A folder that fails to remove is skipped, never fatal.
    static func performCleanup(
        tier: PlannerTier,
        protected: Set<String>,
        modelsDirectory: URL = ModelBundles.modelsDirectory,
        fileManager: FileManager = .default,
        date: Date = Date()
    ) -> CleanupRecord? {
        let entries = (try? fileManager.contentsOfDirectory(
            at: modelsDirectory, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let existing = entries.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }.map(\.lastPathComponent)
        let orphans = orphanFolderNames(
            existing: existing, tier: tier, protected: protected)
        var removed: [CleanupRemovedFolder] = []
        for name in orphans {
            let url = modelsDirectory.appendingPathComponent(name, isDirectory: true)
            let bytes = folderSize(at: url, fileManager: fileManager)
            do {
                try fileManager.removeItem(at: url)
                removed.append(CleanupRemovedFolder(name: name, bytes: bytes))
            } catch {
                continue
            }
        }
        guard !removed.isEmpty else { return nil }
        return CleanupRecord(
            date: ISO8601DateFormatter().string(from: date),
            tier: tier.rawValue,
            removed: removed)
    }
}

/// The on-disk storage picture Models shows: one row per
/// catalogue bundle of this device's tier (plus the writing
/// model), and the true total of everything under Models/.
struct ModelStorageSummary: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var name: String
        var folderName: String
        var bytes: Int64
        var present: Bool
    }

    var entries: [Entry]
    /// Bytes of EVERYTHING under Models/ (catalogue folders,
    /// any leftover, the downloaders' state files) — the honest
    /// total, not just the catalogue's sum.
    var totalBytes: Int64

    static func measure(
        tier: PlannerTier,
        modelsDirectory: URL = ModelBundles.modelsDirectory,
        fileManager: FileManager = .default
    ) -> ModelStorageSummary {
        var entries: [Entry] = []
        for repo in ModelBundles.repos(for: tier) {
            let url = modelsDirectory.appendingPathComponent(
                repo.folderName, isDirectory: true)
            let present = fileManager.fileExists(atPath: url.path)
            entries.append(Entry(
                name: repo.displayName,
                folderName: repo.folderName,
                bytes: present ? ModelCleanup.folderSize(at: url, fileManager: fileManager) : 0,
                present: present))
        }
        let gemmaDirectory = modelsDirectory.appendingPathComponent(
            GemmaBundle.current.folderName, isDirectory: true)
        let gemmaPresent = fileManager.fileExists(atPath: gemmaDirectory.path)
        entries.append(Entry(
            name: "Writing model",
            folderName: GemmaBundle.current.folderName,
            bytes: gemmaPresent
                ? ModelCleanup.folderSize(at: gemmaDirectory, fileManager: fileManager) : 0,
            present: gemmaPresent))
        return ModelStorageSummary(
            entries: entries,
            totalBytes: ModelCleanup.folderSize(at: modelsDirectory, fileManager: fileManager))
    }
}

/// The cleanup record's persistence — the FailureDiagnostics
/// pattern: an append-only JSONL log plus a latest-record file,
/// both in Documents, both shareable from Diagnostics.
enum CleanupDiagnostics {
    static let logFileName = "cleanup-diagnostics.jsonl"
    static let latestFileName = "last-cleanup.json"

    static func record(_ record: CleanupRecord, documentsDirectory: URL) {
        guard let line = encode(record) else { return }
        let latestURL = documentsDirectory.appendingPathComponent(latestFileName)
        try? (line + "\n").write(to: latestURL, atomically: true, encoding: .utf8)
        let logURL = documentsDirectory.appendingPathComponent(logFileName)
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: logURL, options: [.atomic])
        }
    }

    /// The most recent cleanup, read back from disk — nil when
    /// no cleanup has ever removed anything.
    static func latest(documentsDirectory: URL) -> CleanupRecord? {
        let url = documentsDirectory.appendingPathComponent(latestFileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return decode(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func encode(_ record: CleanupRecord) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(record) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(_ text: String) -> CleanupRecord? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CleanupRecord.self, from: data)
    }
}
