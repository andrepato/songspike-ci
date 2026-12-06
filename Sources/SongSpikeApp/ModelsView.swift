import SwiftUI

/// Build 13 (RenderSpike structure): the Models tab — everything
/// model-related in its own NavigationStack + Form: the Build 12
/// first-launch honesty section (it gates downloads, so it lives
/// here; Create still refuses before acknowledgement), the
/// capability verdict, bundle status with the detailed download
/// view, the writing model's own state line, and the download
/// source picker. All state and copy are Build 12's, relocated.
struct ModelsView: View {
    @EnvironmentObject private var viewModel: GenerationViewModel

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    WarningsBanner()
                }
                Section {
                    // Build 14: an in-progress run / parked
                    // intent is visible HERE too — this tab no
                    // longer shows a bare "Bundles ready" while
                    // a song is being made (crash review #1).
                    RunStatusBanner()
                }
                if viewModel.needsSetupIntro {
                    setupIntroSection
                }
                modelsSection
                Section("Download source") {
                    // Build 10: fastest-source racing — Auto
                    // measures both sources on this device and
                    // downloads from the winner; or pin a source.
                    // Applies to the next file downloaded.
                    Picker("Download source", selection: $viewModel.sourcePreference) {
                        ForEach(DownloadSourcePreference.allCases, id: \.self) { preference in
                            Text(preference.label).tag(preference)
                        }
                    }
                }
            }
            .navigationTitle("Models")
        }
    }

    // MARK: - Sections

    /// Build 12 (P1 first-launch honesty): ONE screen, before any
    /// download, stating what the app needs — sizes, minutes per
    /// song, the app-open contract, the offline promise — with the
    /// download starting only from this section's explicit tap.
    /// No surprise walls after commitment (review O7). On a
    /// capability-unsupported device the refusal stands here
    /// instead of a download offer (Build 11 gate, coordinated).
    private var setupIntroSection: some View {
        Section("Before the first song") {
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
                Button("Download the music models") {
                    viewModel.acknowledgeSetupAndDownload()
                }
            }
        }
    }

    private var modelsSection: some View {
        Section("Model bundles") {
            if let corrupt = viewModel.corruptFileName {
                // Build 4: a corrupt model file is named, with a
                // one-file repair — never a cryptic load error.
                VStack(alignment: .leading, spacing: 6) {
                    Text("A model file looks corrupted: \(corrupt)")
                        .font(.headline)
                    Text("Tap Repair to re-download just that file.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Repair") {
                        viewModel.repairCorruptFile()
                    }
                }
            } else if viewModel.modelsReady {
                // Build 12 (P1 verification-state fix): "ready"
                // and "verifying" are different truths — while the
                // launch/repair scan is checking the ready files,
                // the label says so instead of a bare ready.
                Label(viewModel.downloadSnapshot.isValidating
                        ? "Bundles ready (\(viewModel.tier.rawValue) tier) — verifying files…"
                        : "Bundles ready (\(viewModel.tier.rawValue) tier)",
                      systemImage: "checkmark.circle")
            } else if viewModel.showDownloadProgress {
                downloadProgress
            } else if !viewModel.capability.isSupported {
                // Build 11 (P0.4): on a device that cannot run
                // generation there is no Download button to tap
                // into a dead end — the refusal stands here instead.
                Text(viewModel.capabilityMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Button("Download model bundles (≈ 8 GB)") {
                    viewModel.downloadModels()
                }
            }
            // Build 12: the writing model gets its OWN line here
            // — Build 11's section spoke only for ACE-Step, so
            // "Bundles ready" could stand on screen while the
            // missing piece was Gemma and nothing anywhere said
            // so (André's 2026-12-05 screenshot).
            gemmaStateRow
            // Build 10: the tier picker left the UI with the other
            // manual controls (André: "delete the other stuff in
            // the UI") — the tier stays an internal engine default
            // in code; all feedback below stays detailed.
        }
    }

    /// Build 12: the writing model's state, always visible in the
    /// model section — ready, in flight (with progress), stopped
    /// (with the reason and a Resume), or not yet downloaded.
    @ViewBuilder
    private var gemmaStateRow: some View {
        if viewModel.gemmaReady {
            Label("Writing model ready (Gemma)", systemImage: "checkmark.circle")
                .font(.footnote)
        } else if viewModel.gemmaSnapshot.isActive {
            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.gemmaSnapshot.status == .validating
                        ? "Writing model (Gemma): verifying…"
                        : "Writing model (Gemma): downloading…")
                    .font(.footnote)
                ProgressView(value: viewModel.gemmaSnapshot.overallFraction)
                Text("\(Int(viewModel.gemmaSnapshot.overallFraction * 100))% — "
                    + "\(Format.bytes(viewModel.gemmaSnapshot.bytesDownloaded)) of \(Format.bytes(viewModel.gemmaSnapshot.bytesTotal))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if case .failed(let message) = viewModel.gemmaSnapshot.status {
            VStack(alignment: .leading, spacing: 4) {
                Text("Writing model download stopped: \(message)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Resume writing-model download") {
                    viewModel.resumeGemmaDownload()
                }
                .font(.footnote)
            }
        } else if case .insufficientSpace = viewModel.gemmaSnapshot.status {
            Text("Writing model (Gemma): not enough free space to download it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Text("Writing model (Gemma): not downloaded yet (≈ 0.8 GB) — "
                + "it downloads when you first tap Create a song.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    /// Live download feedback: which bundle and file are downloading,
    /// per-file and overall progress, bytes downloaded of total, the
    /// file count, and the device's free space. The headline follows
    /// the snapshot's truthful status (Build 3): it says "Downloading"
    /// only while a transfer is actually running — a stopped run shows
    /// paused / failed / not-enough-space with its reason and a Resume
    /// or Check-again button, never both states at once.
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
