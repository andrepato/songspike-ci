import Foundation

/// Build 10 (review synthesis fix 1): the ONE serial queue every
/// SHA-256 in the app runs on — deferred download validation, the
/// launch/repair scan, and the Gemma validation — at `.utility`
/// QoS. The Build 9 code hashed on two default-QoS queues plus a
/// scan thread, so two multi-GB hashes could saturate a phone's
/// performance cores WHILE a transfer was writing (both external
/// reviewers' #1 whole-phone-slowdown cause, cross-checked).
///
/// Gate rule (synthesis): never hash while a transfer is active —
/// UNLESS a BGContinuedProcessingTask grant is live, because that
/// grant exists precisely to cover the app's own hashing/chaining
/// work next to the transfers. Jobs submitted while gated wait on
/// the serial queue (in submission order) and drain at the first
/// transfer gap or under the grant. Hashing never blocks a
/// delegate callback: every caller submits and returns.
enum HashScheduler {

    private static let queue = DispatchQueue(
        label: "com.andrepato.songspike.hash", qos: .utility)

    static func submit(_ work: @escaping @Sendable () -> Void) {
        queue.async {
            while Self.gated() {
                Thread.sleep(forTimeInterval: 2)
            }
            work()
        }
    }

    private static func gated() -> Bool {
        guard TransferActivity.anyActive else { return false }
        #if canImport(UIKit)
        if DownloadVisibility.hasActiveTask { return false }
        #endif
        return true
    }
}

/// Shared "a download transfer is in flight right now" flag, fed
/// by both downloaders (set when a task becomes the active
/// transfer, cleared at its terminal callback / run end). A
/// counter, so the two downloaders can't clear each other's mark.
enum TransferActivity {

    private static let lock = NSLock()
    private nonisolated(unsafe) static var count = 0

    static func begin() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    static func end() {
        lock.lock()
        count = max(0, count - 1)
        lock.unlock()
    }

    static var anyActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return count > 0
    }
}
