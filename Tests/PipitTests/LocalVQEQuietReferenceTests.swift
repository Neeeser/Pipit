import Foundation
import Testing

@testable import PipitAudio

/// The adaptive filter never hands on a microphone louder than it was.
///
/// While a person talks over call audio that is silent or a faint noise floor,
/// the filter adapts to it, and subtracts something far louder than the
/// microphone once the call audio returns. The signals here are synthetic:
/// speech-shaped noise for both talkers, a short decaying echo path, and a
/// room noise floor.
@Suite("LocalVQE after quiet call audio")
struct LocalVQEQuietReferenceTests {
    /// SplitMix64 with Box-Muller, so the signals are the same on every run.
    private struct Noise {
        var state: UInt64
        mutating func uniform() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return (Double(z >> 11) + 0.5) / Double(1 << 53)
        }
        mutating func gaussian() -> Float {
            Float((-2 * log(uniform())).squareRoot() * cos(2 * Double.pi * uniform()))
        }
        mutating func floor(_ count: Int, dBFS: Float) -> [Float] {
            let scale = pow(10, dBFS / 20)
            return (0..<count).map { _ in gaussian() * scale }
        }
        /// Noise shaped by a four-syllables-a-second envelope, at `dBFS`.
        mutating func talker(_ count: Int, dBFS: Float) -> [Float] {
            var shaped = [Float](repeating: 0, count: count)
            var previous: (Float, Float) = (0, 0)
            for index in 0..<count {
                let white = gaussian()
                let envelope = max(Float(sin(2 * Double.pi * 4 * Double(index) / 16_000)), 0)
                shaped[index] = (white + 0.9 * previous.0 + 0.5 * previous.1) * envelope
                previous = (white, previous.0)
            }
            let rms = (shaped.reduce(0) { $0 + $1 * $1 } / Float(count)).squareRoot()
            let scale = pow(10, dBFS / 20) / max(rms, 1e-12)
            return shaped.map { $0 * scale }
        }
    }

    private static func level(_ samples: ArraySlice<Float>) -> Float {
        10 * log10(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count) + 1e-12)
    }

    /// The call audio before the far end speaks: a noise floor in dBFS, or
    /// exact silence.
    @Test(
        "talking over quiet call audio does not make the filter add sound when the call resumes",
        arguments: [Float(-120), -.infinity])
    func quietFloorThenCallAudio(floor: Float) throws {
        let rate = 16_000
        var noise = Noise(state: 1)
        let lead = 20 * rate
        let call = 10 * rate
        let farEnd = noise.talker(call, dBFS: -20)
        // A decaying echo path with a 40-sample delay, heard at a twentieth.
        var path = [Float](repeating: 0, count: 400)
        for tap in 0..<400 { path[tap] = noise.gaussian() * Float(exp(-Double(tap) / 60)) }
        path[40] += 1
        let norm = path.reduce(0) { $0 + $1 * $1 }.squareRoot()
        var echo = [Float](repeating: 0, count: call)
        for index in 0..<call {
            var sum: Float = 0
            for tap in 0..<min(400, index + 1) { sum += path[tap] * farEnd[index - tap] }
            echo[index] = 0.05 * sum / norm
        }
        let room = noise.floor(lead + call, dBFS: -70)
        let nearEnd = noise.talker(lead, dBFS: -26)
        var microphone = [Float](repeating: 0, count: lead + call)
        for index in 0..<(lead + call) {
            microphone[index] = room[index] + (index < lead ? nearEnd[index] : echo[index - lead])
        }
        let quiet = floor.isFinite ? noise.floor(lead, dBFS: floor) : [Float](repeating: 0, count: lead)
        let reference = quiet + farEnd

        let canceller = try #require(
            LocalVQECanceller(
                model: try EchoModels.modelDirectory().appendingPathComponent(EchoModels.filterModel),
                sampleRate: rate, filterOnlyLatency: true))
        let block = canceller.blockFrames
        var output: [Float] = []
        var offset = 0
        while offset + block <= microphone.count {
            var piece = Array(microphone[offset..<(offset + block)])
            #expect(canceller.process(microphone: &piece, reference: Array(reference[offset..<(offset + block)])))
            output += piece
            offset += block
        }

        let heard = Self.level(microphone[lead..<output.count])
        let cleaned = Self.level(output[lead...])
        #expect(cleaned <= heard + 1, "cleaned \(cleaned) dBFS against \(heard) dBFS heard while the call audio played")
        #expect(output[lead...].allSatisfy { abs($0) <= 1 }, "nothing past full scale")
    }
}
