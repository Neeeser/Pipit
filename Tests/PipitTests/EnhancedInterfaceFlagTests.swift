import Foundation
import Testing

@testable import PipitDetection

@Suite("EnhancedInterfaceFlag")
struct EnhancedInterfaceFlagTests {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ pid: pid_t, _ on: Bool) {
            lock.withLock { items.append("\(pid):\(on)") }
        }
        var all: [String] { lock.withLock { items } }
    }

    @Test("the flag is set once per process and cleared once")
    func setsAndClearsOnce() {
        let calls = Calls()
        let flag = EnhancedInterfaceFlag(
            isOn: { _ in false },
            apply: { pid, on in
                calls.add(pid, on)
                return 0
            }
        )
        flag.set(true, pid: 10)
        flag.set(true, pid: 10)
        flag.set(false, pid: 10)
        flag.set(false, pid: 10)
        #expect(calls.all == ["10:true", "10:false"])
    }

    @Test("clearing everything turns off each process Pipit turned on, and no other")
    func clearAll() {
        let calls = Calls()
        let flag = EnhancedInterfaceFlag(
            isOn: { _ in false },
            apply: { pid, on in
                calls.add(pid, on)
                return 0
            }
        )
        flag.set(true, pid: 10)
        flag.set(true, pid: 11)
        flag.set(false, pid: 11)
        flag.clearAll()
        flag.clearAll()
        #expect(calls.all == ["10:true", "11:true", "11:false", "10:false"])
    }

    /// Quitting clears the flag while a read may still be running on the
    /// detection queue; that read must not turn it back on after Pipit exits.
    @Test("after clearing for a stop, nothing turns the flag on until detection resumes")
    func noSetAfterStop() {
        let calls = Calls()
        let flag = EnhancedInterfaceFlag(
            isOn: { _ in false },
            apply: { pid, on in
                calls.add(pid, on)
                return 0
            }
        )
        flag.set(true, pid: 10)
        flag.clearAll()
        flag.set(true, pid: 10)
        #expect(calls.all == ["10:true", "10:false"])
        flag.resume()
        flag.set(true, pid: 10)
        #expect(calls.all == ["10:true", "10:false", "10:true"])
    }

    /// VoiceOver or another assistive tool may have turned it on already;
    /// turning it off then would break that tool.
    @Test("a flag that was already on is left alone, and never cleared")
    func alreadyOnIsLeftAlone() {
        let calls = Calls()
        let flag = EnhancedInterfaceFlag(
            isOn: { _ in true },
            apply: { pid, on in
                calls.add(pid, on)
                return 0
            }
        )
        flag.set(true, pid: 10)
        flag.set(false, pid: 10)
        flag.clearAll()
        #expect(calls.all.isEmpty)
    }

    /// A read on the detection queue can have recorded the process and be
    /// about to write when Pipit stops: the stop must still win.
    @Test("a stop that lands between recording a process and writing still leaves the flag off")
    func stopDuringWrite() {
        let calls = Calls()
        let box = FlagBox()
        let flag = EnhancedInterfaceFlag(
            isOn: { _ in false },
            apply: { pid, on in
                // The stop lands after the process was recorded and before
                // this write reaches Teams.
                if on, calls.all.isEmpty { box.flag?.clearAll() }
                calls.add(pid, on)
                return 0
            }
        )
        box.flag = flag
        flag.set(true, pid: 10)
        #expect(calls.all.last == "10:false")
    }

    /// Detection's start runs a stop and then a resume; both can land while a
    /// read's write is in flight.
    @Test("a stop and a restart that land during a write still leave the flag off")
    func restartDuringWrite() {
        let calls = Calls()
        let box = FlagBox()
        let flag = EnhancedInterfaceFlag(
            isOn: { _ in false },
            apply: { pid, on in
                if on, calls.all.isEmpty {
                    box.flag?.clearAll()
                    box.flag?.resume()
                }
                calls.add(pid, on)
                return 0
            }
        )
        box.flag = flag
        flag.set(true, pid: 10)
        #expect(calls.all.last == "10:false")
    }

    private final class FlagBox: @unchecked Sendable {
        var flag: EnhancedInterfaceFlag?
    }
}
