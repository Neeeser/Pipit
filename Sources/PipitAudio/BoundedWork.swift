import Foundation
import PipitCore

/// Runs teardown work that can block, without letting it block the caller for
/// longer than a timeout.
///
/// Stopping a capture session or an aggregate device whose hardware has just
/// vanished can block indefinitely. Both tracks' recovery runs on one serial
/// queue, so a microphone teardown that hung there also froze the call audio's
/// recovery, arming and stopping. The work runs on its own queue instead; if
/// it has not finished in time the caller moves on and the work completes, or
/// stays stuck, where it cannot hold anything else up.
enum BoundedWork {
    @discardableResult
    static func run(
        on queue: DispatchQueue, timeout: TimeInterval, label: StaticString,
        _ work: @escaping @Sendable () -> Void
    ) -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.async {
            work()
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .timedOut else { return true }
        Log.capture.error("\(label, privacy: .public) did not finish within the timeout; continuing without it")
        return false
    }
}
