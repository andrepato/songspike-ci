import SwiftUI
import UIKit

/// The spike's one screen. Sections, top to bottom: model bundles
/// (with the detailed download view), Create (one button + style
/// sheet), the now-creating lyrics while a song is performed, live
/// run readouts, result (playback / share / log row), My Songs.
/// Build 10 removed every manual control (text fields, tier /
/// duration pickers, Generate button) on André's order — feedback
/// and visibility stayed detailed; controls did not.
struct ContentView: View {
    @StateObject private var viewModel = GenerationViewModel()
    @StateObject private var player = AudioPlayer()
    /// Build 10: the Create button's one question — the style sheet.
    @State private var showingStylePicker = false
    /// Build 12 (P1 My Songs): the song being renamed, if any.
    @State private var renamingSong: GenerationViewModel.CreatedSong?
    @State private var renameText = ""

    var body: some View {
        NavigationStack {
            Form {
                if viewModel.needsSetupIntro {
                    setupIntroSection
                }
                modelsSection
                createSection
                if let errorMessage = viewModel.errorMessage {
                    // Build 11 (P0.1): the general error renders
                    // DIRECTLY UNDER the Create section — Build 10
                    // put it at the very bottom of the Form, below
                    // My Songs, where the user who just tapped a
                    // style would never see it.
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
                if let killedRunNotes = viewModel.killedRunNotes {
                    // Build 7: the previous run died mid-generation —
                    // its killed row (stage reached, footprint vs
                    // limit at death) is shown at launch, not buried
                    // in a log file (review F-H2).
                    Section("Previous run was killed") {
                        Text(killedRunNotes)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                if let interruptedDownloadNotes = viewModel.interruptedDownloadNotes {
                    // Build 10: the previous process died during a
                    // download — shown at launch like the killed
                    // run, in orange: the persisted state proves the
                    // interruption, not its cause (crash vs jetsam
                    // vs force-quit is MetricKit's call).
                    Section("Previous download was interrupted") {
                        Text(interruptedDownloadNotes)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                if viewModel.isCreatingSong, let title = viewModel.creatingTitle {
                    nowCreatingSection(title: title)
                }
                runSection
                if viewModel.lastOutputURL == nil,
                   let row = viewModel.lastMeasurementRow {
                    // Build 11 (P0.7 / review A10): a failed,
                    // cancelled or killed run's evidence is
                    // VISIBLE. Build 10 rendered the measurement row
                    // only inside the result section (which needs an
                    // output), so exactly the runs that failed left
                    // no trace in the UI — the row was written to
                    // disk and unreachable short of the Files app.
                    Section("Last run") {
                        Text(row)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        Button("Copy measurement row") {
                            UIPasteboard.general.string = row
                        }
                    }
                }
                if viewModel.lastOutputURL != nil {
                    resultSection
                }
                if !viewModel.createdSongs.isEmpty {
                    mySongsSection
                }
            }
            .navigationTitle("Song Spike")
            .onChange(of: viewModel.lastOutputURL) { _, newURL in
                if let newURL {
                    player.load(url: newURL)
                }
            }
            .sheet(isPresented: $showingStylePicker) {
                stylePickerSheet
            }
            .alert("Rename song", isPresented: Binding(
                get: { renamingSong != nil },
                set: { if !$0 { renamingSong = nil } }
            )) {
                TextField("Title", text: $renameText)
                Button("Save") {
                    if let song = renamingSong {
                        viewModel.renameSong(song, to: renameText)
                    }
                    renamingSong = nil
                }
                Button("Cancel", role: .cancel) { renamingSong = nil }
            }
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
            // Build 10: fastest-source racing — Auto measures both
            // sources on this device and downloads from the winner;
            // or pin a source. Applies to the next file downloaded.
            Picker("Download source", selection: $viewModel.sourcePreference) {
                ForEach(DownloadSourcePreference.allCases, id: \.self) { preference in
                    Text(preference.label).tag(preference)
                }
            }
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
                    + "\(Self.formatBytes(viewModel.gemmaSnapshot.bytesDownloaded)) of \(Self.formatBytes(viewModel.gemmaSnapshot.bytesTotal))")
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
                Text("This download needs \(Self.formatBytes(needed)) more, "
                    + "but only \(Self.formatBytes(available)) is free. "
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
                + "\(Self.formatBytes(snapshot.bytesDownloaded)) of \(Self.formatBytes(snapshot.bytesTotal))")
                .font(.footnote)
            Text("Files \(snapshot.filesCompleted) of \(snapshot.filesTotal)")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if snapshot.availableCapacityBytes >= 0 {
                Text("Free space: \(Self.formatBytes(snapshot.availableCapacityBytes))")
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
            downloadDetail(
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

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Build 10 (download detail): the detailed block shared by
    /// both downloaders — live speed + ETA (honest: "warming up"
    /// until the byte counters support a figure), both sources'
    /// measured probe speeds, the verification phase for the file
    /// being hashed, and one row per file with its state.
    @ViewBuilder
    private func downloadDetail(
        rows: [(name: String, label: String, size: Int64, bytes: Int64, state: String)],
        liveBytesPerSecond: Double,
        etaSeconds: Double,
        probeSpeedHF: Double,
        probeSpeedMirror: Double,
        verifyingFileName: String?,
        verifyingFraction: Double,
        verifyingElapsedSeconds: Double
    ) -> some View {
        if liveBytesPerSecond > 0 {
            Text("Speed: \(SourceRaceResult.formatSpeed(liveBytesPerSecond))"
                + (etaSeconds > 0 ? " — about \(Self.formatDuration(etaSeconds)) left" : ""))
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Text("Speed: warming up…")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        if probeSpeedHF > 0 || probeSpeedMirror > 0 {
            Text("Probe: huggingface.co "
                + (probeSpeedHF > 0 ? SourceRaceResult.formatSpeed(probeSpeedHF) : "no sample")
                + " · hf-mirror.com "
                + (probeSpeedMirror > 0 ? SourceRaceResult.formatSpeed(probeSpeedMirror) : "no sample"))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        if let verifyingFileName {
            Text("Verifying \(verifyingFileName) — \(Int(verifyingFraction * 100))% "
                + "(\(Self.formatDuration(verifyingElapsedSeconds)))")
                .font(.footnote)
                .foregroundStyle(.secondary)
            ProgressView(value: verifyingFraction)
        }
        ForEach(rows, id: \.name) { row in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(row.label)
                        .font(.footnote.bold())
                    Spacer()
                    Text(Self.stateLabel(row.state))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text(row.name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if row.size > 0 {
                    ProgressView(value: min(1, Double(row.bytes) / Double(row.size)))
                    Text("\(Self.formatBytes(row.bytes)) of \(Self.formatBytes(row.size))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private static func stateLabel(_ state: String) -> String {
        switch state {
        case "downloading": return "Downloading"
        case "waiting": return "Waiting"
        case "partial": return "Partly downloaded"
        case "verifying": return "Landed — verifying"
        case "verified": return "Verified ✓"
        case "landed": return "Downloaded"
        default: return state
        }
    }

    private static func formatDuration(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds.rounded())) s" }
        if seconds < 3600 { return "\(Int((seconds / 60).rounded())) min" }
        return String(format: "%.1f h", seconds / 3600)
    }

    /// Build 9: the one-button creation. One tap writes (Gemma) and
    /// performs (ACE-Step) a brand-new song — no form, no fields.
    /// While the writing model itself is still downloading, the
    /// button area shows that download's progress instead; the song
    /// chain then starts on its own when the model lands.
    private var createSection: some View {
        Section("Create") {
            // Build 11 (P0.1): the button is ALWAYS here. Build 10
            // replaced it with the Gemma progress block while the
            // writing model downloaded, and disabled it (grey, no
            // explanation) while the music models downloaded or
            // verified — in exactly the states a returning user is
            // in, there was no picker to tap, which is what
            // "genre picker doesn't work" looked like from the
            // user's side. Now the button stays, the block reason
            // is written under it in plain language, and every
            // tap's outcome lands in this section.
            Button("Create a song") {
                showingStylePicker = true
            }
            .disabled(viewModel.isCreatingSong || viewModel.isGenerating
                || !viewModel.capability.isSupported)
            // Build 11 (P0.2): the background-generation contract,
            // stated at the point of creation — songs are made
            // with the app open; leaving stops the song (and the
            // stop is explained, below and at the time).
            Text("Songs are made with SongSpike open — leaving the app stops the song. "
                + "Downloads, by contrast, continue in the background.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if !viewModel.capability.isSupported {
                Text(viewModel.capabilityMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            } else if viewModel.capability.preferredTier == .int4 {
                Text("This device uses the smaller int4 planner — picked automatically for its memory size.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let blockNote = createBlockNote {
                Text(blockNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let feedback = viewModel.createFeedback {
                Text(feedback)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if viewModel.pendingCreateStyle != nil {
                // Build 12: the wait is rendered from the DERIVED
                // state (PendingWaitLogic) — the blocker is named,
                // its live progress shows here, and "starts
                // automatically" is said ONLY while a download is
                // verifiably in flight. Build 11's unconditional
                // "starts automatically when the downloads finish"
                // over a dead Gemma wait is the exact screen André
                // screenshotted on 2026-12-05.
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let headline = viewModel.pendingWaitHeadline {
                            Text(headline)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if let wait = viewModel.pendingWait {
                            if wait.phase == .downloading, wait.fraction >= 0 {
                                ProgressView(value: wait.fraction)
                                Text("\(Int(wait.fraction * 100))% — "
                                    + "\(Self.formatBytes(wait.bytesDownloaded)) of \(Self.formatBytes(wait.bytesTotal))"
                                    + (wait.liveBytesPerSecond > 0
                                        ? " · \(SourceRaceResult.formatSpeed(wait.liveBytesPerSecond))"
                                        : ""))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if wait.phase == .verifying {
                                Text("Checking the downloaded files — "
                                    + "your song starts when the check passes.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let detail = viewModel.pendingWaitDetail {
                            Text(detail)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Cancel") {
                        viewModel.cancelPendingCreate()
                    }
                    .font(.footnote)
                }
                if viewModel.pendingCreateReady {
                    Button("Make it now") {
                        viewModel.continuePendingCreate()
                    }
                }
            }
            if viewModel.gemmaSnapshot.isActive {
                VStack(alignment: .leading, spacing: 6) {
                    Text(viewModel.gemmaSnapshot.status == .validating
                        ? "Verifying the writing model…"
                        : "Downloading the writing model…")
                        .font(.headline)
                    if let fileName = viewModel.gemmaSnapshot.fileName {
                        Text(fileName)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    ProgressView(value: viewModel.gemmaSnapshot.overallFraction)
                    Text("\(Int(viewModel.gemmaSnapshot.overallFraction * 100))% — "
                        + "\(Self.formatBytes(viewModel.gemmaSnapshot.bytesDownloaded)) of \(Self.formatBytes(viewModel.gemmaSnapshot.bytesTotal))")
                        .font(.footnote)
                    if !viewModel.gemmaSnapshot.sourceLabel.isEmpty {
                        Text("Source: \(viewModel.gemmaSnapshot.sourceLabel)"
                            + (viewModel.gemmaSnapshot.sourceBytesPerSecond > 0
                                ? " — \(SourceRaceResult.formatSpeed(viewModel.gemmaSnapshot.sourceBytesPerSecond))"
                                : ""))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let persistenceError = viewModel.gemmaSnapshot.persistenceError {
                        Text(persistenceError)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    downloadDetail(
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
                    Text("Continues in the background if you leave the app. "
                        + "Your song starts automatically when the download finishes.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if !viewModel.gemmaReady && viewModel.pendingCreateStyle == nil {
                Text("First tap downloads the writing model (≈ 0.8 GB), "
                    + "then creates the song. Later taps just create.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Build 11 (P0.1): the Create block reason, in plain language,
    /// rendered under the button. Nil when creation can start (or
    /// when a more specific line — capability, feedback, pending —
    /// already covers the state).
    private var createBlockNote: String? {
        switch viewModel.createBlock {
        case .none, .alreadyCreating, .deviceUnsupported:
            return nil
        case .musicModelsBusy:
            return viewModel.downloadSnapshot.isValidating && !viewModel.downloadSnapshot.isActive
                ? "The music models are being verified — creating opens when that finishes. "
                    + "Tap Create a song now and it will start on its own."
                : "The music models are still downloading — creating opens when they land. "
                    + "Tap Create a song now and it will start on its own."
        case .writingModelBusy:
            return "The writing model is still downloading — creating opens when it lands. "
                + "Tap Create a song now and it will start on its own."
        }
    }

    // Build 10: the manual Song section (style/lyrics text fields,
    // duration picker) and the manual Generate button are GONE from
    // the UI on André's order — the engine capability stays in code
    // (GenerationViewModel.generate() is untouched); only the
    // surface was removed. All feedback below stays detailed.

    /// Build 10: the style sheet — one tap on a style runs the
    /// whole chain. Plain names, no second screen of options.
    private var stylePickerSheet: some View {
        NavigationStack {
            List(SongStyle.all) { style in
                Button(style.name) {
                    showingStylePicker = false
                    viewModel.createSong(style: style)
                }
                .foregroundStyle(.primary)
            }
            .navigationTitle("Pick a style")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingStylePicker = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// Build 10 (engagement): while ACE-Step performs, the written
    /// song is on screen — title + full lyrics, display only.
    private func nowCreatingSection(title: String) -> some View {
        Section("Now creating") {
            Text("\u{201C}\(title)\u{201D}")
                .font(.headline)
            if let lyrics = viewModel.creatingLyrics {
                Text(lyrics)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
            }
        }
    }

    /// Build 10: My Songs — every created song, newest first,
    /// tap to play. Build 12 (P1): a real library — share,
    /// rename, delete (swipe), and the storage total in the
    /// footer (review O5).
    private var mySongsSection: some View {
        Section {
            ForEach(viewModel.createdSongs) { song in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.displayTitle)
                            .lineLimit(1)
                        if let style = song.styleName {
                            Text(style)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    ShareLink(item: song.url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    Button(player.loadedURL == song.url && player.isPlaying ? "Pause" : "Play") {
                        if player.loadedURL == song.url {
                            player.togglePlayPause()
                        } else {
                            player.load(url: song.url)
                            player.togglePlayPause()
                        }
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button("Delete", role: .destructive) {
                        if player.loadedURL == song.url { player.stop() }
                        viewModel.deleteSong(song)
                    }
                    Button("Rename") {
                        renameText = song.displayTitle
                        renamingSong = song
                    }
                    .tint(.blue)
                }
            }
        } header: {
            Text("My songs")
        } footer: {
            Text("Storage used: \(Self.formatBytes(viewModel.createdSongsTotalBytes))")
        }
    }

    private var runSection: some View {
        Section("Run") {
            if viewModel.isGenerating {
                Button("Cancel", role: .destructive) {
                    viewModel.cancelGeneration()
                }
            }

            // Live readouts — visible for the whole run, so a slow load
            // is distinguishable from a stuck one.
            LabeledContent("Stage", value: viewModel.stageLabel)
            if let fraction = viewModel.stageFraction {
                ProgressView(value: fraction)
            }
            LabeledContent("Elapsed", value: String(format: "%.1f s", viewModel.elapsedSeconds))
            LabeledContent("Memory (live)", value: String(format: "%.0f MB", viewModel.liveMemoryMB))
            LabeledContent("Memory (peak)", value: String(format: "%.0f MB", viewModel.peakMemoryMB))
            LabeledContent("Memory (available)", value: String(format: "%.0f MB", viewModel.availableMemoryMB))
            LabeledContent(
                "Thermal",
                value: DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState)
            )
        }
    }

    private var resultSection: some View {
        Section("Result") {
            if let title = viewModel.lastSongTitle {
                Text("“\(title)”")
                    .font(.headline)
            }
            if let metadata = viewModel.lastMetadataSummary {
                Text(metadata)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            // Build 12 (P1): the concept's literal core loop —
            // exactly two reactions to a finished song (CONCEPT-
            // APP.md): ♥ Keep (it's in My Songs; the result
            // closes) and Another (straight back to the one style
            // choice). No extra controls.
            HStack(spacing: 16) {
                Button("♥ Keep") {
                    viewModel.keepLastSong()
                }
                .font(.headline)
                Button("Another") {
                    showingStylePicker = true
                }
                .font(.headline)
            }
            HStack(spacing: 16) {
                Button(player.isPlaying ? "Pause" : "Play") {
                    player.togglePlayPause()
                }
                if let url = viewModel.lastOutputURL {
                    ShareLink(item: url) {
                        Label("Export WAV", systemImage: "square.and.arrow.up")
                    }
                }
            }
            if viewModel.lastMeasurementRow != nil {
                Button("Copy measurement row") {
                    viewModel.copyMeasurementRow()
                }
                Text(viewModel.lastMeasurementRow ?? "")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }
}
