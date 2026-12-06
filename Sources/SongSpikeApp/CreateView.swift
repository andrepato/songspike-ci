import SwiftUI
import UIKit

/// Build 13 (RenderSpike structure): the Create tab — the song
/// flow only. Section order follows RenderSpike's CreateView:
/// warnings banner, the create action (with every Build 11/12
/// state rendered in place), the song being written, live
/// progress while a run is on, the result, and a Diagnostics
/// section LAST. All state, logic and copy are Build 12's,
/// relocated — the raw Stage/Memory readouts that used to sit
/// in the main flow now live in Diagnostics.
struct CreateView: View {
    @EnvironmentObject private var viewModel: GenerationViewModel
    @EnvironmentObject private var player: AudioPlayer
    /// Build 10: the Create button's one question — the style sheet.
    @State private var showingStylePicker = false
    /// Build 13: the running section's ElapsedLabel anchor —
    /// captured when a chain starts, from the view model's own
    /// elapsed counter, so the ticking label and the recorded
    /// elapsed agree.
    @State private var runStartedAt: Date?
    /// Build 13: diagnostics files that actually exist on disk
    /// (checked on appear) — ShareLinks are offered only for
    /// records the code has really produced.
    @State private var diagnosticsFiles: [DiagnosticsFile] = []

    private struct DiagnosticsFile: Identifiable {
        var id: String { url.lastPathComponent }
        let url: URL
        let label: String
        let caption: String
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    WarningsBanner()
                }
                createSection
                if let errorMessage = viewModel.errorMessage {
                    // Build 11 (P0.1): the general error renders
                    // DIRECTLY UNDER the Create section — the user
                    // who just tapped a style sees it here, never
                    // buried at the bottom of the screen.
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
                if viewModel.isCreatingSong, let title = viewModel.creatingTitle {
                    nowCreatingSection(title: title)
                }
                if viewModel.isCreatingSong || viewModel.isGenerating {
                    runningSection
                }
                if viewModel.lastOutputURL != nil {
                    resultSection
                }
                diagnosticsSection
            }
            .navigationTitle("Create")
            .sheet(isPresented: $showingStylePicker) {
                stylePickerSheet
            }
            .onAppear { refreshDiagnosticsFiles() }
            .onChange(of: viewModel.isCreatingSong) { _, creating in
                updateRunAnchor(active: creating || viewModel.isGenerating)
                if !creating { refreshDiagnosticsFiles() }
            }
            .onChange(of: viewModel.isGenerating) { _, generating in
                updateRunAnchor(active: generating || viewModel.isCreatingSong)
                if !generating { refreshDiagnosticsFiles() }
            }
        }
    }

    private func updateRunAnchor(active: Bool) {
        if active, runStartedAt == nil {
            runStartedAt = Date().addingTimeInterval(-viewModel.elapsedSeconds)
        } else if !active {
            runStartedAt = nil
        }
    }

    private func refreshDiagnosticsFiles() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let candidates: [(file: String, label: String, caption: String)] = [
            ("launch.json", "Share launch record",
             "The launch record: this device's capability verdict, its per-app memory limit, and the footprint at launch."),
            ("runs.csv", "Share run measurements",
             "One row per generation: stage reached, timings, memory against the limit, and the outcome — the evidence for a failed or killed run."),
            ("metrickit-diagnostics.jsonl", "Share MetricKit diagnostics",
             "The system's own diagnostics payloads (kills, crashes, hangs) as delivered by MetricKit."),
            ("download-deaths.jsonl", "Share download-death record",
             "Processes that died mid-download, with the download state they left behind."),
            ("mlx-last-error.txt", "Share last engine error",
             "The first MLX error of the most recent failed generation, recorded the moment it fired."),
        ]
        diagnosticsFiles = candidates.compactMap { candidate in
            let url = documents.appendingPathComponent(candidate.file)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return DiagnosticsFile(url: url, label: candidate.label, caption: candidate.caption)
        }
    }

    // MARK: - Create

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
                                    + "\(Format.bytes(wait.bytesDownloaded)) of \(Format.bytes(wait.bytesTotal))"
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
                        if let wait = viewModel.pendingWait,
                           wait.action == .surfaceStalled {
                            // Build 14: a surfaced (dead) wait gets
                            // its Resume right here — a restored
                            // intent's download no longer restarts
                            // itself at launch, so the restart is
                            // the user's tap, named for the blocker
                            // the wait is actually on.
                            Button(wait.blocker == .gemma
                                    ? "Resume writing-model download"
                                    : "Resume music-model download") {
                                if wait.blocker == .gemma {
                                    viewModel.resumeGemmaDownload()
                                } else {
                                    viewModel.downloadModels()
                                }
                            }
                            .font(.footnote)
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
                        + "\(Format.bytes(viewModel.gemmaSnapshot.bytesDownloaded)) of \(Format.bytes(viewModel.gemmaSnapshot.bytesTotal))")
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
                    // Build 14: what happens when this download
                    // lands is stated from the wait's DERIVED
                    // action, never unconditionally — the
                    // auto-start sentence is true only for a
                    // wait the user created in this session
                    // (.waitAuto); a restored intent lands and
                    // waits for "Make it now" (.awaitUser); with
                    // no intent parked, nothing is promised.
                    Text(gemmaLandingCaption)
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

    /// Build 14: the Gemma download block's landing caption,
    /// derived from the pending wait's action (see the call
    /// site). The three truths, kept separate.
    private var gemmaLandingCaption: String {
        switch viewModel.pendingWait?.action {
        case .waitAuto:
            return "Continues in the background if you leave the app. "
                + "Your song starts automatically when the download finishes."
        case .awaitUser:
            return "Continues in the background if you leave the app. "
                + "When it lands, tap Make it now — a saved request never starts on its own."
        default:
            return "Continues in the background if you leave the app."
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

    // MARK: - Running

    /// Build 13: live progress in RenderSpike's running-section
    /// idiom — the stage name, its progress bar, a ticking elapsed
    /// label, and Cancel. (Build 12's raw memory readouts moved
    /// to Diagnostics, below.)
    private var runningSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(viewModel.stageLabel)
                        .font(.footnote)
                    Spacer()
                    if let runStartedAt {
                        ElapsedLabel(startedAt: runStartedAt)
                    }
                }
                if let fraction = viewModel.stageFraction {
                    ProgressView(value: fraction)
                }
                Button("Cancel", role: .destructive) {
                    viewModel.cancelGeneration()
                }
            }
        }
    }

    // MARK: - Result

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

    // MARK: - Diagnostics

    /// Build 13: Diagnostics LAST, in RenderSpike's idiom — the
    /// evidence a run leaves behind, each record with a plain
    /// caption saying what it contains. Build 12's killed-run and
    /// interrupted-download sections, the failed-run measurement
    /// row, and the raw memory/stage readouts live here now —
    /// out of the main flow, never deleted.
    private var diagnosticsSection: some View {
        Section("Diagnostics") {
            if let killedRunNotes = viewModel.killedRunNotes {
                // Build 7: the previous run died mid-generation —
                // its killed row (stage reached, footprint vs
                // limit at death) is shown, not buried in a log
                // file (review F-H2).
                Text("Previous run was killed")
                    .font(.footnote.bold())
                Text(killedRunNotes)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if let interruptedDownloadNotes = viewModel.interruptedDownloadNotes {
                // Build 10: the previous process died during a
                // download — the persisted state proves the
                // interruption, not its cause (crash vs jetsam vs
                // force-quit is MetricKit's call).
                Text("Previous download was interrupted")
                    .font(.footnote.bold())
                Text(interruptedDownloadNotes)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if viewModel.lastOutputURL == nil,
               let row = viewModel.lastMeasurementRow {
                // Build 11 (P0.7 / review A10): a failed,
                // cancelled or killed run's evidence is VISIBLE.
                // Build 10 rendered the measurement row only
                // inside the result section (which needs an
                // output), so exactly the runs that failed left
                // no trace in the UI.
                Text("Last run")
                    .font(.footnote.bold())
                Text(row)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                Button("Copy measurement row") {
                    UIPasteboard.general.string = row
                }
            }
            // Raw run readouts (Build 12's Run section numbers):
            // stage, memory live/peak/available, thermal — kept
            // for diagnosis, out of the song flow.
            LabeledContent("Stage", value: viewModel.stageLabel)
            LabeledContent("Memory (live)", value: String(format: "%.0f MB", viewModel.liveMemoryMB))
            LabeledContent("Memory (peak)", value: String(format: "%.0f MB", viewModel.peakMemoryMB))
            LabeledContent("Memory (available)", value: String(format: "%.0f MB", viewModel.availableMemoryMB))
            LabeledContent(
                "Thermal",
                value: DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState)
            )
            if diagnosticsFiles.isEmpty {
                Text("No diagnostics records yet — the launch record and run measurements appear here after the first download or run. After a failed run, share these files back for diagnosis.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(diagnosticsFiles) { file in
                    ShareLink(item: file.url) {
                        Label(file.label, systemImage: "square.and.arrow.up")
                    }
                    Text(file.caption)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}
