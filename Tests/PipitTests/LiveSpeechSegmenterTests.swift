import Foundation
import PipitCore
import Testing

@testable import PipitLocalAI

/// The live transcript cuts each track into phrases at pauses as it records.
@Suite("LiveSpeechSegmenter")
struct LiveSpeechSegmenterTests {
    @Test("a short reply in the last partial window survives a stop or pause", arguments: [false, true])
    func partialWindow(paused: Bool) async throws {
        let engine = PhraseLiveEngine(
            activity: { samples in
                #expect(samples.count == LiveVoiceActivity.windowSamples)
                return samples.contains(1) ? 1 : 0
            },
            lease: ModelLease(tracker: ModelUseTracker()),
            transcribe: { samples in
                #expect(samples.count == 3_200)
                return LivePhraseText(text: "Yes", words: [])
            }
        )
        await engine.feed(Array(repeating: 1, count: 3_200), start: 0)
        if paused { await engine.feed(Array(repeating: 0, count: 4_096), start: 160_000) }
        await engine.finish()
        var updates = engine.updates.makeAsyncIterator()
        let result = await updates.next()
        #expect(result == LiveTextUpdate(text: "Yes", isFinal: true, start: 0, end: 0.2))
    }

    @Test(
        "a distant voice between nearby replies stays off the microphone transcript", arguments: CaptureTrack.allCases)
    func backgroundSpeech(_ track: CaptureTrack) async {
        let engine = PhraseLiveEngine(
            activity: { samples in samples.contains(where: { $0 > 0 }) ? 1 : 0 },
            lease: ModelLease(tracker: ModelUseTracker()), track: track,
            transcribe: { samples in
                let peak = samples.max() ?? 0
                let label = peak > 0.05 ? "normal" : peak > 0.005 ? "soft" : "faint"
                return LivePhraseText(text: label, words: [])
            })
        var samples: [Float] = []
        func add(_ level: Float, windows: Int) {
            samples += Array(repeating: level, count: windows * LiveVoiceActivity.windowSamples)
            samples += Array(repeating: 0, count: 4 * LiveVoiceActivity.windowSamples)
        }
        add(0.001, windows: 9)  // A quiet speaker at the start.
        add(0.1, windows: 2)
        add(0.09, windows: 3)
        add(0.001, windows: 9)  // A sustained background voice.
        add(0.01, windows: 9)
        add(0.001, windows: 1)
        await engine.feed(samples, start: 0)
        await engine.finish()
        var final: [String] = []
        var early: [String] = []
        for await update in engine.updates {
            if update.isFinal { final.append(update.text) } else { early.append(update.text) }
        }
        let expected = ["faint", "normal", "normal"] + (track == .mic ? [] : ["faint"]) + ["soft", "faint"]
        #expect(final == expected)
        #expect(early.filter { $0 == "faint" }.count == (track == .mic ? 1 : 2))
    }

    @Test("silence padding cannot turn a quiet reply into sustained background speech", arguments: [0, 4])
    func quietReply(pause: Int) async {
        let engine = PhraseLiveEngine(
            activity: { $0.contains(where: { $0 > 0 }) ? 1 : 0 },
            lease: ModelLease(tracker: ModelUseTracker()), track: .mic,
            transcribe: { _ in LivePhraseText(text: "word", words: []) })
        let windows: [Float] =
            [0.1, 0.1, 0, 0, 0, 0, 0.1, 0.1, 0, 0, 0, 0]
            + Array(repeating: 0.001, count: 4) + Array(repeating: 0, count: pause)
        await engine.feed(windows.flatMap { Array(repeating: $0, count: LiveVoiceActivity.windowSamples) }, start: 0)
        await engine.finish()
        var final = 0
        for await update in engine.updates where update.isFinal { final += 1 }
        #expect(final == 3)
    }

    @Test("Parakeet must not extend a paused speaker with a sentence stamped on the last frame")
    func collapsedTail() {
        typealias Word = CtcForcedAlignment.AlignedWord
        let prefix = [
            Word(text: "I", start: 0.3, end: 0.4),
            Word(text: "think", start: 0.56, end: 1.12),
        ]
        let suffix = ["a", "few", "more", "minutes"].map { Word(text: $0, start: 1.92, end: 2) }
        let lead = Word(text: "in", start: 1.76, end: 1.84)
        let phrase = LivePhraseText(text: "I think in a few more minutes", words: prefix + [lead] + suffix)
        let silence = Array(repeating: Float.zero, count: 32_768)
        let trimmed = phrase.trimmingCollapsedTail(samples: silence)
        #expect(trimmed.text == "I think")
        #expect(trimmed.words == prefix)
        // Shared timestamps in the middle of a phrase or on a short pair
        // of words are not enough evidence to cut speech.
        #expect(phrase.trimmingCollapsedTail(samples: silence + silence).text == phrase.text)
        var audible = silence
        audible[31_000] = 0.1
        #expect(phrase.trimmingCollapsedTail(samples: audible).text == phrase.text)
        let pair = LivePhraseText(text: "I think a few", words: prefix + suffix.prefix(2))
        #expect(pair.trimmingCollapsedTail(samples: silence).text == pair.text)
    }

    private static let tuning = LiveSpeechSegmenter.Tuning(
        speechThreshold: 0.5, pauseWindows: 2, maximumWindows: 6,
        paddingWindows: 1, minimumSpeechWindows: 2
    )

    /// Feeds probabilities and collects every phrase, the closing one too.
    private static func phrases(_ probabilities: [Float]) -> [LiveSpeechSegmenter.Phrase] {
        var segmenter = LiveSpeechSegmenter(tuning: tuning)
        var out = probabilities.compactMap { segmenter.push($0) }
        if let last = segmenter.finish() { out.append(last) }
        return out
    }

    @Test("a pause closes the phrase with one window of padding each side")
    func pauseClosesPhrase() {
        let found = Self.phrases([0, 0, 0.9, 0.9, 0.9, 0, 0, 0, 0])
        #expect(found == [.init(start: 1, end: 6, lastSpeechEnd: 5, speechWindows: 3)])
    }

    @Test("a phrase that reaches the maximum is cut and the next does not overlap it")
    func longSpeechIsCutWithoutOverlap() {
        let found = Self.phrases(Array(repeating: 0.9, count: 10))
        #expect(found.count == 2)
        #expect(found[0] == .init(start: 0, end: 6, lastSpeechEnd: 6, speechWindows: 6))
        #expect(found[1].start == 6)
        #expect(found[1].end == 10)
    }

    @Test("a single loud window is dropped")
    func clickIsDropped() {
        #expect(Self.phrases([0, 0.9, 0, 0, 0, 0]).isEmpty)
    }

    @Test("speech still open when the track ends is returned")
    func finishReturnsOpenPhrase() {
        let found = Self.phrases([0, 0.9, 0.9, 0.9])
        #expect(found == [.init(start: 0, end: 4, lastSpeechEnd: 4, speechWindows: 3)])
    }
}

@Suite("LiveTranscriptionSupport")
struct LiveTranscriptionSupportTests {
    @Test("only the engines with a measured live path offer live text")
    func engineCapabilities() {
        #expect(LocalTranscriptionModel.apple.liveTranscription == .streaming)
        #expect(LocalTranscriptionModel.parakeet.liveTranscription == .phrases)
        #expect(LocalTranscriptionModel.cohere2Nano.liveTranscription == .phrases)
        #expect(LocalTranscriptionModel.cohere2.liveTranscription == .phrases)
        for model in [LocalTranscriptionModel.cohere, .whisper, .canary, .parakeetUltra] {
            #expect(model.liveTranscription == LiveTranscriptionSupport.none)
        }
    }
}
