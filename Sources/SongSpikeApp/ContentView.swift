import SwiftUI
import UIKit

/// Build 13: the UI is rebuilt on RenderSpike's structure — a
/// TabView of focused tabs (Models / Create / Songs), each a
/// NavigationStack wrapping a Form with titled Sections, instead
/// of Build 12's one long scrolling console. ALL behaviour is
/// Build 12's: GenerationViewModel stays the single source of
/// truth; only the organisation and presentation changed.
/// Shared components (WarningsBanner, ElapsedLabel,
/// DownloadDetailBlock) live here, RenderSpike-style.
struct ContentView: View {
    @StateObject private var viewModel = GenerationViewModel()
    @StateObject private var player = AudioPlayer()

    var body: some View {
        // Build 16: the selection is the view model's, so a
        // pending-wait action ("Download in Models") can take
        // the user to the tab where that download lives.
        TabView(selection: $viewModel.selectedTab) {
            ModelsView()
                .tabItem { Label("Models", systemImage: "shippingbox") }
                .tag(0)
            CreateView()
                .tabItem { Label("Create", systemImage: "wand.and.stars") }
                .tag(1)
            SongsView()
                .tabItem { Label("Songs", systemImage: "music.note.list") }
                .tag(2)
        }
        // Build 28 (iPad alignment, André's order 2026-12-16 —
        // "experience is not the same as on iPhone"): iPadOS 26
        // renders the default TabView as a floating capsule at
        // the TOP of the window on iPad (and can adapt it into a
        // sidebar), while the iPhone gets the conventional
        // bottom tab bar — same binary, visibly different app.
        // `.tabBarOnly` pins the conventional bottom tab bar on
        // every device, so the iPad presents exactly the tabs
        // the iPhone does. No-op in effect on iPhone.
        .tabViewStyle(.tabBarOnly)
        .environmentObject(viewModel)
        .environmentObject(player)
        .onChange(of: viewModel.lastOutputURL) { _, newURL in
            if let newURL {
                player.load(url: newURL)
            }
        }
    }
}

/// Build 19: the one share path every share button uses —
/// a value built AT TAP TIME (after the caller re-validated the
/// file), presented as a `.sheet(item:)` from the screen the user
/// is actually looking at. It replaces `ShareLink(item:)` over a
/// bare file URL, the mechanism behind André's "none of the blue
/// buttons to share stuff work" on Build 18: a bare sandbox URL
/// is shared as a link to a path other apps cannot open, and the
/// file list behind it was computed when the screen appeared,
/// never re-checked at the tap.
struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
    let subject: String
}

/// Vends ONE on-disk file to the activity sheet as the file
/// itself (name + contents via the URL), with a subject line —
/// the classic item-source contract, so Copy / Mail / Files /
/// AirDrop all receive something they can act on.
final class FileActivityItemSource: NSObject, UIActivityItemSource {
    private let url: URL
    private let subjectText: String

    init(url: URL, subject: String) {
        self.url = url
        self.subjectText = subject
    }

    func activityViewControllerPlaceholderItem(
        _ activityViewController: UIActivityViewController
    ) -> Any {
        url
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? {
        url
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        subjectForActivityType activityType: UIActivity.ActivityType?
    ) -> String {
        subjectText
    }
}

/// UIActivityViewController behind a SwiftUI sheet — presented
/// from the active screen's hierarchy by construction.
struct ActivityShareSheet: UIViewControllerRepresentable {
    let item: ShareItem

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: [FileActivityItemSource(url: item.url, subject: item.subject)],
            applicationActivities: nil)
        // Build 28 (iPad alignment): on iPad the activity
        // controller presents as a POPOVER, and a popover with
        // no anchor (sourceView/sourceRect) is the classic
        // iPad-only share failure — the sheet either refuses to
        // present or traps, while the same button works on
        // iPhone where the controller is full-screen. Anchor it
        // to the centre of the screen so every share button in
        // Diagnostics / Songs / Create presents on iPad exactly
        // as it does on iPhone. No effect on iPhone (the popover
        // controller is unused in the full-screen presentation).
        if let popover = controller.popoverPresentationController {
            popover.sourceView = controller.view
            let screen = UIScreen.main.bounds
            popover.sourceRect = CGRect(
                x: screen.midX, y: screen.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController, context: Context
    ) {}
}

/// Shared plain-language warning banner (Low Power Mode, thermal,
/// low storage) shown above the action areas — RenderSpike's
/// WarningsBanner, with the same three PreflightWarnings checks.
struct WarningsBanner: View {
    @EnvironmentObject private var viewModel: GenerationViewModel
    @State private var warnings: [String] = []

    var body: some View {
        Group {
            if !warnings.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(10)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        // Build 17 (freeze review A1): the free-space input is
        // the view model's published cache — the banner no
        // longer runs the slow capacity query itself, not even
        // once per appear.
        .onAppear {
            warnings = PreflightWarnings.current(freeBytes: viewModel.freeSpaceBytes)
        }
    }
}

/// Pre-run condition warnings, in plain language (RenderSpike's
/// PreflightWarnings pattern): conditions that slow or kill long
/// on-device work are named BEFORE the user starts, with what to
/// change.
enum PreflightWarnings {
    /// Build 17: the free-space figure is an INPUT (the view
    /// model's off-main-refreshed cache), never queried here —
    /// this function used to run the documented-slow
    /// volume-capacity IPC itself, from view code.
    static func current(freeBytes: Int64) -> [String] {
        var warnings: [String] = []
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled {
            warnings.append("Low Power Mode is on — generation and downloads will run slower and may be paused by the system. Turn it off in Settings → Battery for long runs.")
        }
        switch info.thermalState {
        case .serious:
            warnings.append("The device is warm — long generations may throttle. Let it cool or remove the case.")
        case .critical:
            warnings.append("The device is very hot — generation is likely to be throttled or stopped by the system. Let it cool down first.")
        default:
            break
        }
        if freeBytes >= 0, freeBytes < 2 * 1024 * 1024 * 1024 {
            warnings.append("Only \(ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file)) of storage is free — model downloads need several GB each. Free up space before downloading.")
        }
        return warnings
    }

    static func freeDiskBytes() -> Int64 {
        let values = try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let capacity = values?.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
           let free = attrs[.systemFreeSize] as? NSNumber {
            return free.int64Value
        }
        return -1
    }
}

/// Elapsed-time label that ticks while a job runs (RenderSpike's
/// ElapsedLabel).
struct ElapsedLabel: View {
    let startedAt: Date
    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(startedAt))
            Text(String(format: "Elapsed %d:%02d", Int(elapsed) / 60, Int(elapsed) % 60))
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

/// Build 14 (crash review #1): the run / parked-intent status
/// banner shown on the Models and Songs tabs. Build 13 opened
/// on Models, which contained no reference to run state at all —
/// it could show "Bundles ready" while an (unasked) song run was
/// in progress, with the only Cancel on the Create tab. Now no
/// tab is blind: a run in progress shows its stage plus a Cancel
/// here, and a parked create intent shows its named wait plus
/// "Make it now" (when its downloads are ready) and Cancel. The
/// Create tab keeps the full state; this is the compact form,
/// in the WarningsBanner card idiom.
struct RunStatusBanner: View {
    @EnvironmentObject private var viewModel: GenerationViewModel
    /// Build 21: the banner's Cancel confirms first, like the
    /// Create tab's (see CreateView) — one tap next to the tab
    /// bar must not be able to kill a run unrecorded.
    @State private var confirmStopRun = false

    var body: some View {
        Group {
            if viewModel.isCreatingSong || viewModel.isGenerating {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Making a song — \(viewModel.stageLabel)",
                          systemImage: "waveform")
                        .font(.footnote.bold())
                    HStack(alignment: .top) {
                        Text("Progress and the song's lyrics are on the Create tab.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel", role: .destructive) {
                            confirmStopRun = true
                        }
                        .font(.footnote)
                        .confirmationDialog(
                            "Stop making this song?",
                            isPresented: $confirmStopRun,
                            titleVisibility: .visible
                        ) {
                            Button("Stop the song", role: .destructive) {
                                viewModel.cancelGeneration(source: .userCancelBanner)
                            }
                            Button("Keep making it", role: .cancel) {}
                        } message: {
                            Text("The run stops and is recorded as your cancel.")
                        }
                    }
                }
                .padding(10)
                .background(Color.accentColor.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 10))
            } else if let presentation = viewModel.pendingPresentation {
                // Build 15: the banner renders the ONE shared
                // presentation of the wait — headline, detail
                // and the COMPLETE action set from
                // PendingWaitPresentation. Builds 13/14 rendered
                // the headline/detail but composed the buttons
                // locally (Make-it-now-or-nothing + Cancel), so
                // the launch tab's card for a dead wait offered
                // no Resume while the Create tab did (André's
                // 2026-12-08 screenshot).
                VStack(alignment: .leading, spacing: 6) {
                    Label(presentation.headline, systemImage: "hourglass")
                        .font(.footnote.bold())
                    if let detail = presentation.detail {
                        Text(detail)
                            .font(.caption)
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
                .padding(10)
                .background(Color.accentColor.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }
}

/// Shared formatting helpers (Build 12's ContentView helpers, kept).
enum Format {
    static func bytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func duration(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds.rounded())) s" }
        if seconds < 3600 { return "\(Int((seconds / 60).rounded())) min" }
        return String(format: "%.1f h", seconds / 3600)
    }

    static func fileStateLabel(_ state: String) -> String {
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
}

/// Build 10 (download detail), Build 13: a shared component —
/// the detailed block used by BOTH downloaders' progress views:
/// live speed + ETA (honest: "warming up" until the byte
/// counters support a figure), both sources' measured probe
/// speeds, the verification phase for the file being hashed,
/// and one row per file with its state. Detail through
/// information, never invented numbers (André's rule).
/// Build 16: this block no longer sits on the main screens —
/// André's order (2026-12-09) is summary on the surface
/// (DownloadSummary: current file + phase, overall progress,
/// speed/ETA), with THIS full detail one tap away behind each
/// entry's "File details" disclosure (Models entries, and the
/// Create tab's writing-model download block).
struct DownloadDetailBlock: View {
    let rows: [(name: String, label: String, size: Int64, bytes: Int64, state: String)]
    let liveBytesPerSecond: Double
    let etaSeconds: Double
    let probeSpeedHF: Double
    let probeSpeedMirror: Double
    let verifyingFileName: String?
    let verifyingFraction: Double
    let verifyingElapsedSeconds: Double

    var body: some View {
        if liveBytesPerSecond > 0 {
            Text("Speed: \(SourceRaceResult.formatSpeed(liveBytesPerSecond))"
                + (etaSeconds > 0 ? " — about \(Format.duration(etaSeconds)) left" : ""))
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
                + "(\(Format.duration(verifyingElapsedSeconds)))")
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
                    Text(Format.fileStateLabel(row.state))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text(row.name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if row.size > 0 {
                    ProgressView(value: min(1, Double(row.bytes) / Double(row.size)))
                    Text("\(Format.bytes(row.bytes)) of \(Format.bytes(row.size))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
