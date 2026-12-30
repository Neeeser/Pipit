import AVFoundation
import Foundation
import Testing

@testable import PipitAudio
@testable import PipitCore

/// The live transcript's plain parts: how engine updates become lines, how
/// speaker labels survive repeated passes, and how the microphone is lined up
/// with the call audio before echo removal.
@Suite("Live transcript")
struct LiveTranscriptTests {
    // MARK: lines

    @Test("a provisional update is replaced, and a final one settles the line")
    func provisionalThenFinal() {
        var transcript = LiveTranscript()
        transcript.apply(.init(text: "can you", isFinal: false, start: 1, end: 2), track: .remote)
        transcript.apply(.init(text: "can you take the", isFinal: false, start: 1, end: 3), track: .remote)
        #expect(transcript.lines.count == 1)
        #expect(transcript.lines[0].text == "can you take the")
        #expect(!transcript.lines[0].isFinal)
        transcript.apply(.init(text: "Can you take the next one?", isFinal: true, start: 1, end: 4), track: .remote)
        #expect(transcript.lines.count == 1)
        #expect(transcript.lines[0].isFinal)
        transcript.apply(.init(text: "Sure", isFinal: false, start: 5, end: 6), track: .remote)
        #expect(transcript.lines.map(\.text) == ["Can you take the next one?", "Sure"])
    }

    @Test("each track fills its own line, and lines stay in spoken order")
    func tracksInterleaveInOrder() {
        var transcript = LiveTranscript()
        transcript.apply(.init(text: "second", isFinal: true, start: 4, end: 5), track: .remote)
        transcript.apply(.init(text: "first", isFinal: false, start: 2, end: 3), track: .mic)
        transcript.apply(.init(text: "still talking", isFinal: false, start: 6, end: 7), track: .remote)
        #expect(transcript.lines.map(\.text) == ["first", "second", "still talking"])
        transcript.apply(.init(text: "first words", isFinal: true, start: 2, end: 3.5), track: .mic)
        #expect(transcript.lines.map(\.text) == ["first words", "second", "still talking"])
    }

    @Test("an empty provisional update removes the open line")
    func emptyGuessRemovesLine() {
        var transcript = LiveTranscript()
        transcript.apply(.init(text: "uh", isFinal: false, start: 1, end: 2), track: .mic)
        transcript.apply(.init(text: "", isFinal: false, start: 1, end: 2), track: .mic)
        #expect(transcript.lines.isEmpty)
    }

    @Test("a note lands at the time it was typed")
    func noteAtTime() {
        var transcript = LiveTranscript()
        transcript.apply(.init(text: "before", isFinal: true, start: 1, end: 2), track: .remote)
        transcript.apply(.init(text: "after", isFinal: true, start: 9, end: 10), track: .remote)
        transcript.addNote("follow up on pricing", at: 5)
        #expect(transcript.lines.map(\.text) == ["before", "follow up on pricing", "after"])
        #expect(transcript.lines[1].kind == .note)
    }

    // MARK: speakers

    @Test("a remote line takes the speaker who talked most over it")
    func speakerByOverlap() {
        var transcript = LiveTranscript()
        transcript.apply(.init(text: "hello there", isFinal: true, start: 10, end: 14), track: .remote)
        transcript.label(
            turns: [
                .init(start: 9, end: 11, speaker: "live-1"),
                .init(start: 11, end: 14, speaker: "live-2"),
            ],
            names: ["live-2": "Ada Park"]
        )
        let line = transcript.lines[0]
        #expect(transcript.speaker(of: line) == "live-2")
        #expect(transcript.displayName(ofSpeaker: "live-2") == "Ada Park")
        #expect(transcript.displayName(ofSpeaker: "live-1") == "Speaker 2")
    }

    @Test("A line entirely inside overlapping speech cannot be named by label order")
    func ambiguousSpeaker() {
        var transcript = LiveTranscript()
        transcript.apply(.init(text: "hello", isFinal: true, start: 2, end: 3), track: .remote)
        transcript.label(
            turns: [
                .init(start: 0, end: 4, speaker: "live-1"),
                .init(start: 2, end: 3, speaker: "live-2"),
            ],
            names: ["live-1": "First"])
        #expect(transcript.speaker(of: transcript.lines[0]) == nil)
    }

    @Test("Repeated detections of one speaker only count the shared time once")
    func duplicateLiveSpeaker() {
        var transcript = LiveTranscript()
        transcript.apply(.init(text: "hello", isFinal: true, start: 0, end: 5), track: .remote)
        transcript.label(
            turns: [
                .init(start: 0, end: 2, speaker: "live-1"),
                .init(start: 0, end: 2, speaker: "live-1"),
                .init(start: 2, end: 5, speaker: "live-2"),
            ],
            names: [:])
        #expect(transcript.speaker(of: transcript.lines[0]) == "live-2")
    }

    @Test("Floating point rounding cannot pick a name for equal durations")
    func liveSpeakerRounding() {
        var transcript = LiveTranscript()
        transcript.apply(.init(text: "hello", isFinal: true, start: 0, end: 0.6), track: .remote)
        transcript.label(
            turns: [
                .init(start: 0, end: 0.1, speaker: "live-1"),
                .init(start: 0.2, end: 0.4, speaker: "live-1"),
                .init(start: 0.1, end: 0.2, speaker: "live-2"),
                .init(start: 0.4, end: 0.6, speaker: "live-2"),
            ],
            names: [:])
        #expect(transcript.speaker(of: transcript.lines[0]) == nil)
    }

    @Test("A line midway between two speakers has no name")
    func gapTie() {
        var transcript = LiveTranscript()
        transcript.apply(.init(text: "hello", isFinal: true, start: 2, end: 3), track: .remote)
        let left = LiveSpeakerTurn(start: 0, end: 2, speaker: "live-1")
        let right = LiveSpeakerTurn(start: 3, end: 4, speaker: "live-2")
        transcript.label(turns: [left, right], names: [:])
        #expect(transcript.speaker(of: transcript.lines[0]) == nil)
        transcript.label(turns: [left, .init(start: 3, end: 4, speaker: "live-1")], names: [:])
        #expect(transcript.speaker(of: transcript.lines[0]) == "live-1")
    }

    @Test("Tied speaker passes keep their numbers when the order of input turns changes")
    func stableTie() {
        let a = LiveSpeakerLabels.Interval(start: 1, end: 3, cluster: "a")
        let b = LiveSpeakerLabels.Interval(start: 1, end: 4, cluster: "b")
        let earlier = [
            LiveSpeakerTurn(start: 1, end: 3, speaker: "live-2"),
            LiveSpeakerTurn(start: 1, end: 3, speaker: "live-1"),
        ]
        let expected = ["a": "live-1", "b": "live-2"]
        for intervals in [[b, a], [a, b]] {
            #expect(LiveSpeakerLabels.stabilize(previous: [], intervals: intervals, used: []).labels == expected)
            let result = LiveSpeakerLabels.stabilize(
                previous: earlier, intervals: intervals, used: Set(expected.values))
            #expect(result.labels == expected)
        }
    }

    @Test("labels carry over to the next pass by overlap, and new voices get new labels")
    func labelsStayStable() {
        let first = LiveSpeakerLabels.stabilize(
            previous: [],
            intervals: [.init(start: 0, end: 10, cluster: "S0"), .init(start: 10, end: 20, cluster: "S1")],
            used: []
        )
        #expect(first.labels == ["S0": "live-1", "S1": "live-2"])
        // The next pass names the same voices the other way round and finds
        // a third.
        let second = LiveSpeakerLabels.stabilize(
            previous: first.turns,
            intervals: [
                .init(start: 0, end: 10, cluster: "S1"), .init(start: 10, end: 20, cluster: "S0"),
                .init(start: 20, end: 30, cluster: "S2"),
            ],
            used: Set(first.labels.values)
        )
        #expect(second.labels == ["S1": "live-1", "S0": "live-2", "S2": "live-3"])
    }

    @Test("two clusters touching one earlier speaker do not share its label")
    func splitSpeakerGetsOneLabel() {
        let previous = [LiveSpeakerTurn(start: 0, end: 20, speaker: "live-1")]
        let result = LiveSpeakerLabels.stabilize(
            previous: previous,
            intervals: [.init(start: 0, end: 15, cluster: "A"), .init(start: 15, end: 20, cluster: "B")],
            used: ["live-1"]
        )
        #expect(result.labels["A"] == "live-1")
        #expect(result.labels["B"] == "live-2")
    }

    @Test("a mention is the first name said as a word")
    func mentionMatchesWord() {
        #expect(LiveTranscript.mentions("Sam Rivera", in: "Sam, can you take the next one?"))
        #expect(!LiveTranscript.mentions("Sam Rivera", in: "the same as last week"))
        #expect(!LiveTranscript.mentions("", in: "anything"))
    }

    // MARK: settings

    @Test("a settings file without the live block keeps the defaults")
    func liveSettingsDefault() throws {
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(decoded.live == LiveTranscriptSettings())
        #expect(decoded.live.isEnabled)
        #expect(!decoded.live.opensWithRecording)
        #expect(decoded.live.hiddenFromScreenSharing)
    }

    @Test("a stored engine with no live path falls back to the preferred one")
    func liveEngineWithoutLivePath() throws {
        let data = Data(#"{"live":{"engine":"cohere","isEnabled":false}}"#.utf8)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        #expect(decoded.live.engine == LiveTranscriptSettings.preferredEngine)
        #expect(!decoded.live.isEnabled)
    }

    // MARK: audio

    @Test("the microphone is cleaned against the call audio at the same timeline position")
    func echoUsesAlignedReference() {
        let canceller = RecordingCanceller(block: 4)
        let remover = LiveEchoRemover(canceller: canceller)
        remover.addReference([1, 2, 3, 4, 5, 6, 7, 8], start: 100)
        let cleaned = remover.addMicrophone([0, 0, 0, 0], start: 104)
        #expect(cleaned?.start == 104)
        #expect(canceller.references == [[5, 6, 7, 8]])
    }

    @Test("a delayed speaker echo keeps the live filter on the original clock")
    func delayedEchoKeepsReference() {
        let lead = Int(EchoModels.referenceLeadSeconds * LiveTrackResampler.sampleRate)
        for (delay, transient) in [(1_440, false), (-480, false), (1_440, true)] {
            let recorder = RecordingCanceller(block: 128)
            let remover = LiveEchoRemover(canceller: recorder, leadFrames: lead)
            var seed: UInt32 = 21
            let remote: [Float] = (0..<32_000).map { _ in
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return Float(seed) / Float(UInt32.max) - 0.5
            }
            let mic = remote.indices.map { index -> Float in
                // A single early match can come from a brief overlap, even
                // when the rest of the echo arrives after playback.
                let source = index - (transient && index < 6_000 ? -480 : delay)
                return remote.indices.contains(source) ? 0.4 * remote[source] : 0
            }
            for first in stride(from: 0, to: remote.count, by: 128) {
                let range = first..<(first + 128)
                remover.addReference(Array(remote[range]), start: first)
                _ = remover.addMicrophone(Array(mic[range]), start: first)
            }
            _ = remover.flush()
            let heard = recorder.references.flatMap { $0 }
            #expect(heard.count == mic.count)
            let expected = delay < 0 ? lead : 0
            #expect(heard[24_000] == remote[24_000 + expected])
            if delay > 0 { #expect(heard.first == remote.first) }
        }
    }

    @Test("the microphone waits for the call audio, then goes ahead with silence")
    func echoWaitsThenGivesUp() {
        let canceller = RecordingCanceller(block: 160)
        let remover = LiveEchoRemover(canceller: canceller)
        #expect(remover.addMicrophone([Float](repeating: 0.1, count: 160), start: 0) == nil)
        let wait = Int(LiveEchoRemover.maximumWaitSeconds * LiveTrackResampler.sampleRate)
        let later = remover.addMicrophone([Float](repeating: 0.1, count: wait), start: 160)
        #expect(later?.start == 0)
        #expect(canceller.references.first == [Float](repeating: 0, count: 160))
    }

    @Test("a pause preserves the last reply even while the echo filter waits for call audio")
    func echoPause() {
        for remoteFirst in [false, true] {
            let recorder = RecordingCanceller(block: 160)
            let remover = LiveEchoRemover(canceller: recorder, leadFrames: 1_184)
            let initial = [Float](repeating: 0.25, count: 1_603)
            let later = [Float](repeating: 0.5, count: 1_600)
            var chunks: [(samples: [Float], start: Int)] = []
            func receive(_ chunk: (samples: [Float], start: Int)?) {
                if let chunk { chunks.append(chunk) }
            }
            remover.addReference(initial, start: 0)
            receive(remover.addMicrophone(initial, start: 0))
            if remoteFirst { receive(remover.addReference(later, start: 64_000)) }
            receive(remover.addMicrophone(later, start: 64_000))
            if !remoteFirst { receive(remover.addReference(later, start: 64_000)) }
            receive(remover.flush())
            let before = chunks.filter { $0.start < 64_000 }
            let after = chunks.filter { $0.start >= 64_000 }
            #expect(before.map(\.start) == [0, 320])
            #expect(before.flatMap(\.samples) == initial)
            #expect(after.first?.start == 64_000)
            #expect(after.flatMap(\.samples) == later)
            #expect(recorder.references[2].first == initial.first)
        }
    }

    @Test("after a paused recording the microphone starts again at the new position")
    func echoRestartsAfterPause() {
        let canceller = RecordingCanceller(block: 4)
        let remover = LiveEchoRemover(canceller: canceller)
        remover.addReference([0, 0, 0, 0], start: 0)
        _ = remover.addMicrophone([1, 1, 1, 1], start: 0)
        let resumeAt = 10 * Int(LiveTrackResampler.sampleRate)
        remover.addReference([9, 9, 9, 9], start: resumeAt)
        let cleaned = remover.addMicrophone([2, 2, 2, 2], start: resumeAt)
        #expect(cleaned?.start == resumeAt)
        #expect(cleaned?.samples.count == 4)
        #expect(canceller.references.last == [9, 9, 9, 9])
    }

    @Test("a full live queue drops new buffers and counts them, keeping the oldest in order")
    func queueDropsNewestWhenFull() {
        let queue = LiveAudioQueue(capacity: 3)
        for index in 0..<5 {
            queue.push(Self.packet(seconds: 0.01, hostTime: Double(index)), track: .mic)
        }
        let first = queue.drain()
        #expect(first.items.map(\.packet.hostTime) == [0, 1, 2])
        #expect(first.dropped == 2)
        queue.push(Self.packet(seconds: 0.01, hostTime: 9), track: .remote)
        let second = queue.drain()
        #expect(second.items.map(\.packet.hostTime) == [9])
        #expect(second.items.first?.track == .remote)
        #expect(second.dropped == 0)
    }

    @Test("buffers pushed from many threads at once all arrive or are counted")
    func queueAcrossThreads() async {
        let queue = LiveAudioQueue(capacity: 500)
        await withTaskGroup(of: Void.self) { group in
            for thread in 0..<8 {
                group.addTask {
                    for index in 0..<100 {
                        queue.push(Self.packet(seconds: 0.001, hostTime: Double(thread * 1_000 + index)), track: .mic)
                    }
                }
            }
        }
        let drained = queue.drain()
        #expect(drained.items.count + drained.dropped == 800)
        #expect(drained.items.count == 500)
    }

    @Test("the scratch file reads back everything appended before it was sealed")
    func growingWaveReadsBack() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("remote.wav")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let file = try GrowingWaveFile(url: url)
        try file.append([Float](repeating: 0.25, count: 16_000))
        try file.seal()
        try file.append([Float](repeating: 0.5, count: 8_000))
        let first = try AVAudioFile(forReading: url)
        #expect(first.length == 16_000)
        try file.seal()
        let second = try AVAudioFile(forReading: url)
        #expect(second.length == 24_000)
        #expect(abs(file.seconds - 1.5) < 0.001)
    }

    @Test("buffers become 16 kHz mono placed by host time, and a gap moves the output")
    func resamplerPlacesByHostTime() throws {
        let resampler = LiveTrackResampler(origin: 10)
        let first = try #require(resampler.convert(Self.packet(seconds: 0.5, hostTime: 10)))
        #expect(first.start == 0)
        let second = try #require(resampler.convert(Self.packet(seconds: 0.5, hostTime: 10.5)))
        #expect(abs(second.start - (first.start + first.samples.count)) <= 1)
        let afterGap = try #require(resampler.convert(Self.packet(seconds: 0.5, hostTime: 13)))
        #expect(abs(afterGap.start - 48_000) < 400)
    }

    private static func packet(seconds: Double, hostTime: Double) -> AudioBufferPacket {
        // swiftlint:disable:next force_unwrapping
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let frames = AVAudioFrameCount(seconds * 48_000)
        // swiftlint:disable:next force_unwrapping
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0..<2 {
            for frame in 0..<Int(frames) {
                buffer.floatChannelData?[channel][frame] = sin(Float(frame) * 0.05) * 0.3
            }
        }
        return AudioBufferPacket(buffer: buffer, hostTime: hostTime)
    }
}

/// Passes the microphone through and remembers each reference block.
private final class RecordingCanceller: EchoCancelling {
    let blockFrames: Int
    var latencyFrames: Int { 0 }
    var reportedRemovalDB: Double? { nil }
    private(set) var references: [[Float]] = []

    init(block: Int) { blockFrames = block }

    func process(microphone: inout [Float], reference: [Float]) -> Bool {
        references.append(reference)
        return true
    }
}
