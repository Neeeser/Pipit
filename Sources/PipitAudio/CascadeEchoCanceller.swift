import Foundation

/// Two cancellers in series: the first takes the bulk of the echo out, the
/// second works on what it leaves.
///
/// The pass Pipit ships is LocalVQE's adaptive filter followed by DTLN-aec.
/// The filter lines the call audio up and removes the linear part of the echo
/// path; the network removes what a linear filter cannot, the distortion a
/// laptop speaker adds when it is loud. Measured on the bake-off of 10
/// October 2026 (`Benchmarks/aec`): on clips with a nonlinear call audio the pair
/// kept 76.6% of the user's words against 60.4% for the previous canceller.
///
/// The block is the two cancellers' blocks combined, so a caller feeds one
/// size and each stage sees whole blocks of its own.
///
/// With `overlapBlocks`, the first stage works on a group of that many blocks
/// while the second finishes the group before it, on another core. Each stage
/// still sees the same samples in the same order, so the output is the same
/// as without it, later by two groups less a block. A recording cleaned after
/// the call takes about as long as its slower stage instead of both together.
/// A group as long as the second stage's own chunk keeps that stage's burst of
/// work beside a whole group of the first stage's. A live caller leaves it at
/// zero, because it adds delay and a second busy core beside the capture.
public final class CascadeEchoCanceller: EchoCancelling {
    public let blockFrames: Int
    public let latencyFrames: Int
    public var reportedRemovalDB: Double? { first.reportedRemovalDB ?? second.reportedRemovalDB }

    private let first: any EchoCancelling
    private let second: any EchoCancelling
    private let overlapBlocks: Int
    /// Blocks received for the group that is filling.
    private var incoming: (microphone: [Float], reference: [Float]) = ([], [])
    /// The first stage's output for the previous group and the call audio that
    /// goes with it, waiting for the second stage.
    private var handedOn: (microphone: [Float], reference: [Float])?
    /// Cleaned samples not yet handed back.
    private var ready: [Float] = []
    /// A stage refused a group, after which the cascade refuses everything.
    private var refused = false
    /// One thread for the first stage for the life of the cascade. With the
    /// filter on a serial dispatch queue, whose blocks can run on different
    /// threads, a 35-minute recording came out slightly different from the
    /// sequential pass; on one thread it matched it exactly. LocalVQE keeps
    /// some working buffers in `thread_local` storage, which is the likely
    /// reason, though which buffer carries over was not found.
    private var worker: StageThread?

    deinit { worker?.finish() }

    /// Nil when one stage's block does not divide the other's, or when one
    /// object is both overlapped stages.
    ///
    /// The cascade owns both stages: with `overlapBlocks` the first runs on
    /// another thread, so neither may be used anywhere else while it runs.
    public init?(first: any EchoCancelling, second: any EchoCancelling, overlapBlocks: Int = 0) {
        let a = first.blockFrames
        let b = second.blockFrames
        guard a > 0, b > 0, a % b == 0 || b % a == 0, overlapBlocks >= 0 else { return nil }
        // Overlapped, the two stages run at the same time on two threads, so
        // they must be two objects.
        guard overlapBlocks == 0 || first !== second else { return nil }
        self.first = first
        self.second = second
        self.overlapBlocks = overlapBlocks
        blockFrames = max(a, b)
        let groupDelay = overlapBlocks > 0 ? (2 * overlapBlocks - 1) * max(a, b) : 0
        latencyFrames = first.latencyFrames + second.latencyFrames + groupDelay
    }

    public func process(microphone: inout [Float], reference: [Float]) -> Bool {
        guard microphone.count == blockFrames, reference.count == blockFrames else { return false }
        guard !refused else { return false }
        guard overlapBlocks > 0 else {
            return run(first, microphone: &microphone, reference: reference)
                && run(second, microphone: &microphone, reference: reference)
        }
        incoming.microphone += microphone
        incoming.reference += reference
        if incoming.microphone.count == overlapBlocks * blockFrames {
            guard overlapGroup() else { return false }
        }
        // Nothing has been through both stages until the second group is
        // whole. The caller drops that much output as latency.
        if ready.count >= blockFrames {
            microphone = Array(ready[0..<blockFrames])
            ready.removeFirst(blockFrames)
        } else {
            microphone = [Float](repeating: 0, count: blockFrames)
        }
        return true
    }

    /// The first stage takes the group just filled on the worker. This thread
    /// gives the second stage the group the first finished last time.
    private func overlapGroup() -> Bool {
        let size = incoming.microphone.count
        let job = FirstStageJob(
            stage: first, size: size, microphone: incoming.microphone, reference: incoming.reference)
        let thread = worker ?? StageThread()
        worker = thread
        thread.start(job)
        var secondSucceeded = true
        var finished: [Float] = []
        if var previous = handedOn {
            secondSucceeded = Self.runStage(
                second, size: previous.microphone.count, microphone: &previous.microphone,
                reference: previous.reference)
            finished = previous.microphone
        }
        thread.wait()
        let group = incoming.reference
        incoming = ([], [])
        guard job.succeeded, secondSucceeded else {
            // Neither stage's state matches the audio any more, so nothing
            // half-cleaned is handed back and every later block is refused.
            refused = true
            handedOn = nil
            ready = []
            return false
        }
        ready += finished
        handedOn = (job.microphone, group)
        return true
    }

    private func run(_ stage: any EchoCancelling, microphone: inout [Float], reference: [Float]) -> Bool {
        Self.runStage(stage, size: blockFrames, microphone: &microphone, reference: reference)
    }

    /// One stage over the whole block, in that stage's own block size.
    fileprivate static func runStage(
        _ stage: any EchoCancelling, size blockFrames: Int, microphone: inout [Float], reference: [Float]
    ) -> Bool {
        let size = stage.blockFrames
        var offset = 0
        while offset < blockFrames {
            var piece = Array(microphone[offset..<(offset + size)])
            let played = Array(reference[offset..<(offset + size)])
            guard stage.process(microphone: &piece, reference: played) else { return false }
            microphone.replaceSubrange(offset..<(offset + size), with: piece)
            offset += size
        }
        return true
    }
}

/// One block's work for the first stage, handed to the worker thread.
///
/// Unchecked because the compiler cannot see the ordering that makes it safe:
/// `process` creates the job, the worker alone touches it until it signals the
/// semaphore, and `process` reads it only after waiting on that semaphore. The
/// stage itself is used by the worker alone while overlap is on.
private final class FirstStageJob: @unchecked Sendable {
    let stage: any EchoCancelling
    let size: Int
    let reference: [Float]
    var microphone: [Float]
    var succeeded = false

    init(stage: any EchoCancelling, size: Int, microphone: [Float], reference: [Float]) {
        self.stage = stage
        self.size = size
        self.microphone = microphone
        self.reference = reference
    }

    func run() {
        succeeded = CascadeEchoCanceller.runStage(stage, size: size, microphone: &microphone, reference: reference)
    }
}

/// A thread that runs one job at a time for the cascade and waits for the next.
///
/// Unchecked for the same reason as the job: `job` is written by the caller
/// only before `start` signals, and read by the thread only after it wakes.
private final class StageThread: @unchecked Sendable {
    private let ready = DispatchSemaphore(value: 0)
    private let done = DispatchSemaphore(value: 0)
    private var job: FirstStageJob?

    init() {
        let thread = Thread { [self] in
            while true {
                ready.wait()
                guard let job else { return }
                job.run()
                done.signal()
            }
        }
        thread.qualityOfService = .utility
        thread.name = "pipit.echo.first-stage"
        thread.start()
    }

    func start(_ job: FirstStageJob) {
        self.job = job
        ready.signal()
    }

    func wait() { done.wait() }

    /// Ends the thread. A nil job is the signal to return.
    func finish() {
        job = nil
        ready.signal()
    }
}
