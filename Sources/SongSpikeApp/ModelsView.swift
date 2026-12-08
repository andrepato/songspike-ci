import SwiftUI

/// Build 15 (per-screen redesign): the Models tab, organised
/// around its one job — "are my models ready, and if not,
/// what's happening?" — in the order a user thinks about it:
/// status first, the two model entries with their states and
/// in-progress detail second, the one setting (download
/// source) last. Design language from RenderSpike's ModelsView:
/// a List of entries, one Section per model with the entry's
/// name as the header and a plain-language blurb as the footer;
/// inside an entry, a status line in RenderSpike's idiom (green
/// "Ready" with a filled check, blue in-progress, red failure),
/// per-file progress while work runs, and Label buttons for the
/// entry's actions. The writing model (Gemma) is a first-class
/// entry here — Builds 12–14 kept it as a footnote line under
/// the music bundles, where it could contradict the parked-song
/// message above it (André's 2026-12-08 screenshot); its state
/// text now defers to the ONE shared pending-wait presentation
/// (PendingWaitPresentation) whenever a parked song is waiting
/// on it.
struct ModelsView: View {
    @EnvironmentObject private var viewModel: GenerationViewModel

    var body: some View {
        NavigationStack {
            List {
                Section {
                    WarningsBanner()
                    // Build 14: an in-progress run / parked
                    // intent is visible HERE too — this tab
                    // never shows a bare "Bundles ready" while
                    // a song is being made (crash review #1).
                    // Build 15: the banner renders the shared
                    // presentation, actions included.
                    RunStatusBanner()
                    if PreflightWarnings.freeDiskBytes() >= 0 {
                        HStack {
                            Label("Free storage", systemImage: "internaldrive")
                            Spacer()
                            Text(Format.bytes(PreflightWarnings.freeDiskBytes()))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if viewModel.needsSetupIntro {
                    setupIntroSection
                }
                musicModelsSection
                writingModelSection
                sourceSection
            }
            .navigationTitle("Models")
        }
    }

    // MARK: - Setup intro

    /// Build 12 (P1 first-launch honesty): ONE screen, before any
    /// download, stating what the app needs — sizes, minutes per
    /// song, the app-open contract, the offline promise — with the
    /// download starting only from this section's explicit tap.
    /// No surprise walls after commitment (review O7). On a
    /// capability-unsupported device the refusal stands here
    /// instead of a download offer (Build 11 gate, coordinated).
    /// It sits above the entries because for a fresh install it
    /// IS the answer to this screen's question.
    private var setupIntroSection: some View {
        Section {
            Text("SongSpike writes and performs songs entirely on this device — "
                + "nothing is uploaded, and after setup everything works offline.")
                .font(.footnote)
            Text("• Music models: a one-time download of about 9 GB"
                + (viewModel.capability.preferredTier == .int4
                    ? " (this device uses the smaller int4 planner, picked for its memory size)."
                    : "."))
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("• Writing model (Gemma): a further download of about 0.8 GB, "
                + "taken when you first tap Create a song.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("• Each song then takes a few minutes to make, with the app open.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if !viewModel.capability.isSupported {
                Text(viewModel.capabilityMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            } else {
                Button {
                    viewModel.acknowledgeSetupAndDownload()
                } label: {
                    Label("Download the music models", systemImage: "arrow.down.circle")
                }
            }
        } header: {
            Text("Before the first song")
        }
    }

    // MARK: - Music models entry

    /// The ACE-Step bundle as a model entry: status line first,
    /// then the entry's action or its in-progress detail.
    private var musicModelsSection: some View {
        Section {
            if let corrupt = viewModel.corruptFileName {
                // Build 4: a corrupt model file is named, with a
                // one-file repair — never a cryptic load error.
                Text("A model file looks corrupted: \(corrupt)")
                    .font(.footnote)
                    .foregroundStyle(.red)
                Text("Repair re-downloads just that file.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    viewModel.repairCorruptFile()
                } label: {
                    Label("Repair", systemImage: "wrench.and.screwdriver")
                }
            } else if viewModel.modelsReady {
                // RenderSpike's ready idiom: green filled check.
                // Build 12 (P1): "ready" and "verifying" are
                // different truths — while the launch/repair
                // scan is checking the ready files, a second
                // line says so instead of a bare ready.
                Label("Ready (\(viewModel.tier.rawValue) tier)",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if viewModel.downloadSnapshot.isValidating {
                    Text("Verifying files — checking the downloaded files' integrity…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if viewModel.showDownloadProgress {
                downloadProgress
            } else if !viewModel.capability.isSupported {
                // Build 11 (P0.4): on a device that cannot run
                // generation there is no Download button to tap
                // into a dead end — the refusal stands here.
                Text(viewModel.capabilityMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    viewModel.downloadModels()
                } label: {
                    Label("Download (≈ 8 GB)", systemImage: "arrow.down.circle")
                }
            }
        } header: {
            Text("Music models")
        } footer: {
            Text("The ACE-Step music models — planner, text encoder and sound decoder. SongSpike performs every song with these, entirely on this device; each file is hash-verified before it is used.")
        }
    }

    // MARK: - Writing model entry

    /// Build 15: Gemma as a first-class model entry, with the
    /// same status idiom as the music models. When a parked
    /// song is waiting on THIS entry, the entry's words are the
    /// shared presentation's (the banner at the top of this
    /// screen carries the same value, actions included) — the
    /// entry never composes a competing account of the wait.
    private var writingModelSection: some View {
        Section {
            if viewModel.gemmaReady {
                Label("Ready", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if viewModel.gemmaSnapshot.isActive {
                VStack(alignment: .leading, spacing: 4) {
                    Text(viewModel.gemmaSnapshot.status == .validating
                            ? "Verifying" : "Downloading")
                        .font(.caption)
                        .foregroundStyle(.blue)
                    ProgressView(value: viewModel.gemmaSnapshot.overallFraction)
                    Text("\(Int(viewModel.gemmaSnapshot.overallFraction * 100))% — "
                        + "\(Format.bytes(viewModel.gemmaSnapshot.bytesDownloaded)) of \(Format.bytes(viewModel.gemmaSnapshot.bytesTotal))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if case .failed(let message) = viewModel.gemmaSnapshot.status {
                Text("Download stopped: \(message)")
                    .font(.footnote)
                    .foregroundStyle(.red)
                if viewModel.pendingWait?.blocker != .gemma {
                    // No parked song is waiting on this entry, so
                    // the entry carries its own Resume. When one
                    // IS waiting, the shared presentation in the
                    // banner above owns the action set — one
                    // Resume per state per screen, never two.
                    Button {
                        viewModel.resumeGemmaDownload()
                    } label: {
                        Label("Resume download", systemImage: "arrow.clockwise")
                    }
                }
            } else if case .insufficientSpace = viewModel.gemmaSnapshot.status {
                Text("Not enough free space to download it — free up space, then tap Create a song to try again.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Text("Not downloaded yet (≈ 0.8 GB)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let presentation = viewModel.pendingPresentation,
                   viewModel.pendingWait?.blocker == .gemma,
                   let detail = presentation.detail {
                    // A parked song is waiting on this download:
                    // the entry says what the shared presentation
                    // says — nothing of its own.
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if viewModel.pendingCreateStyle != nil {
                    Text("It downloads when your song is made — the music models come first.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("It downloads when you first tap Create a song.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Writing model")
        } footer: {
            Text("Gemma writes each song's title and lyrics on this device, then unloads before the music models perform it — the two are never in memory at once.")
        }
    }

    // MARK: - Download source (the screen's one setting, last)

    /// Build 10: fastest-source racing — Auto measures both
    /// sources on this device and downloads from the winner; or
    /// pin a source. Applies to the next file downloaded.
    /// RenderSpike puts this in Models as a segmented picker
    /// with the explanation in the section footer; Build 15
    /// follows that (Builds 12–14 used a menu picker row).
    private var sourceSection: some View {
        Section {
            Picker("Download source", selection: $viewModel.sourcePreference) {
                ForEach(DownloadSourcePreference.allCases, id: \.self) { preference in
                    Text(preference.label).tag(preference)
                }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Download source")
        } footer: {
            Text("Auto measures huggingface.co against its mirror hf-mirror.com when a download starts and uses the faster one on this network. A pinned source applies from the next file; a download already running keeps its source. Every file is hash-verified after download, whichever source it came from.")
        }
    }

    // MARK: - Music-model download detail

    /// Live download feedback for the music models, presented
    /// the way RenderSpike presents an active download: a status
    /// headline that follows the snapshot's truth (downloading
    /// only while a transfer runs — a stopped run shows paused /
    /// failed / not-enough-space with its reason and a Resume,
    /// never two states at once), then progress, then the
    /// per-file detail block (live speed + ETA, both probe
    /// speeds, the file being verified, one row per file).
    private var downloadProgress: some View {
        let snapshot = viewModel.downloadSnapshot
        return VStack(alignment: .leading, spacing: 6) {
            if case .insufficientSpace(let needed, let available) = snapshot.status {
                Text("Not enough free space")
                    .font(.headline)
                Text("This download needs \(Format.bytes(needed)) more, "
                    + "but only \(Format.bytes(available)) is free. "
                    + "Free up space, then try again.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if case .failed(let message) = snapshot.status {
                Text("Download stopped")
                    .font(.headline)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if snapshot.status == .paused {
                Text("Download paused")
                    .font(.headline)
            } else if snapshot.status == .complete {
                Text("Download complete")
                    .font(.headline)
            } else if snapshot.isValidating {
                // Build 12 (P1 verification-state fix): the final
                // hash drain is its OWN headline — never generic
                // downloading, never the plain download button
                // (review A11's remaining surface).
                Text("Verifying — almost done")
                    .font(.headline)
            } else if snapshot.status == .downloading, let repairFile = snapshot.repairFileName {
                // Build 4: a re-download triggered by the repair
                // scan is headlined as what it is.
                Text("Repairing: re-downloading \(repairFile)")
                    .font(.headline)
            } else if let repoLabel = snapshot.repoLabel {
                Text("Downloading: \(repoLabel)")
                    .font(.headline)
            } else {
                Text("Downloading bundles…")
                    .font(.headline)
            }
            if snapshot.status == .downloading, let fileName = snapshot.fileName {
                Text(fileName)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                ProgressView(value: snapshot.fileFraction)
            }
            ProgressView(value: snapshot.overallFraction)
            Text("\(Int(snapshot.overallFraction * 100))% — "
                + "\(Format.bytes(snapshot.bytesDownloaded)) of \(Format.bytes(snapshot.bytesTotal))")
                .font(.footnote)
            Text("Files \(snapshot.filesCompleted) of \(snapshot.filesTotal)")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if snapshot.availableCapacityBytes >= 0 {
                Text("Free space: \(Format.bytes(snapshot.availableCapacityBytes))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !snapshot.sourceLabel.isEmpty {
                // Build 10: which source is feeding this download,
                // and its measured speed when a race has run.
                Text("Source: \(snapshot.sourceLabel)"
                    + (snapshot.sourceBytesPerSecond > 0
                        ? " — \(SourceRaceResult.formatSpeed(snapshot.sourceBytesPerSecond))"
                        : ""))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            // Build 10 (download detail): live speed + ETA from the
            // task byte counters, both sources' probe speeds, the
            // per-file list and the verification phase — detail
            // through information, never invented numbers.
            if let persistenceError = snapshot.persistenceError {
                Text(persistenceError)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            DownloadDetailBlock(
                rows: snapshot.fileRows.map {
                    (name: $0.name, label: $0.label, size: $0.sizeBytes,
                     bytes: $0.bytesDownloaded, state: $0.state)
                },
                liveBytesPerSecond: snapshot.liveBytesPerSecond,
                etaSeconds: snapshot.etaSeconds,
                probeSpeedHF: snapshot.probeSpeedHF,
                probeSpeedMirror: snapshot.probeSpeedMirror,
                verifyingFileName: snapshot.verifyingFileName,
                verifyingFraction: snapshot.verifyingFraction,
                verifyingElapsedSeconds: snapshot.verifyingElapsedSeconds)
            if snapshot.status == .downloading {
                Text("Continues in the background if you leave the app. "
                    + "If a download stops, the reason appears here and "
                    + "finished files are kept.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if case .insufficientSpace = snapshot.status {
                Button("Check again & resume") {
                    viewModel.downloadModels()
                }
            } else if snapshot.status == .paused || snapshot.isFailed {
                Button("Resume download") {
                    viewModel.downloadModels()
                }
            }
        }
    }
}
