import AVFoundation
import Foundation
import PipitAudio
import PipitServices
import Testing

/// A canceller that hands each sample back `latencyFrames` later and changes
/// nothing else, so what reaches the file can be compared with what went in.
private final class DelayingCanceller: EchoCancelling {
    let blockFrames = 160
    let latencyFrames = 400
    var reportedRemovalDB: Double? { nil }
    private var held: [Float]

    init() { held = [Float](repeating: 0, count: latencyFrames) }

    func process(microphone: inout [Float], reference: [Float]) -> Bool {
        held += microphone
        microphone = Array(held.prefix(blockFrames))
        held.removeFirst(blockFrames)
        return true
    }
}

@Suite("Echo pass end of recording")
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

    @Test("the end of the recording comes out of the canceller instead of being replaced by silence")
    func theEndOfTheRecordingIsNotSilence() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let microphone = root.appendingPathComponent("mic.wav")
        let reference = root.appendingPathComponent("remote.wav")
        let output = root.appendingPathComponent("cleaned.wav")
        let frames = 16_000
        try Self.writeTone(to: microphone, frames: frames, amplitude: 0.3)
        try Self.writeTone(to: reference, frames: frames, amplitude: 0)

        _ = try EchoCancellationPass.clean(
            microphoneFile: microphone, referenceFile: reference, referenceOffset: 0, to: output,
            canceller: { DelayingCanceller() }
        )

        let recorded = try Self.read(microphone)
        let cleaned = try Self.read(output)
        #expect(cleaned.count == recorded.count, "the cleaned file is the length of the recording")
        let tail = 400
        let recordedTail = recorded.suffix(tail)
        let cleanedTail = cleaned.suffix(tail)
        let largest = zip(recordedTail, cleanedTail).map { abs($0 - $1) }.max() ?? .infinity
        #expect(largest < 1e-3, "the last stretch of the recording is the recording, not silence")
    }
}
