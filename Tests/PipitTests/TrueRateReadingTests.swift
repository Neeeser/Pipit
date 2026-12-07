import AVFoundation
import Foundation
import PipitAudio
import PipitCore
import Testing

/// Segments whose label disagrees with the rate their frames really ran at.
@Suite("Reading audio at its true rate")
struct TrueRateReadingTests {
    /// Writes one CAF labelled `labelRate` holding `seconds` of a tone sampled
    /// at `trueRate`, and the manifest lines that describe it.
    private static func writeMislabelledSegment(
        directory: URL, labelRate: Double, trueRate: Double, frequency: Double, seconds: Double,
        anchored: Bool
    ) throws -> [ManifestLine] {
        let frames = Int(trueRate * seconds)
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: labelRate, channels: 1, interleaved: false)
        )
        let url = directory.appendingPathComponent("mic.0001.caf")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: labelRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        do {
            let file = try AVAudioFile(
                forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false
            )
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
            buffer.frameLength = AVAudioFrameCount(frames)
            let data = try #require(buffer.floatChannelData)
            for frame in 0..<frames {
                data[0][frame] = Float(0.5 * sin(2 * .pi * frequency * Double(frame) / trueRate))
            }
            try file.write(from: buffer)
        }

        let wall = Date(timeIntervalSince1970: 1_800_000_000)
        var lines: [ManifestLine] = [
            ManifestLine(
                hostTime: 100, wallClock: wall,
                event: .segmentOpen(
                    .init(
                        track: .mic, index: 1, file: url.lastPathComponent, firstFrameHostTime: nil,
                        startFrame: 0, sampleRate: labelRate, channelCount: 1, reason: "start")))
        ]
        if anchored {
            let anchors = stride(from: 0.0, through: seconds, by: seconds / 2).map {
                TimingAnchor(frame: Int64(($0 * trueRate).rounded()), hostTime: 100 + $0)
            }
            lines.append(
                ManifestLine(
                    hostTime: 100 + seconds, wallClock: wall,
                    event: .timingAnchors(.init(track: .mic, index: 1, anchors: anchors))))
        }
        lines.append(
            ManifestLine(
                hostTime: 100 + seconds, wallClock: wall,
                event: .segmentClose(
                    .init(
                        track: .mic, index: 1, frameCount: Int64(frames), byteCount: 0,
                        seconds: Double(frames) / labelRate, firstFrameHostTime: 100, reason: "stop"))))
        return lines
    }

    /// Duration and dominant frequency of a mono file, by counting rising zero crossings.
    private static func measure(_ url: URL) throws -> (seconds: Double, hertz: Double) {
        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        )
        try file.read(into: buffer)
        let data = try #require(buffer.floatChannelData)[0]
        var crossings = 0
        for frame in 1..<Int(buffer.frameLength) where data[frame - 1] < 0 && data[frame] >= 0 { crossings += 1 }
        let seconds = Double(file.length) / file.processingFormat.sampleRate
        return (seconds, Double(crossings) / seconds)
    }

    @Test(
        "a 16 kHz tone written under a 48 kHz label exports at its true duration and pitch",
        arguments: [true, false])
    func exportsAtTrueRate(anchored: Bool) throws {
        let directory = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let lines = try Self.writeMislabelledSegment(
            directory: directory, labelRate: 48_000, trueRate: 16_000, frequency: 440, seconds: 8,
            anchored: anchored)
        let timeline = ManifestReader.timeline(
            from: ManifestReadResult(lines: lines, hasTruncatedTail: false, unrecognisedLines: 0))
        // Without anchors one segment alone gives nothing to measure by, so the
        // label stands; the anchored case is the one this test exists for.
        guard anchored else {
            #expect(abs(timeline.duration(track: .mic) - 8 / 3) < 0.01)
            return
        }
        #expect(abs(timeline.duration(track: .mic) - 8) < 0.01)

        let output = directory.appendingPathComponent("out.wav")
        try TrackFileExporter(sampleRate: 16_000).export(
            segments: timeline.segments(track: .mic), segmentsDirectory: directory, to: output)
        let measured = try Self.measure(output)
        #expect(abs(measured.seconds - 8) < 0.05, "exported \(measured.seconds) s of an 8 s recording")
        #expect(abs(measured.hertz - 440) < 5, "tone came out at \(measured.hertz) Hz")
    }

    @Test("a segment that switches rate part way through is read at each rate")
    func exportsAcrossASwitch() throws {
        let directory = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Four seconds of a 440 Hz tone sampled at 44.1 kHz, then four seconds
        // of a 1 kHz tone sampled at 16 kHz, all under a 48 kHz label.
        let label = 48_000.0
        let first = Int(44_100 * 4)
        let second = Int(16_000 * 4)
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: label, channels: 1, interleaved: false))
        let url = directory.appendingPathComponent("mic.0001.caf")
        let file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: label, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(first + second)))
        buffer.frameLength = AVAudioFrameCount(first + second)
        let data = try #require(buffer.floatChannelData)
        for frame in 0..<first { data[0][frame] = Float(0.5 * sin(2 * .pi * 440 * Double(frame) / 44_100)) }
        for frame in 0..<second { data[0][first + frame] = Float(0.5 * sin(2 * .pi * 1_000 * Double(frame) / 16_000)) }
        try file.write(from: buffer)

        let wall = Date(timeIntervalSince1970: 1_800_000_000)
        let anchors = [
            TimingAnchor(frame: 0, hostTime: 100),
            TimingAnchor(frame: Int64(first), hostTime: 104),
            TimingAnchor(frame: Int64(first + second), hostTime: 108),
        ]
        let lines: [ManifestLine] = [
            ManifestLine(
                hostTime: 100, wallClock: wall,
                event: .segmentOpen(
                    .init(
                        track: .mic, index: 1, file: url.lastPathComponent, firstFrameHostTime: nil,
                        startFrame: 0, sampleRate: label, channelCount: 1, reason: "start"))),
            ManifestLine(
                hostTime: 108, wallClock: wall, event: .timingAnchors(.init(track: .mic, index: 1, anchors: anchors))),
            ManifestLine(
                hostTime: 108, wallClock: wall,
                event: .segmentClose(
                    .init(
                        track: .mic, index: 1, frameCount: Int64(first + second), byteCount: 0,
                        seconds: 0, firstFrameHostTime: 100, reason: "stop"))),
        ]
        let timeline = ManifestReader.timeline(
            from: ManifestReadResult(lines: lines, hasTruncatedTail: false, unrecognisedLines: 0))
        #expect(timeline.segments(track: .mic)[0].rateRegions.map(\.sampleRate) == [44_100, 16_000])

        let output = directory.appendingPathComponent("out.wav")
        try TrackFileExporter(sampleRate: 16_000).export(
            segments: timeline.segments(track: .mic), segmentsDirectory: directory, to: output)
        let exported = try AVAudioFile(forReading: output)
        #expect(abs(Double(exported.length) / 16_000 - 8) < 0.05)
        let all = try #require(
            AVAudioPCMBuffer(pcmFormat: exported.processingFormat, frameCapacity: AVAudioFrameCount(exported.length)))
        try exported.read(into: all)
        let samples = try #require(all.floatChannelData)[0]
        func hertz(from: Int, to: Int) -> Double {
            var crossings = 0
            for frame in (from + 1)..<to where samples[frame - 1] < 0 && samples[frame] >= 0 { crossings += 1 }
            return Double(crossings) / (Double(to - from) / 16_000)
        }
        #expect(abs(hertz(from: 8_000, to: 56_000) - 440) < 10)
        #expect(abs(hertz(from: 72_000, to: 120_000) - 1_000) < 10)
    }
}
