// The app target only builds where SwiftUI exists. The #else branch lets
// `swift build` on a Linux host still link the package (same pattern as
// Perotta), even though the spike itself only means anything on a device.
#if canImport(SwiftUI)
import SwiftUI
#if canImport(UIKit)
import UIKit

/// Minimal app delegate: only the background-URL-session events hook,
/// so iOS can hand the model downloader the completion handler it must
/// invoke once every pending background download event is delivered.
final class SpikeAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Build 5 (fix 1): collect MetricKit exit metrics so a future
        // kill can be attributed (memory vs crash) from OS data.
        #if canImport(MetricKit)
        MetricKitReporter.shared.register()
        #endif
        // Build 10: register the BGContinuedProcessingTask launch
        // handler FIRST, during launch, before anything can submit
        // — the PersonaSpike rule (registration is launch-only;
        // submitting an unregistered identifier aborts the process
        // in a scheduler assertion). The task is the visible
        // download layer (system pill / Dynamic Island); the
        // background URLSession below stays the transfer layer.
        #if canImport(BackgroundTasks)
        DownloadVisibility.registerHandler()
        #endif
        // Build 8: re-attach the model downloader at the app-delegate
        // level, not only from the SwiftUI view model. When iOS
        // relaunches the app in the background to deliver download
        // events, no view model may ever be created — the delegate
        // path is the only reliable one. restore() is guarded (no-op
        // while a run is active or nothing is incomplete), so the
        // view model's own restore call remains harmless.
        ModelDownloader.shared.restore()
        // Build 9: same delegate-level re-attach for the Gemma
        // writing model's background session.
        GemmaDownloader.shared.restore()
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        // Build 9: route by session identifier — each downloader
        // owns its session's completion handler.
        if identifier == GemmaDownloader.backgroundSessionIdentifier {
            GemmaDownloader.shared.setBackgroundCompletionHandler(completionHandler, for: identifier)
            GemmaDownloader.shared.restore()
            return
        }
        ModelDownloader.shared.setBackgroundCompletionHandler(completionHandler, for: identifier)
        // Build 8: a background-events relaunch also re-adopts any
        // still-running task and chains the next file's task from
        // the persisted state within this wake, instead of waiting
        // for the UI to appear.
        ModelDownloader.shared.restore()
    }
}
#endif

@main
struct SongSpikeApp: App {
    #if canImport(UIKit)
    @UIApplicationDelegateAdaptor(SpikeAppDelegate.self) private var appDelegate
    #endif

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
#else
@main
enum SongSpikeApp {
    static func main() {
        print("Song Spike needs SwiftUI; build it for iOS with xtool.")
    }
}
#endif
