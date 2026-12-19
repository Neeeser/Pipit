import AVFoundation
import Foundation
import PipitAudio
import PipitServices
import Testing

/// A canceller that hands each sample back `latencyFrames` later and changes
/// nothing else, so what reaches the file can be compared with what went in.
private final class DelayingCanceller: EchoCancelling {
    let blockFrames = 160
    let latencyFrames: Int
    var reportedRemovalDB: Double? { nil }
    private var held: [Float]

    init(latencyFrames: Int) {
        self.latencyFrames = latencyFrames
        held = [Float](repeating: 0, count: latencyFrames)
    }

    func process(microphone: inout [Float], reference: [Float]) -> Bool {
        held += microphone
        microphone = Array(held.prefix(blockFrames))
        held.removeFirst(blockFrames)
        return true
    }
}

@Suite("Echo pass end of recording", .tags(.slow))
struct EchoPassEndOfRecordingTests {
    private static func writeTone(to url: URL, frames: Int, amplitude: Float) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<frames { samples[index] = amplitude * Float(sin(Double(index) * 0.05)) }
        try file.write(from: buffer)
    }

    /// The whole file. One `read` hands back at most one chunk of it.
    private static func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096))
        var samples: [Float] = []
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { break }
            samples += UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        }
        return samples
    }

    /// Recording lengths and delays around the edges: no delay, a delay
    /// longer than the recording, and lengths that end part-way through a
    /// block.
    static let shapes: [(frames: Int, latency: Int)] = [
        (16_000, 400), (16_077, 400), (16_000, 0), (1_000, 2_000), (159, 400), (16_000, 49_152),
    ]

    @Test("the whole recording comes out of the canceller, the end included", arguments: shapes)
    func theWholeRecordingComesOut(shape: (frames: Int, latency: Int)) throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let microphone = root.appendingPathComponent("mic.wav")
        let reference = root.appendingPathComponent("remote.wav")
        let output = root.appendingPathComponent("cleaned.wav")
        try Self.writeTone(to: microphone, frames: shape.frames, amplitude: 0.3)
        try Self.writeTone(to: reference, frames: shape.frames, amplitude: 0)

        _ = try EchoCancellationPass.clean(
            microphoneFile: microphone, referenceFile: reference, referenceOffset: 0, to: output,
            canceller: { DelayingCanceller(latencyFrames: shape.latency) }
        )

        let recorded = try Self.read(microphone)
        let cleaned = try Self.read(output)
        #expect(cleaned.count == recorded.count, "the cleaned file is the length of the recording")
        let largest = zip(recorded, cleaned).map { abs($0 - $1) }.max() ?? .infinity
        #expect(largest < 1e-3, "every sample is the recording's, the last ones included")
    }

    @Test("the pass after a call matches the sequential pass to the last sample")
    func wholeRecordingMatchesSequential() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let microphone = root.appendingPathComponent("mic.wav")
        let reference = root.appendingPathComponent("remote.wav")
        // Longer than the overlapped pass's three seconds of delay, and not a
        // whole number of its groups.
        try Self.writeTone(to: microphone, frames: 85_123, amplitude: 0.3)
        try Self.writeTone(to: reference, frames: 85_123, amplitude: 0.2)
        var outputs: [[Float]] = []
        for wholeRecording in [false, true] {
            let output = root.appendingPathComponent("cleaned-\(wholeRecording).wav")
            _ = try EchoCancellationPass.clean(
                microphoneFile: microphone, referenceFile: reference, referenceOffset: 0, to: output,
                canceller: { try EchoModels.shippedCanceller(sampleRate: 16_000, wholeRecording: wholeRecording) }
            )
            outputs.append(try Self.read(output))
        }
        #expect(outputs[0].count == outputs[1].count)
        let largest = zip(outputs[0], outputs[1]).map { abs($0 - $1) }.max() ?? .infinity
        // The network sums its products in another order when batched.
        #expect(largest < 1e-4, "largest difference \(largest)")
    }
}
