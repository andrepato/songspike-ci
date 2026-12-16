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
/// summary progress while work runs (Build 16: current file +
/// phase, overall percent, speed/ETA — the per-file list is
/// behind a "File details" disclosure), and Label buttons for
/// the entry's actions. The writing model (Gemma) is a first-class
/// entry here — Builds 12–14 kept it as a footnote line under
/// the music bundles, where it could contradict the parked-song
/// message above it (André's 2026-12-08 screenshot); its state
/// text now defers to the ONE shared pending-wait presentation
/// (PendingWaitPresentation) whenever a parked song is waiting
/// on it.
struct ModelsView: View {
    @EnvironmentObject private var viewModel: GenerationViewModel

    /// Build 16: the writing-model download's summary — the one
    /// file being processed + its phase, derived from the
    /// snapshot's per-file rows (DownloadSummary in
    /// TrustLogic.swift, host-tested).
    private var gemmaSummary: DownloadSummary {
        DownloadSummary.derive(
            rows: viewModel.gemmaSnapshot.fileRows.map { ($0.name, $0.state) },
            verifyingFileName: viewModel.gemmaSnapshot.verifyingFileName,
            activeFileName: viewModel.gemmaSnapshot.fileName)
    }

    /// Build 16: the music-model download's summary, same
    /// derivation over the bundle snapshot's rows.
    private var aceSummary: DownloadSummary {
        DownloadSummary.derive(
            rows: viewModel.downloadSnapshot.fileRows.map { ($0.name, $0.state) },
            verifyingFileName: viewModel.downloadSnapshot.verifyingFileName,
            activeFileName: viewModel.downloadSnapshot.fileName)
    }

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
                    // Build 17 (freeze review A1): the value is
                    // the view model's PUBLISHED cache, refreshed
                    // off the main thread — Builds ≤ 16 called
                    // freeDiskBytes() twice right here, in body,
                    // on every render.
                    if viewModel.freeSpaceBytes >= 0 {
                        HStack {
                            Label("Free storage", systemImage: "internaldrive")
                            Spacer()
                            Text(Format.bytes(viewModel.freeSpaceBytes))
                                .foregroundStyle(.secondary)
                        }
                    }
                    // Build 17 (freeze review, Claude F5): a
                    // refusal or failure from a Models action is
                    // visible HERE, on the tab where the tap
                    // happened — Builds ≤ 16 rendered errorMessage
                    // only in Create, so a refused Models tap
                    // looked like a dead button.
                    if let error = viewModel.errorMessage {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                if viewModel.needsSetupIntro {
                    setupIntroSection
                }
                musicModelsSection
                writingModelSection
                storageSection
                sourceSection
            }
            .navigationTitle("Models")
            .onAppear { viewModel.refreshModelStorage() }
        }
    }

    // MARK: - Setup intro

    /// Build 12 (P1 first-launch honesty): ONE screen, before any
    /// download, stating what the app needs — sizes, minutes per
    /// song, the app-open contract, the offline promise — with the
    /// download starting only from this section's explicit tap.
    /// No surprise walls after commitment (review O7). (Build 17:
    /// the Build 11 capability refusal that could stand here is
    /// gone with the RAM gate — the offer stands on every device.)
    /// It sits above the entries because for a fresh install it
    /// IS the answer to this screen's question.
    private var setupIntroSection: some View {
        Section {
            Text("SongSpike writes and performs songs entirely on this device — "
                + "nothing is uploaded, and after setup everything works offline.")
                .font(.footnote)
            Text("• Music models: a one-time download of \(viewModel.musicSizeLabel).")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("• Writing model (Gemma): a further download of \(GemmaBundle.sizeLabel), "
                + "also from this screen — it is part of setup too, and Create never starts it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("• Each song then takes a few minutes to make, with the app open.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            // Build 17: no capability branch — the RAM gate is
            // gone, so the download offer stands on every device.
            Button {
                viewModel.acknowledgeSetupAndDownload()
            } label: {
                Label("Download the music models", systemImage: "arrow.down.circle")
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
                // Build 28 (iPad alignment): the label no longer
                // names the quantisation tier — iPad read
                // "Ready (int8 tier)" and iPhone "Ready (int4
                // tier)" for the same state. The tier is a
                // hardware adaptation (bundle choice), not part
                // of the experience; it stays recorded in the
                // run log and Diagnostics data, where it is
                // measurement, not UI. Plain "Ready" now matches
                // the writing-model entry below on every device.
                Label("Ready",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if viewModel.downloadSnapshot.isValidating {
                    Text("Verifying files — checking the downloaded files' integrity…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if viewModel.showDownloadProgress {
                downloadProgress
            } else {
                // Build 17: no capability branch — every device
                // gets the Download button (the RAM gate is gone).
                Button {
                    viewModel.downloadModels()
                } label: {
                    Label("Download (\(viewModel.musicSizeShortLabel))", systemImage: "arrow.down.circle")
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
                    // Build 16: summary level only — the file
                    // being processed right now, and what is
                    // being done to it (DownloadSummary, derived
                    // from the snapshot's rows). The per-file
                    // list lives in the disclosure below.
                    if let current = gemmaSummary.currentFileName {
                        Text("\(gemmaSummary.phase == .verifying ? "Verifying" : "Downloading"): \(current)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    ProgressView(value: viewModel.gemmaSnapshot.overallFraction)
                    Text("\(Int(viewModel.gemmaSnapshot.overallFraction * 100))% — "
                        + "\(Format.bytes(viewModel.gemmaSnapshot.bytesDownloaded)) of \(Format.bytes(viewModel.gemmaSnapshot.bytesTotal))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if viewModel.gemmaSnapshot.liveBytesPerSecond > 0 {
                        Text("Speed: \(SourceRaceResult.formatSpeed(viewModel.gemmaSnapshot.liveBytesPerSecond))"
                            + (viewModel.gemmaSnapshot.etaSeconds > 0
                                ? " — about \(Format.duration(viewModel.gemmaSnapshot.etaSeconds)) left" : ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    DisclosureGroup("File details") {
                        DownloadDetailBlock(
                            rows: viewModel.gemmaSnapshot.fileRows.map {
                                (name: $0.name, label: $0.label, size: $0.sizeBytes,
                                 bytes: $0.bytesDownloaded, state: $0.state)
                            },
                            liveBytesPerSecond: viewModel.gemmaSnapshot.liveBytesPerSecond,
                            etaSeconds: viewModel.gemmaSnapshot.etaSeconds,
                            probeSpeedHF: viewModel.gemmaSnapshot.probeSpeedHF,
                            probeSpeedMirror: viewModel.gemmaSnapshot.probeSpeedMirror,
                            verifyingFileName: viewModel.gemmaSnapshot.verifyingFileName,
                            verifyingFraction: viewModel.gemmaSnapshot.verifyingFraction,
                            verifyingElapsedSeconds: viewModel.gemmaSnapshot.verifyingElapsedSeconds)
                    }
                    .font(.caption)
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
                Text("Not enough free space to download it — free up space, then tap Download to try again.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    viewModel.downloadGemma()
                } label: {
                    Label("Check again & download", systemImage: "arrow.clockwise")
                }
            } else if viewModel.needsSetupIntro {
                // Build 16: before the setup acknowledgement the
                // entry offers no download — the intro above is
                // where setup starts (its acknowledgement gates
                // BOTH downloads now).
                Text("Not downloaded yet (\(GemmaBundle.sizeShortLabel))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("Downloads start from \u{201C}Before the first song\u{201D} above — the writing model is part of setup.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                // Build 16: the writing model's own Download —
                // the download lives HERE, in Models, as part of
                // setup (André, 2026-12-09). Builds ≤ 15 had no
                // button: the only start was a side effect of the
                // first Create tap. Build 17: no capability
                // branch (gate gone); the size is the active
                // spec's. Build 20: the active spec is the 1B on
                // every device (Builds 17–19 showed the 270M's
                // size on iPhones).
                Text("Not downloaded yet (\(GemmaBundle.sizeShortLabel))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    viewModel.downloadGemma()
                } label: {
                    Label("Download (\(GemmaBundle.sizeShortLabel))", systemImage: "arrow.down.circle")
                }
                if let presentation = viewModel.pendingPresentation,
                   viewModel.pendingWait?.blocker == .gemma,
                   let detail = presentation.detail {
                    // A parked song is waiting on this download:
                    // the entry says what the shared presentation
                    // says — nothing of its own.
                    Text(detail)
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

    // MARK: - Storage (Build 25)

    /// What the app actually holds on this device: one row per
    /// bundle in this device's model set with its on-disk size,
    /// the honest total of everything under Models/, and — when
    /// a cleanup has run — the line saying what it reclaimed.
    /// André's "it should take less space" made visible, and
    /// kept visible.
    private var storageSection: some View {
        Section {
            if let storage = viewModel.modelStorage {
                ForEach(storage.entries, id: \.folderName) { entry in
                    HStack {
                        Text(entry.name)
                        Spacer()
                        Text(entry.present
                                ? Format.bytes(entry.bytes)
                                : "Not downloaded")
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Text("Total model storage")
                        .fontWeight(.semibold)
                    Spacer()
                    Text(Format.bytes(storage.totalBytes))
                        .fontWeight(.semibold)
                }
            } else {
                Text("Measuring…")
                    .foregroundStyle(.secondary)
            }
            if let cleanup = viewModel.lastCleanup {
                Label(cleanup.oneLine, systemImage: "trash")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Storage")
        } footer: {
            Text("Model folders from earlier versions that are no longer part of this device's model set are removed automatically — the cleanup above is the record. The total counts everything the app holds in its models folder.")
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
    /// never two states at once), then summary progress (current
    /// file + phase, overall percent, speed/ETA), with the full
    /// per-file detail behind a disclosure (Build 16).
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
            // Build 16: summary level — the ONE file being
            // processed right now and its phase (DownloadSummary
            // over the snapshot's rows), replacing the bare
            // current-file line: during the hash drain it names
            // the file being verified, which Builds ≤ 15 only
            // showed inside the per-file list.
            if (snapshot.isActive || snapshot.isValidating),
               let current = aceSummary.currentFileName {
                Text("\(aceSummary.phase == .verifying ? "Verifying" : "Downloading"): \(current)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if snapshot.status == .downloading {
                    ProgressView(value: snapshot.fileFraction)
                }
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
            // Build 16: the speed + ETA stay at summary level
            // (below); the FULL detail — probe speeds, the
            // verification readout and the per-file rows — moves
            // behind this "File details" disclosure (André,
            // 2026-12-09: the per-row list on the main screen is
            // "too much"). It is one tap away, not deleted.
            if snapshot.liveBytesPerSecond > 0 {
                Text("Speed: \(SourceRaceResult.formatSpeed(snapshot.liveBytesPerSecond))"
                    + (snapshot.etaSeconds > 0
                        ? " — about \(Format.duration(snapshot.etaSeconds)) left" : ""))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if snapshot.isActive {
                Text("Speed: warming up…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let persistenceError = snapshot.persistenceError {
                Text(persistenceError)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            DisclosureGroup("File details") {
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
            }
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
