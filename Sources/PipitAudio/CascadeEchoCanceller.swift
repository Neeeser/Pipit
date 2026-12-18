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
/// With `overlapStages`, the first stage works on a block while the second
/// finishes the one before it, on another core. Each stage still sees the same
/// samples in the same order, so the output is the same as without it, one
/// block later. A recording cleaned after the call takes about as long as its
/// slower stage instead of both together. A live caller leaves it off, because
/// it adds a block of delay and a second busy core beside the capture.
public final class CascadeEchoCanceller: EchoCancelling {
    public let blockFrames: Int
    public let latencyFrames: Int
    public var reportedRemovalDB: Double? { first.reportedRemovalDB ?? second.reportedRemovalDB }

    private let first: any EchoCancelling
    private let second: any EchoCancelling
    private let overlapStages: Bool
    /// The first stage's output for the previous block and the call audio that
    /// goes with it, waiting for the second stage. Empty until a block has gone
    /// through the first stage.
    private var handedOn: (microphone: [Float], reference: [Float])?
    /// One thread for the first stage for the life of the cascade. LocalVQE
    /// keeps working buffers in `thread_local` storage, so a stage that moved
    /// between threads, as blocks on a dispatch queue can, would read buffers
    /// another thread left behind and clean differently.
    private var worker: StageThread?

    deinit { worker?.finish() }

    /// Nil when one stage's block does not divide the other's.
    public init?(first: any EchoCancelling, second: any EchoCancelling, overlapStages: Bool = false) {
        let a = first.blockFrames
        let b = second.blockFrames
        guard a > 0, b > 0, a % b == 0 || b % a == 0 else { return nil }
        self.first = first
        self.second = second
        self.overlapStages = overlapStages
        blockFrames = max(a, b)
        latencyFrames = first.latencyFrames + second.latencyFrames + (overlapStages ? max(a, b) : 0)
    }

    public func process(microphone: inout [Float], reference: [Float]) -> Bool {
        guard microphone.count == blockFrames, reference.count == blockFrames else { return false }
        guard overlapStages else {
            return run(first, microphone: &microphone, reference: reference)
                && run(second, microphone: &microphone, reference: reference)
        }
        // The first stage takes this block on the worker. This thread gives the
        // second stage the block the first finished last time, and returns that.
        let job = FirstStageJob(stage: first, size: blockFrames, microphone: microphone, reference: reference)
        let thread = worker ?? StageThread()
        worker = thread
        thread.start(job)
        var secondSucceeded = true
        if var previous = handedOn {
            secondSucceeded = run(second, microphone: &previous.microphone, reference: previous.reference)
            microphone = previous.microphone
        } else {
            // Nothing has been through the first stage yet. The caller drops
            // this block's worth of output as latency.
            microphone = [Float](repeating: 0, count: blockFrames)
        }
        thread.wait()
        guard job.succeeded, secondSucceeded else { return false }
        let incoming = job.microphone
        handedOn = (incoming, reference)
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
