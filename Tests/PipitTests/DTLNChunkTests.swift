import Foundation
import Testing

@testable import PipitAudio

@Suite("DTLN chunked")
struct DTLNChunkTests {
    @Test("computing the network a chunk at a time gives the per-hop output, later by the chunk")
    func chunkedMatchesPerHop() throws {
        let models = try EchoModels.modelDirectory()
        let weights = try DTLNCanceller.Weights(directory: models, name: EchoModels.networkModel)
        let chunk = 8
        let perHop = try DTLNCanceller(weights: weights)
        let chunked = try DTLNCanceller(weights: weights, chunkHops: chunk)
        #expect(chunked.latencyFrames == perHop.latencyFrames + (chunk - 1) * DTLNCanceller.hop)

        // Three chunks and a bit of a microphone that holds the call audio
        // and something of its own, so both masks have work to do.
        let hops = 3 * chunk + 5
        var expected: [[Float]] = []
        var actual: [[Float]] = []
        for hop in 0..<hops {
            let played = (0..<DTLNCanceller.hop).map { index -> Float in
                let n = Double(hop * DTLNCanceller.hop + index)
                return Float(0.3 * sin(n * 0.031) + 0.1 * sin(n * 0.17))
            }
            let heard = (0..<DTLNCanceller.hop).map { index -> Float in
                let n = Double(hop * DTLNCanceller.hop + index)
                return 0.5 * played[index] + Float(0.2 * sin(n * 0.007) * cos(n * 0.05))
            }
            var one = heard
            #expect(perHop.process(microphone: &one, reference: played))
            expected.append(one)
            var two = heard
            #expect(chunked.process(microphone: &two, reference: played))
            actual.append(two)
        }
        for hop in 0..<(chunk - 1) {
            #expect(actual[hop].allSatisfy { $0 == 0 }, "no chunk is complete yet")
        }
        var largest: Float = 0
        for hop in (chunk - 1)..<hops - (hops % chunk) {
            for (a, b) in zip(actual[hop], expected[hop - (chunk - 1)]) { largest = max(largest, abs(a - b)) }
        }
        // The products are summed in another order, so they agree to rounding.
        #expect(largest < 1e-5, "largest difference \(largest)")
    }
}
