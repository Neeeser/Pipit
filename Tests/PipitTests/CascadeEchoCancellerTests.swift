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
        (0..<count).map { block in
            (
                (0..<size).map { Float(sin(Double(block * size + $0) * 0.01)) },
                (0..<size).map { Float(cos(Double(block * size + $0) * 0.013)) }
            )
        }
    }

    private func run(overlapStages: Bool, input: [(microphone: [Float], reference: [Float])]) throws -> (
        output: [[Float]], latency: Int
    ) {
        // Stage blocks of different sizes, as the shipped pair has.
        let cascade = try #require(
            CascadeEchoCanceller(
                first: RunningStage(blockFrames: 256, share: 0.2),
                second: RunningStage(blockFrames: 128, share: 0.1),
                overlapStages: overlapStages
            ))
        var output: [[Float]] = []
        for block in input {
            var microphone = block.microphone
            #expect(cascade.process(microphone: &microphone, reference: block.reference))
            output.append(microphone)
        }
        return (output, cascade.latencyFrames)
    }

    @Test("overlapping the stages gives the same samples, one block later")
    func overlapGivesTheSameSamplesOneBlockLater() throws {
        let input = blocks(count: 40, size: 256)
        let sequential = try run(overlapStages: false, input: input)
        let overlapped = try run(overlapStages: true, input: input)

        #expect(overlapped.latency == sequential.latency + 256, "the extra block is reported as latency")
        #expect(overlapped.output[0].allSatisfy { $0 == 0 }, "nothing has gone through both stages yet")
        for block in 1..<input.count {
            #expect(overlapped.output[block] == sequential.output[block - 1], "block \(block)")
        }
    }
}
