import Foundation
import Testing

@testable import PipitAudio

@Suite("CascadeEchoCanceller")
struct CascadeEchoCancellerTests {
    /// A stage with memory, so a block handed over out of order or twice
    /// changes the answer: each output is the input minus a running average of
    /// what the stage has seen, plus a share of the call audio.
    private final class RunningStage: EchoCancelling {
        let blockFrames: Int
        let latencyFrames = 0
        let reportedRemovalDB: Double? = nil
        private let share: Float
        private var average: Float = 0

        init(blockFrames: Int, share: Float) {
            self.blockFrames = blockFrames
            self.share = share
        }

        func process(microphone: inout [Float], reference: [Float]) -> Bool {
            for index in microphone.indices {
                average = 0.9 * average + 0.1 * microphone[index]
                microphone[index] = microphone[index] - average + share * reference[index]
            }
            return true
        }
    }

    private func blocks(count: Int, size: Int) -> [(microphone: [Float], reference: [Float])] {
        var result: [(microphone: [Float], reference: [Float])] = []
        for block in 0..<count {
            var microphone = [Float](repeating: 0, count: size)
            var reference = [Float](repeating: 0, count: size)
            for index in 0..<size {
                let n = Double(block * size + index)
                microphone[index] = Float(sin(n * 0.01))
                reference[index] = Float(cos(n * 0.013))
            }
            result.append((microphone, reference))
        }
        return result
    }

    private func run(overlapBlocks: Int, input: [(microphone: [Float], reference: [Float])]) throws -> (
        output: [[Float]], latency: Int
    ) {
        // Stage blocks of different sizes, as the shipped pair has.
        let cascade = try #require(
            CascadeEchoCanceller(
                first: RunningStage(blockFrames: 256, share: 0.2),
                second: RunningStage(blockFrames: 128, share: 0.1),
                overlapBlocks: overlapBlocks
            ))
        var output: [[Float]] = []
        for block in input {
            var microphone = block.microphone
            #expect(cascade.process(microphone: &microphone, reference: block.reference))
            output.append(microphone)
        }
        return (output, cascade.latencyFrames)
    }

    @Test("overlapping the stages gives the same samples, two groups less a block later", arguments: [1, 3])
    func overlapGivesTheSameSamplesLater(group: Int) throws {
        let input = blocks(count: 40, size: 256)
        let sequential = try run(overlapBlocks: 0, input: input)
        let overlapped = try run(overlapBlocks: group, input: input)
        let delay = 2 * group - 1

        #expect(overlapped.latency == sequential.latency + delay * 256, "the extra delay is reported as latency")
        for block in 0..<delay {
            #expect(overlapped.output[block].allSatisfy { $0 == 0 }, "nothing has gone through both stages yet")
        }
        for block in delay..<input.count {
            #expect(overlapped.output[block] == sequential.output[block - delay], "block \(block)")
        }
    }

    @Test("one object cannot be both stages when they overlap")
    func oneObjectCannotBeBothOverlappedStages() {
        let stage = RunningStage(blockFrames: 256, share: 0.2)
        #expect(CascadeEchoCanceller(first: stage, second: stage, overlapBlocks: 2) == nil)
        #expect(CascadeEchoCanceller(first: stage, second: stage, overlapBlocks: 0) != nil)
    }

    /// A stage that refuses its third call.
    private final class RefusingStage: EchoCancelling {
        let blockFrames = 256
        let latencyFrames = 0
        let reportedRemovalDB: Double? = nil
        private var calls = 0
        func process(microphone: inout [Float], reference: [Float]) -> Bool {
            calls += 1
            return calls != 3
        }
    }

    @Test("after a refused group the cascade refuses everything and hands back nothing half-cleaned")
    func aRefusedGroupStopsTheCascade() throws {
        let cascade = try #require(
            CascadeEchoCanceller(
                first: RunningStage(blockFrames: 256, share: 0.2), second: RefusingStage(), overlapBlocks: 1))
        var results: [Bool] = []
        for block in blocks(count: 8, size: 256) {
            var microphone = block.microphone
            results.append(cascade.process(microphone: &microphone, reference: block.reference))
        }
        let firstRefusal = try #require(results.firstIndex(of: false))
        #expect(results[firstRefusal...].allSatisfy { !$0 }, "every block after the refusal is refused: \(results)")
    }
}
