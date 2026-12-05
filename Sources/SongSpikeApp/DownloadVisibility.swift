import Foundation
#if canImport(UIKit)
import UIKit
import BackgroundTasks

/// Build 10: the VISIBLE background layer for downloads —
/// a BGContinuedProcessingTask (iOS 26) wrapped around the active
/// model downloads, ported from PersonaSpike's production arm C
/// (BackgroundManagers.swift) and adapted from generation to
/// download progress.
///
/// Why this exists, in André's words: SongSpike had background
/// URLSession since Build 2 — transfers continue invisibly — but
/// no BGContinuedProcessingTask, so there was no system popup /
/// Dynamic Island pill with the task's title, progress and stop
/// affordance while he was elsewhere on the phone. He "couldn't
/// see" BCBackground because there was nothing to see. This layer
/// is the visibility: the system renders the pill; the background
/// URLSession remains the transfer layer underneath.
///
/// Division of labour, kept strict:
/// - Background URLSession (Builds 2/8/9) moves the bytes. It is
///   unaffected if this task expires, is cancelled from the pill,
///   or was never submitted — in-app state stays the downloaders'
///   own truth either way.
/// - This task only reports: title, subtitle, progress fraction.
///   Expiration completes the SYSTEM task (success: false) and
///   detaches it; the downloads continue.
///
/// Identifier discipline (PersonaSpike's build-4 crash lesson):
/// ONE fixed identifier, registered at launch in the app delegate
/// before anything can submit; submit() never registers, and a
/// submission without a confirmed launch registration is skipped
/// (submitting an unregistered identifier aborts the process in a
/// BGTaskScheduler assertion that Swift cannot catch). The exact
/// identifier AND its wildcard form both live in Info.plist's
/// BGTaskSchedulerPermittedIdentifiers — the wildcard is a plist
/// permission pattern only, never a registration/submission key.

/// Box around the system task so the downloaders never touch
/// BackgroundTasks types directly.
final class DownloadTaskBox: @unchecked Sendable {
    let task: BGContinuedProcessingTask
    private(set) var title: String
    private let completeLock = NSLock()
    private var didComplete = false
    private var lastUnits: Int64 = -1
    private var lastSubtitle: String?
    private var lastReportAt = Date.distantPast

    init(_ task: BGContinuedProcessingTask, title: String) {
        self.task = task
        self.title = title
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = 0
    }

    /// Progress reports are frequent (every snapshot emit); forward
    /// at most one per second, or when the fraction moved ≥ 0.5 %
    /// or the subtitle changed — the pill does not need more.
    func report(fraction: Double, subtitle: String) {
        // Never report 100% before the download is truly done.
        let units = Int64(min(0.999, max(0, fraction)) * 1000)
        let now = Date()
        let shouldForward = completeLock.withLock {
            if didComplete { return false }
            let moved = abs(units - lastUnits) >= 5
            let changed = subtitle != lastSubtitle
            let stale = now.timeIntervalSince(lastReportAt) >= 1
            guard moved || changed || stale else { return false }
            lastUnits = units
            lastSubtitle = subtitle
            lastReportAt = now
            return true
        }
        guard shouldForward else { return }
        task.progress.completedUnitCount = units
        task.updateTitle(title, subtitle: subtitle)
    }

    /// Build 10 (generation engagement): retitle mid-flight — the
    /// create chain starts as "Creating a song" and becomes
    /// "Creating '<title>'" the moment Gemma's writing lands.
    func retitle(_ newTitle: String) {
        let subtitle: String? = completeLock.withLock {
            if didComplete { return nil }
            title = newTitle
            return lastSubtitle
        }
        guard let subtitle else { return }
        task.updateTitle(newTitle, subtitle: subtitle)
    }

    /// Idempotent (PersonaSpike build-3 fix): expiration and the
    /// downloaders' finish paths can both reach completion —
    /// setTaskCompleted must be called exactly once per task.
    func complete(success: Bool) {
        let first: Bool = completeLock.withLock {
            if didComplete { return false }
            didComplete = true
            return true
        }
        guard first else { return }
        if success { task.progress.completedUnitCount = 1000 }
        task.setTaskCompleted(success: success)
    }
}

enum DownloadVisibility {
    /// The one identifier this app ever submits — fixed, not
    /// unique per run (one download task at a time is the design;
    /// resubmitting while one is queued replaces the request).
    static let taskID = "com.andrepato.songspike.download"
    /// The wildcard form is a *permission pattern* and belongs
    /// ONLY in Info.plist (BGTaskSchedulerPermittedIdentifiers).
    static let wildcardID = "com.andrepato.songspike.download.*"

    private static let lock = NSLock()
    // All three statics below are accessed ONLY under `lock`
    // (every entry point wraps its access in lock.withLock), hence
    // nonisolated(unsafe) — the same pattern as registeredStorage
    // below. (CI's Swift 6 strict-concurrency pass flagged these
    // three on the first BG build; the lock discipline was already
    // in place.)
    private nonisolated(unsafe) static var box: DownloadTaskBox?
    /// Which processes currently own the visible task
    /// ("bundles" / "gemma" — downloads only: Build 11's
    /// foreground-only contract for song creation means the create
    /// chain deliberately does NOT own the pill; a pill invites
    /// leaving the app, and leaving stops the song). The system
    /// task completes when the last owner ends.
    private nonisolated(unsafe) static var owners: Set<String> = []
    private nonisolated(unsafe) static var title = "SongSpike models"

    private nonisolated(unsafe) static var registeredStorage = false
    private static let registerLock = NSLock()
    /// True only when BGTaskScheduler.register has actually
    /// returned true in this process — set from the return value,
    /// never assumed in advance.
    static var isRegistered: Bool { registerLock.withLock { registeredStorage } }
    private static func setRegistered(_ value: Bool) {
        registerLock.withLock { registeredStorage = value }
    }

    /// Register the launch handler for taskID. Called
    /// unconditionally from the app delegate's
    /// didFinishLaunchingWithOptions — during launch, before any
    /// UI can submit — and on every launch, because the scheduler's
    /// registration table is per-process and the system may launch
    /// the app in the background to deliver the task. Idempotent
    /// within a process.
    @discardableResult
    static func registerHandler() -> Bool {
        if isRegistered { return true }
        let ok = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: taskID, using: nil
        ) { task in
            guard let continued = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            log("task delivered by system (\(continued.identifier))")
            let delivered = DownloadTaskBox(continued, title: currentTitle())
            lock.withLock { box = delivered }
            continued.expirationHandler = {
                log("EXPIRATION handler fired — detaching; URLSession transfers continue")
                delivered.complete(success: false)
                lock.withLock {
                    if box === delivered { box = nil }
                    owners = []
                }
            }
            // A task delivered on a fresh launch exists to show a
            // download that is still running (the downloaders'
            // restore runs in the same launch). If nothing is
            // downloading, there is nothing to show: complete it.
            DispatchQueue.main.async {
                // Build 11 (review A1): the activity check must
                // consider EVERY owner, not just the downloaders.
                // Build 10 checked only the two downloaders, so a
                // task owned by a non-download process was completed
                // by its own delivery handler the moment it arrived
                // — the create chain's pill never survived in the
                // common path. (Build 11's foreground-only contract
                // means "create" no longer submits at all; the
                // owner check stays as the defence for any owner.)
                let anyOwner = lock.withLock { !owners.isEmpty }
                let anyActive = anyOwner
                    || ModelDownloader.shared.isRunActive()
                    || GemmaDownloader.shared.isRunActive()
                if !anyActive {
                    log("delivered task found no active work — completing")
                    delivered.complete(success: true)
                    lock.withLock {
                        if box === delivered { box = nil }
                    }
                }
            }
        }
        setRegistered(ok)
        log("registered: \(taskID) → \(ok)")
        return ok
    }

    private static func currentTitle() -> String {
        lock.withLock { title }
    }

    /// Build 10 (synthesis fix 1): a continued-processing grant is
    /// live right now (the system delivered a task and it has not
    /// completed/expired). The hash scheduler treats a live grant
    /// as permission to hash alongside transfers — covering the
    /// app's own work is what the grant is for.
    static var hasActiveTask: Bool {
        lock.withLock { box != nil }
    }

    /// A user-initiated download started: submit the continued
    /// task so the system pill appears when André leaves the app.
    /// Called only from foreground user actions (Download tap,
    /// Create tap, Repair) — never from a background relaunch.
    /// Defensive (PersonaSpike build 5/6): submission happens only
    /// after a confirmed launch registration in this process;
    /// without one, skip — the download proceeds invisibly, as
    /// before, rather than risking the scheduler's assertion.
    static func begin(owner: String, title newTitle: String, subtitle: String) {
        let alreadyOwned = lock.withLock { () -> Bool in
            title = newTitle
            return !owners.insert(owner).inserted
        }
        if alreadyOwned { return }
        let hasBox = lock.withLock { box != nil }
        if hasBox { return }  // system task already delivered; just own it
        guard isRegistered else {
            log("SUBMIT SKIPPED \(taskID): no launch registration in this process")
            return
        }
        let request = BGContinuedProcessingTaskRequest(
            identifier: taskID, title: newTitle, subtitle: subtitle)
        request.strategy = .queue
        do {
            try BGTaskScheduler.shared.submit(request)
            log("SUBMIT OK \(taskID) (owner \(owner))")
        } catch {
            log("SUBMIT FAILED \(taskID): \(error.localizedDescription)")
        }
    }

    /// Forward a downloader's progress to the system task, if the
    /// system has delivered one. Called from the downloaders'
    /// snapshot emission — cheap and safe from any queue.
    static func report(owner: String, fraction: Double, subtitle: String) {
        let current = lock.withLock { box }
        current?.report(fraction: fraction, subtitle: subtitle)
    }

    /// Build 10: retitle the live task (and the stored title a
    /// later delivery would use) — used by the create chain when
    /// the written song's title arrives.
    static func updateTitle(_ newTitle: String) {
        let current = lock.withLock { () -> DownloadTaskBox? in
            title = newTitle
            return box
        }
        current?.retitle(newTitle)
    }

    /// A download run ended. When the last owner ends, complete
    /// the system task (if delivered) and cancel any still-queued
    /// request so a finished download never launches the app later
    /// just to show a pill for nothing.
    static func end(owner: String, success: Bool) {
        // Build 11 (review A17): the emptiness decision is made
        // INSIDE the lock and carried out as a value — Build 10
        // re-read the owners set outside its lock after the locked
        // closure, exactly what this type's own comment forbids.
        let outcome: (becameEmpty: Bool, finished: DownloadTaskBox?) = lock.withLock {
            owners.remove(owner)
            guard owners.isEmpty else { return (false, nil) }
            let current = box
            box = nil
            return (true, current)
        }
        guard outcome.becameEmpty else { return }
        outcome.finished?.complete(success: success)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskID)
    }

    /// One-line evidence trail in Documents/bg-task-log.jsonl —
    /// same Documents family as the other diagnostics, reachable
    /// via file sharing. print() alone goes nowhere on TestFlight.
    private static func log(_ message: String) {
        print("SongSpike BG: \(message)")
        guard let documents = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }
        let line: [String: Any] = [
            "date": ISO8601DateFormatter().string(from: Date()),
            "message": message,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: line, options: [.sortedKeys]) else {
            return
        }
        let url = documents.appendingPathComponent("bg-task-log.jsonl")
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.write(contentsOf: Data("\n".utf8))
        } else {
            var lineData = data
            lineData.append(Data("\n".utf8))
            try? lineData.write(to: url, options: [.atomic])
        }
    }
}
#endif
