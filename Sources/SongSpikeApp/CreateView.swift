import SwiftUI
import UIKit

/// Build 15 (per-screen redesign): the Create tab, organised
/// around its one job — make a song in one tap, and make a
/// running song legible. The primary action and the live state
/// dominate; everything else is subordinate. Rhythm from
/// RenderSpike's CreateView: warnings → the action section
/// (which swaps between the idle action, the waiting state,
/// the running progress and the result) → Diagnostics LAST.
/// One adaptation, deliberate: RenderSpike's primary input is a
/// prompt field, because image generation needs text;
/// SongSpike's only input is the style, so the action opens
/// the style sheet — the input in its focused form. Inlining
/// all 15 styles would bury the action and the live state
/// under a list, fighting this screen's job; the sheet keeps
/// the screen itself to one action (André's standing rule:
/// one tap on a style creates the song).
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
    /// (checked on appear) — share buttons are offered only for
    /// records the code has really produced. Build 19: the list
    /// comes from the shared catalogue (DiagnosticsShare.swift),
    /// entries carry their byte count, and every tap re-validates
    /// the file before the sheet is built.
    @State private var diagnosticsFiles: [DiagnosticsFileEntry] = []
    /// Build 19: the share sheet's item, built at tap time.
    @State private var shareItem: ShareItem?
    /// Build 19: "Copy diagnostics" feedback — the label flips
    /// to "Copied ✓" briefly, so a working copy is visible, not
    /// a silent tap (André's Build 18 complaint).
    @State private var diagnosticsCopied = false
    /// Build 19: when a tapped share target is no longer on
    /// disk, the section says so here instead of doing nothing.
    @State private var shareUnavailableNote: String?
    /// Build 19: the writing model's latest raw words, loaded
    /// from disk (cold-launch safe) — "What the model wrote".
    @State private var rawOutput: RawWritingOutput?
    /// Build 21: the running section's Cancel asks first — a
    /// stray tap on the row can no longer kill a run outright
    /// (see the stop-provenance work in InterruptionDiagnostics).
    @State private var confirmStopRun = false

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
            .sheet(item: $shareItem) { item in
                ActivityShareSheet(item: item)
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
        diagnosticsFiles = DiagnosticsFileCatalog.available(in: documents)
        rawOutput = RawWritingOutput.load(documentsDirectory: documents)
    }

    /// Build 19: a share tap NEVER trusts the list it was
    /// rendered from — the file is re-validated at tap time
    /// (exists, non-empty). Shareable → the sheet item is built
    /// and presented from this screen. Not shareable → the list
    /// refreshes and the section says what happened, in words,
    /// instead of the tap dying silently (the Build 18 defect).
    private func presentShare(url: URL, label: String) {
        if DiagnosticsFileCatalog.isShareable(url) {
            shareItem = ShareItem(url: url, subject: label)
        } else {
            shareUnavailableNote = "\(label) — that record is no longer on disk. "
                + "The list below has been refreshed to what exists now."
            refreshDiagnosticsFiles()
        }
    }

    /// Build 19: the copy that actually copies diagnostics —
    /// the assembled text (failure record + current state +
    /// measurement row + the model's raw words) goes on the
    /// clipboard at tap time, and the button says "Copied ✓"
    /// while it stands. Through Build 18 the section's only
    /// copy button copied a one-line measurement row.
    private func copyDiagnostics() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let text = DiagnosticsText.assemble(
            date: Date(),
            appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?",
            deviceModel: DeviceInfo.modelIdentifier,
            osVersion: DeviceInfo.osVersion,
            failure: viewModel.lastFailure
                ?? FailureDiagnostics.latest(documentsDirectory: documents),
            interruption: viewModel.lastInterruption
                ?? InterruptionDiagnostics.latest(documentsDirectory: documents),
            stageLabel: viewModel.stageLabel,
            liveMemoryMB: viewModel.liveMemoryMB,
            peakMemoryMB: viewModel.peakMemoryMB,
            availableMemoryMB: viewModel.availableMemoryMB,
            thermalStateName: DeviceInfo.thermalStateName(ProcessInfo.processInfo.thermalState),
            measurementRow: viewModel.lastMeasurementRow,
            rawOutput: rawOutput
                ?? RawWritingOutput.load(documentsDirectory: documents))
        UIPasteboard.general.string = text
        diagnosticsCopied = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            diagnosticsCopied = false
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
            // Build 15: the action in RenderSpike's Generate
            // idiom — a full-width labelled button with an icon,
            // the screen's one dominant element while idle.
            Button {
                showingStylePicker = true
            } label: {
                Label("Create a song", systemImage: "wand.and.stars")
                    .frame(maxWidth: .infinity)
            }
            // Build 17: disabled only while a song is being made
            // — the Build 11 capability condition is gone with
            // the RAM gate; no device state disables this button.
            .disabled(viewModel.isCreatingSong || viewModel.isGenerating)
            // Build 11 (P0.2): the background-generation contract,
            // stated at the point of creation — songs are made
            // with the app open; leaving stops the song (and the
            // stop is explained, below and at the time).
            Text("Songs are made with SongSpike open — leaving the app stops the song. "
                + "Downloads, by contrast, continue in the background.")
                .font(.footnote)
                .foregroundStyle(.secondary)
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
            if let presentation = viewModel.pendingPresentation {
                // Build 15: the wait renders the ONE shared
                // presentation (PendingWaitPresentation) — the
                // same headline, detail and COMPLETE action set
                // the Models/Songs banner shows. Builds 12–14
                // composed this block locally: headline from one
                // property, detail from another, the Resume
                // bolted on for one action case — and the banner
                // elsewhere showed a subset. The live progress
                // figures below are the wait's own numbers (data,
                // not copy), shown when the presentation says the
                // blocker is mid-transfer.
                VStack(alignment: .leading, spacing: 4) {
                    Text(presentation.headline)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if presentation.showsProgress, let wait = viewModel.pendingWait,
                       wait.fraction >= 0 {
                        ProgressView(value: wait.fraction)
                        Text("\(Int(wait.fraction * 100))% — "
                            + "\(Format.bytes(wait.bytesDownloaded)) of \(Format.bytes(wait.bytesTotal))"
                            + (wait.liveBytesPerSecond > 0
                                ? " · \(SourceRaceResult.formatSpeed(wait.liveBytesPerSecond))"
                                : ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if viewModel.pendingWait?.phase == .verifying {
                        // Phase label only — what happens when
                        // the check passes is the presentation
                        // detail's to say (an in-session wait
                        // starts; a restored one offers "Make it
                        // now"). Build 15 removed this line's old
                        // "your song starts when the check passes"
                        // promise, which was false for a restored
                        // intent.
                        Text("Checking the downloaded files…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let detail = presentation.detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 16) {
                        ForEach(presentation.actions, id: \.self) { action in
                            Button(action.title) {
                                viewModel.performPendingAction(action)
                            }
                            .font(action == .makeItNow ? .footnote.bold() : .footnote)
                        }
                        Spacer()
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
                    // Build 16: live speed + ETA stay at summary
                    // level here too; the per-file rows move
                    // behind the same "File details" disclosure
                    // the Models entries use.
                    if viewModel.gemmaSnapshot.liveBytesPerSecond > 0 {
                        Text("Speed: \(SourceRaceResult.formatSpeed(viewModel.gemmaSnapshot.liveBytesPerSecond))"
                            + (viewModel.gemmaSnapshot.etaSeconds > 0
                                ? " — about \(Format.duration(viewModel.gemmaSnapshot.etaSeconds)) left" : ""))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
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
                    // Build 15: what happens when this download
                    // lands is the shared derivation's sentence
                    // (PendingWaitPresentation.gemmaLandingCaption)
                    // — the same function the host tests assert;
                    // this view composes nothing of its own here.
                    Text(PendingWaitPresentation.gemmaLandingCaption(
                        action: viewModel.pendingWait?.action))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if !viewModel.gemmaReady && viewModel.pendingCreateStyle == nil {
                // Build 16: the hint tells the truth about where
                // the writing model comes from — the Models tab,
                // as setup. Builds ≤ 15 said "first tap downloads
                // the writing model", the behaviour André removed.
                Text("The writing model isn't downloaded yet — it downloads "
                    + "from the Models tab (it's part of setup), and Create never starts it.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Build 11 (P0.1): the Create block reason, in plain language,
    /// rendered under the button. Nil when creation can start (or
    /// when a more specific line — feedback, pending — already
    /// covers the state). Build 17: no device case exists.
    private var createBlockNote: String? {
        switch viewModel.createBlock {
        case .none, .alreadyCreating:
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

    // MARK: - Running

    /// Build 15: the running state as ONE section, in
    /// RenderSpike's running idiom — stage + progress bar +
    /// ticking elapsed across the top, then the run's "preview":
    /// where RenderSpike shows the image forming, SongSpike
    /// shows the song itself — its title and full lyrics the
    /// moment Gemma's writing lands, while ACE-Step performs
    /// (Build 10 engagement). Builds 13/14 split this across two
    /// sections ("Now creating" + the progress section); the
    /// screen's job — a running song made legible: what stage,
    /// how long, what are the words — is one read, so it is one
    /// section. Cancel closes it.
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
                if let title = viewModel.creatingTitle {
                    Text("\u{201C}\(title)\u{201D}")
                        .font(.headline)
                        .padding(.top, 4)
                }
                if let lyrics = viewModel.creatingLyrics {
                    Text(lyrics)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                }
                // Build 21: Cancel CONFIRMS first. Through
                // Build 20 this row-wide Form button set the
                // cancellation flag on a single tap — and the
                // run it killed was logged "Cancelled from the
                // UI" with no record of the tap. Now the tap
                // only opens the dialog; the confirmed stop is
                // what sets the flag, with this surface recorded
                // as its source.
                Button("Cancel", role: .destructive) {
                    confirmStopRun = true
                }
                .confirmationDialog(
                    "Stop making this song?",
                    isPresented: $confirmStopRun,
                    titleVisibility: .visible
                ) {
                    Button("Stop the song", role: .destructive) {
                        viewModel.cancelGeneration(source: .userCancelCreate)
                    }
                    Button("Keep making it", role: .cancel) {}
                } message: {
                    Text("The run stops and is recorded as your cancel.")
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
                    // Build 19: same tap-validated share path as
                    // Diagnostics — ShareLink over a bare file URL
                    // was the dead mechanism.
                    Button {
                        presentShare(url: url, label: "Export WAV")
                    } label: {
                        Label("Export WAV", systemImage: "square.and.arrow.up")
                    }
                }
            }
            if let shareUnavailableNote {
                Text(shareUnavailableNote)
                    .font(.caption)
                    .foregroundStyle(.orange)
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
            if let failure = viewModel.lastFailure {
                // Build 18 (André's order, 2026-12-12: "If there
                // is not enough add diagnostics feature"): the
                // last failure's CONCRETE reason — through
                // Build 17 this section showed only Stage =
                // Failed and memory numbers while the songwriter
                // discarded the actual error. One-line summary
                // visible; the full record (error, sub-step,
                // per-file state, memory, device) behind the
                // disclosure, and the same record is shareable
                // below as failure-diagnostics.jsonl.
                Text("Last failure")
                    .font(.footnote.bold())
                Text(failure.oneLine)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                DisclosureGroup("Failure detail") {
                    Text(failure.detailText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
                .font(.footnote)
                if failure.rawOutputFile != nil {
                    // Build 19 (André: "Change the app so we can
                    // see what the model wrote"): a parse failure
                    // offers the raw words right here, at the
                    // point of failure — not only as a share file
                    // further down.
                    rawOutputDisclosure
                }
            }
            if let interruption = viewModel.lastInterruption {
                // Build 21: the last STOPPED run's record — the
                // recorded stop source (a confirmed Cancel tap
                // and which button, the app leaving the
                // foreground, or a source that was not recorded),
                // the stage reached, and memory at the stop.
                // Build 20's run #4 had none of this: the row
                // said "Cancelled from the UI" and André had not
                // cancelled it. Same idiom as Last failure.
                Text("Last interruption")
                    .font(.footnote.bold())
                Text(interruption.oneLine)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                DisclosureGroup("Interruption detail") {
                    Text(interruption.detailText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
                .font(.footnote)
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
            }
            // Build 19: the section's copy control — the FULL
            // diagnostics text (failure record, current state,
            // the measurement row when there is one, and the
            // model's raw words), assembled at tap time, with
            // visible "Copied ✓" confirmation. This replaces the
            // Diagnostics "Copy measurement row" button, whose
            // one-line performance row was the only thing any
            // copy button in the app ever copied.
            Button {
                copyDiagnostics()
            } label: {
                Label(
                    diagnosticsCopied ? "Copied ✓" : "Copy diagnostics",
                    systemImage: diagnosticsCopied ? "checkmark" : "doc.on.doc")
            }
            rawOutputDisclosure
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
            if let shareUnavailableNote {
                Text(shareUnavailableNote)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if diagnosticsFiles.isEmpty {
                Text("No diagnostics records yet — the launch record and run measurements appear here after the first download or run. After a failed run, share these files back for diagnosis.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(diagnosticsFiles) { file in
                    // Build 19: a Button, not a ShareLink — the
                    // tap re-validates the file, then presents
                    // the sheet with the file itself (see
                    // presentShare). A record that vanished since
                    // the list was built refreshes the list and
                    // explains itself above, never a dead tap.
                    Button {
                        presentShare(url: file.url, label: file.label)
                    } label: {
                        Label(file.label, systemImage: "square.and.arrow.up")
                    }
                    Text(file.caption)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Build 19 (André: "Change the app so we can see what the
    /// model wrote"): the writing model's latest raw output, in
    /// the app — loaded from disk, so it is here from a cold
    /// launch, after successes as well as parse failures (the
    /// songwriter saves every run's words since Build 19). The
    /// same disclosure is offered inside the Last failure block
    /// for a parse failure. No saved output yet → a plain
    /// sentence saying so, never an empty dead section.
    private var rawOutputDisclosure: some View {
        DisclosureGroup("What the model wrote") {
            if let rawOutput {
                Text(rawOutput.provenanceLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(Array(rawOutput.attempts.enumerated()), id: \.offset) { attempt in
                    Text("Attempt \(attempt.offset + 1)")
                        .font(.caption.bold())
                    Text(attempt.element)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            } else {
                Text("Nothing saved yet — the writing model's raw words appear here after the next song is written, whether the answer can be read as a song or not.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
    }
}
