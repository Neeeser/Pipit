import ApplicationServices
import PipitCore
import os

/// Tracks the processes `AXEnhancedUserInterface` was turned on for, so Pipit
/// turns it off again for exactly those, once per change.
///
/// A relaunched app has a new pid, so it is set again. A process that already
/// had the flag on, from VoiceOver or another assistive tool, is left alone:
/// turning it off would break that tool.
final class EnhancedInterfaceFlag: Sendable {
    /// Whether the flag is on for a process now.
    private let isOn: @Sendable (pid_t) -> Bool
    /// Writes the flag for a process and returns the raw `AXError` code.
    private let apply: @Sendable (pid_t, Bool) -> Int32
    private struct State {
        var pids: Set<pid_t> = []
        /// Cleared for a stop: a read still running on the detection queue
        /// must not turn the flag back on after Pipit stops or quits.
        var stopped = false
        /// Counts stops, so a write can tell one happened while it ran, even
        /// when detection has started again since.
        var stops = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(isOn: @escaping @Sendable (pid_t) -> Bool, apply: @escaping @Sendable (pid_t, Bool) -> Int32) {
        self.isOn = isOn
        self.apply = apply
    }

    func set(_ on: Bool, pid: pid_t) {
        if on {
            let isOurs = state.withLock { !$0.stopped && $0.pids.contains(pid) }
            let stopped = state.withLock { $0.stopped }
            guard !isOurs, !stopped, !isOn(pid) else { return }
            let recordedAt: Int? = state.withLock { state in
                guard !state.stopped, state.pids.insert(pid).inserted else { return nil }
                return state.stops
            }
            guard let recordedAt else { return }
            write(true, pid: pid)
            // A stop that landed between recording the process and this write
            // has already cleared; undo the write so the stop wins.
            let stoppedSince = state.withLock { $0.stops != recordedAt }
            if stoppedSince { write(false, pid: pid) }
        } else {
            let removed = state.withLock { $0.pids.remove(pid) != nil }
            guard removed else { return }
            write(false, pid: pid)
        }
    }

    /// Turns the flag off for every process Pipit turned it on for, and keeps
    /// it off until `resume`.
    func clearAll() {
        let cleared = state.withLock { state in
            defer {
                state.pids.removeAll()
                state.stopped = true
                state.stops += 1
            }
            return state.pids.sorted()
        }
        for pid in cleared { write(false, pid: pid) }
    }

    /// Lets detection turn the flag on again, when it starts.
    func resume() {
        state.withLock { $0.stopped = false }
    }

    /// The result code is logged as a state, never anything from the app.
    private func write(_ on: Bool, pid: pid_t) {
        let result = apply(pid, on)
        Log.detection.notice(
            "accessibility enhanced interface \(on ? "set" : "cleared", privacy: .public) result=\(result)"
        )
    }
}
