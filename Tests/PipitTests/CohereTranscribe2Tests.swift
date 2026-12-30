import Foundation
import PipitCore
import Testing

@testable import PipitLocalAI

@Suite("CohereTranscribe2")
struct CohereTranscribe2Tests {
    // MARK: - Features

    private static let melSettings = CohereTranscribe2Contract.Mel(
        nFFT: 512, winLength: 400, hopLength: 160, mels: 2, preemphasis: 0.97, dither: 0,
        logGuard: 5.960464477539063e-08, normalizeEpsilon: 1e-5, filters: "mel_filters.bin")

    /// Two bands over the 257 frequency bins, stored band by bin as the build's file is.
    private static var twoBandFilters: [Float] {
        var filters = [Float](repeating: 0, count: 2 * 257)
        for bin in 1..<40 { filters[bin] = 1 }
        for bin in 40..<120 { filters[257 + bin] = 0.5 }
        return filters
    }

    @Test("features match an independent numpy computation on a synthetic signal")
    func featuresMatchReference() throws {
        // Two tones and a click, 0.3 s. The expected rows were computed with
        // numpy's real FFT in float64 from the same definition.
        var samples = (0..<4_800).map { index -> Float in
            let t = Double(index) / 16_000
            return Float(0.5 * sin(2 * .pi * 440 * t) + 0.25 * sin(2 * .pi * 1_900 * t))
        }
        samples[2_000] += 0.8
        let features = try CohereTranscribe2Features(settings: Self.melSettings, filters: Self.twoBandFilters)
        let result = features.compute(samples[...], frameCapacity: 40)
        #expect(result.validFrames == 30)
        #expect(result.features.count == 80)
        let expected: [Int: [Float]] = [
            0: [-5.2939, -5.2844], 5: [0.18, 0.166], 12: [0.2392, 0.3927], 29: [0.1735, 0.1613], 30: [0, 0],
            39: [0, 0],
        ]
        for (frame, values) in expected {
            for band in 0..<2 {
                #expect(abs(result.features[frame * 2 + band] - values[band]) < 2e-3, "frame \(frame) band \(band)")
            }
        }
    }

    @Test("a filter file of the wrong size is refused")
    func wrongFilterSizeIsRefused() {
        #expect(throws: CohereTranscribe2Error.self) {
            try CohereTranscribe2Features(settings: Self.melSettings, filters: [1, 2, 3])
        }
    }

    // MARK: - Tokenizer

    /// A vocabulary small enough to reason about by hand.
    private static func tokenizer() throws -> CohereTranscribe2Tokenizer {
        let json = """
            {"model": {"type": "BPE",
               "vocab": {"<unk>": 0, "<0xC3>": 1, "<0xA9>": 2, "▁": 3, "h": 4, "i": 5, "▁h": 6, "▁hi": 7,
                         "t": 8, "e": 9, "r": 10, "▁t": 11, "er": 12, "▁ter": 13, ",": 14},
               "merges": [["▁", "h"], ["▁h", "i"], ["▁", "t"], ["e", "r"], ["▁t", "er"]]},
             "added_tokens": [{"id": 15, "content": "<|endoftext|>", "special": true}]}
            """
        return try CohereTranscribe2Tokenizer(data: Data(json.utf8))
    }

    @Test("decoding turns word marks into spaces, joins byte pieces and drops special tokens")
    func decodeText() throws {
        let tokenizer = try Self.tokenizer()
        // "▁hi" "," "▁ter" <0xC3><0xA9> <|endoftext|>
        #expect(tokenizer.decode([7, 14, 13, 1, 2, 15]) == "hi, teré")
    }

    @Test("encoding merges by rank and spells unknown characters as bytes")
    func encodeText() throws {
        let tokenizer = try Self.tokenizer()
        #expect(tokenizer.encode("hi ter") == ["▁hi", "▁ter"])
        #expect(tokenizer.encode("hé") == ["▁h", "<0xC3>", "<0xA9>"])
    }

    // MARK: - Aligner pieces

    @Test("normalisation folds case and drops punctuation except a decimal point between digits")
    func normalizeText() {
        #expect(CohereTranscribe2Aligner.normalize("Hello,  World!", keepSpaces: true) == "hello world")
        #expect(CohereTranscribe2Aligner.normalize("It's 3.5 percent.", keepSpaces: true) == "its 3.5 percent")
        #expect(CohereTranscribe2Aligner.normalize("A b.", keepSpaces: false) == "ab.")
        #expect(CohereTranscribe2Aligner.normalizePiece("▁Hello,") == "▁hello")
        #expect(CohereTranscribe2Aligner.normalizePiece("<0x0A>") == "<0x0A>")
        #expect(CohereTranscribe2Aligner.normalizePiece(",").isEmpty)
    }

    @Test("words are pieces grouped at word marks, or one piece each without spaces")
    func wordGroups() throws {
        let tokenizer = try Self.tokenizer()
        #expect(
            CohereTranscribe2Aligner.wordGroups(tokens: [7, 14, 13, 15], tokenizer: tokenizer, noSpaces: false) == [
                [7, 14], [13],
            ])
        #expect(
            CohereTranscribe2Aligner.wordGroups(tokens: [7, 14], tokenizer: tokenizer, noSpaces: true) == [[7], [14]])
        #expect(CohereTranscribe2Aligner.isNoSpaceScript("今日は良い天気"))
        #expect(!CohereTranscribe2Aligner.isNoSpaceScript("hello there"))
    }

    private static func speechAligner() throws -> CohereTranscribe2Aligner {
        try CohereTranscribe2Aligner(
            tokenizer: tokenizer(), ctcVocabulary: ["▁h", "er", "▁hi"],
            timing: .init(
                ctcClasses: 4, blank: 3, ctcVocab: "ctc_vocab.json", boundaryWindowFrames: 48,
                boundaryPenalty: 0.05, boundaryMinDurationFrames: 6), melHop: 160)
    }

    private static func audio(frames: Int, voiced: [Range<Int>]) -> ArraySlice<Float> {
        let lead = 5 * 160
        var samples = [Float](repeating: 0.0005, count: lead + frames * 160)
        for range in voiced {
            for index in (range.lowerBound * 160)..<(range.upperBound * 160) {
                samples[lead + index] = 0.2
            }
        }
        return samples[lead...]
    }

    @Test("a weak syllable across a pause does not give a word to the next speaker", arguments: [27, 32])
    func pauseInsideWord(falsePeak: Int) throws {
        // The first speaker says "her". The second says "hi" after a pause.
        // The timing head gives "er" a slightly higher score just before "hi".
        let words = try Self.speechAligner().align(
            tokens: [6, 12, 7], noSpaces: false,
            ctcScore: { frame, label in
                switch (frame, label) {
                case (2, 0), (34, 2): 10
                case (4, 1): -3
                case (falsePeak, 1): -1
                case (_, 3): 0
                default: -20
                }
            },
            boundary: { frame in
                ([12, 260].contains(frame) ? 5 : -10, [42, 303].contains(frame) ? 5 : -10)
            }, samples: Self.audio(frames: 320, voiced: [12..<42, 260..<303]),
            melFrames: 320, offset: 0)
        #expect(words.map(\.text) == ["her", "hi"])
        #expect(words.map(\.start) == [0.12, 2.60])
        #expect(words.map(\.end) == [0.42, 3.03])
        let speakers = SpeakerAlignment.assign(
            spans: words.map { TimedSpan(start: $0.start, end: $0.end) },
            to: [
                DiarizationInterval(start: 0, end: 0.45, clusterID: "first"),
                DiarizationInterval(start: 1.7, end: 3.2, clusterID: "second"),
            ])
        #expect(speakers.clusters == ["first", "second"])
    }

    @Test("a weak final word stays with its audible boundaries before trailing silence")
    func misplacedFinalWord() throws {
        let words = try Self.speechAligner().align(
            tokens: [6, 12, 7], noSpaces: false,
            ctcScore: { frame, label in
                switch (frame, label) {
                case (2, 0), (4, 1): 10
                case (8, 2): -4
                case (120, 2): -2
                case (_, 3): 0
                default: -20
                }
            },
            boundary: { frame in
                ([12, 56].contains(frame) ? 5 : -10, [42, 84].contains(frame) ? 5 : -10)
            }, samples: Self.audio(frames: 1_100, voiced: [12..<42, 56..<84]),
            melFrames: 1_100, offset: 30)
        #expect(words.map(\.start) == [30.12, 30.56])
        #expect(words.map(\.end) == [30.42, 30.84])
    }

    @Test("two final words stay together even when both timing heads favor the silent tail")
    func misplacedPhrase() throws {
        let words = try Self.speechAligner().align(
            tokens: [7, 6, 12, 7], noSpaces: false,
            ctcScore: { frame, label in
                switch (frame, label) {
                case (2, 2): 8
                case (6, 0), (8, 1), (13, 2): 2
                case (155, 0), (185, 1), (187, 2): 6
                case (_, 3): 0
                default: -20
                }
            },
            boundary: { frame in
                let starts = [8, 42, 90, 1_240, 1_488]
                let ends = [32, 80, 116, 1_488, 1_520]
                return (starts.contains(frame) ? 5 : -10, ends.contains(frame) ? 5 : -10)
            }, samples: Self.audio(frames: 1_600, voiced: [8..<116]),
            melFrames: 1_600, offset: 0)
        #expect(words.map(\.start) == [0.08, 0.42, 0.90])
        #expect(words.map(\.end) == [0.32, 0.80, 1.16])
    }

    @Test("a real pause between words and a long voiced note both survive alignment")
    func sustainedSpeech() throws {
        let words = try Self.speechAligner().align(
            tokens: [7, 7], noSpaces: false,
            ctcScore: { frame, label in
                let voiced = (2...25).contains(frame) || frame == 81
                return label == (voiced ? 2 : 3) ? 0 : -12
            },
            boundary: { frame in
                ([12, 633].contains(frame) ? 5 : -10, [210, 667].contains(frame) ? 5 : -10)
            }, samples: Self.audio(frames: 700, voiced: [12..<210, 633..<667]),
            melFrames: 700, offset: 0)
        #expect(words.map(\.start) == [0.12, 6.33])
        #expect(words.map(\.end) == [2.10, 6.67])
    }

    @Test("a quiet recording keeps the softer speaker's word")
    func quietRecording() throws {
        var samples = [Float](repeating: 0.0001, count: 160 * 300)
        for index in 0..<(160 * 30) { samples[index] = 0.001 }
        let words = try Self.speechAligner().align(
            tokens: [7, 7], noSpaces: false,
            ctcScore: { frame, label in
                let voiced = frame == 2 || frame == 30
                return label == (voiced ? 2 : 3) ? 0 : -10
            },
            boundary: { frame in
                ([10, 232].contains(frame) ? 5 : -10, [28, 263].contains(frame) ? 5 : -10)
            }, samples: samples[...], melFrames: 300, offset: 0)
        #expect(words.map(\.start) == [0.10, 2.32])
    }

    @Test("the original timing path survives when the text cannot fit outside a pause")
    func impossiblePause() throws {
        let best = [0, 1, 0, 1, 0]
        let spans = try CohereTranscribe2Aligner.ctcSpans(
            frames: 5, labels: [1, 1], blank: 0, pauses: [true, true, false, true, true], wordLengths: [1, 1]
        ) { frame, label in label == best[frame] ? 0 : -5 }
        #expect(spans.map(\.start) == [1, 3])
    }

    @Test("CTC alignment follows the frames where each label scores highest")
    func ctcSpans() throws {
        // Labels 1 then 2, blank 0. Frames: blank, 1, 1, blank, 2, blank.
        let best = [0, 1, 1, 0, 2, 0]
        let spans = try CohereTranscribe2Aligner.ctcSpans(frames: 6, labels: [1, 2], blank: 0) { frame, label in
            label == best[frame] ? 0 : -5
        }
        #expect(spans.map(\.start) == [1, 4])
        #expect(spans.map(\.end) == [3, 5])
    }

    @Test("a repeated label needs a blank between its two frames")
    func repeatedLabel() throws {
        let best = [1, 0, 1]
        let spans = try CohereTranscribe2Aligner.ctcSpans(frames: 3, labels: [1, 1], blank: 0) { frame, label in
            label == best[frame] ? 0 : -5
        }
        #expect(spans.map(\.start) == [0, 2])
    }

    @Test("too few frames for the labels is an error")
    func tooFewFrames() {
        #expect(throws: CohereTranscribe2Error.self) {
            try CohereTranscribe2Aligner.ctcSpans(frames: 1, labels: [1, 1], blank: 0) { _, _ in 0 }
        }
    }

    @Test("word boundaries go to the strongest scores near their anchors, in order and long enough")
    func boundaries() throws {
        var starts = [Double](repeating: -10, count: 100)
        var ends = [Double](repeating: -10, count: 100)
        starts[10] = 0
        ends[30] = 0
        starts[30] = 0
        ends[60] = 0
        let placed = try #require(
            CohereTranscribe2Aligner.placeWordBoundaries(
                startScores: starts, endScores: ends, anchors: [(12, 28), (33, 58)],
                window: 48, penalty: 0.05, minimumDuration: 6))
        #expect(placed.map(\.start) == [10, 30])
        #expect(placed.map(\.end) == [30, 60])
    }

    @Test("a placement that cannot fit returns nil")
    func impossibleBoundaries() {
        let scores = [Double](repeating: 0, count: 5)
        #expect(
            CohereTranscribe2Aligner.placeWordBoundaries(
                startScores: scores, endScores: scores, anchors: [(0, 1), (1, 2)],
                window: 1, penalty: 0.05, minimumDuration: 6) == nil)
    }

    // MARK: - Windows and the loop guard

    private static let rate = 16_000

    private static func replySamples(at times: [Int], duration: Double = 0.26) -> [Float] {
        var samples = [Float](repeating: 0.0001, count: 40 * rate)
        for second in times {
            for i in 0..<Int(duration * Double(rate)) {
                samples[second * rate + i] = 0.012 * sin(Float(i) * 0.08)
            }
        }
        return samples
    }

    @Test("one brief reply in an empty window gets a second pass at its original time")
    func isolatedReply() throws {
        let span = (5 * Self.rate)..<(40 * Self.rate)
        var calls: [Range<Int>] = []
        let result = try CohereTranscribe2Engine.transcribeGuarded(
            Self.replySamples(at: [18]), span: span, rate: Self.rate
        ) { range in
            calls.append(range)
            if range == span { return ("", []) }
            return ("Sure.", [.init(text: "Sure.", start: 18.01, end: 18.25)])
        }
        #expect(calls.count == 2)
        let retry = try #require(calls.last)
        let halfSecond = Self.rate / 2
        #expect(retry.lowerBound <= 18 * Self.rate - halfSecond)
        #expect(retry.upperBound >= Int(18.26 * Double(Self.rate)) + halfSecond)
        #expect(retry.count < 2 * Self.rate)
        #expect(result.map(\.text) == ["Sure."])
        #expect(result.flatMap(\.words).map(\.start) == [18.01])
    }

    @Test("incidental sounds do not hide a sustained reply", arguments: [1, 2, 3])
    func noisyReply(knockFrames: Int) throws {
        var samples = Self.replySamples(at: [18])
        for second in [6, 27] {
            for i in 0..<(Self.rate / 25) { samples[second * Self.rate + i] = 0.002 }
        }
        for index in 0..<(knockFrames * Self.rate / 50) {
            samples[9 * Self.rate + index] = 0.08 * sin(Float(index) * 0.06)
        }
        var attempts = 0
        let result = try CohereTranscribe2Engine.transcribeGuarded(
            samples, span: samples.indices, rate: Self.rate
        ) { _ in
            attempts += 1
            if attempts == 1 { return ("", []) }
            return ("Sure.", [.init(text: "Sure.", start: 18.01, end: 18.25)])
        }
        #expect(attempts == 2)
        #expect(result.map(\.text) == ["Sure."])
    }

    @Test("a retry cannot introduce a sentence or a word timed outside the sound")
    func unreliableReply() throws {
        let samples = Self.replySamples(at: [8])
        let word = CtcForcedAlignment.AlignedWord(text: "No.", start: 8.03, end: 8.21)
        let early = CtcForcedAlignment.AlignedWord(text: "No.", start: 7.62, end: 7.72)
        for retry in [[word, word], [early], []] {
            var attempts = 0
            let result = try CohereTranscribe2Engine.transcribeGuarded(
                samples, span: samples.indices, rate: Self.rate
            ) { _ in
                attempts += 1
                return attempts == 1 ? ("", []) : ("No.", retry)
            }
            #expect(attempts == 2)
            #expect(result.allSatisfy { $0.text.isEmpty })
        }
    }

    @Test("silence, clicks, multiple bursts and nonempty results skip the retry")
    func skipReplyRetry() throws {
        let quiet = Self.replySamples(at: [])
        let reply = Self.replySamples(at: [18])
        for (samples, text) in [
            (quiet, ""), (Self.replySamples(at: [18], duration: 0.04), ""),
            (Self.replySamples(at: [6, 31]), ""), (Self.replySamples(at: [8], duration: 1.9), ""),
            (reply, "Right."), (Array(reply[(17 * Self.rate)..<(19 * Self.rate)]), ""),
        ] {
            var attempts = 0
            let result = try CohereTranscribe2Engine.transcribeGuarded(
                samples, span: samples.indices, rate: Self.rate
            ) { _ in
                attempts += 1
                return (text, [])
            }
            #expect(attempts == 1)
            #expect(result.map(\.text) == [text])
        }
    }

    @Test("one 8-word run three times is a loop, twice is not")
    func loopGuard() {
        let run = "send the notes to the team before friday"
        #expect(CohereTranscribe2Engine.loops([run, run, run].joined(separator: " ")))
        #expect(!CohereTranscribe2Engine.loops([run, run, "and that is all"].joined(separator: " ")))
        #expect(!CohereTranscribe2Engine.loops("short"))
    }

    @Test("windows cover the recording without gaps and cut where it is quiet")
    func windows() {
        let rate = 16_000
        // 80 s of tone with 100 ms of silence at 32 s and at 66 s.
        var samples = [Float](repeating: 0.3, count: 80 * rate)
        for start in [32 * rate, 66 * rate] {
            for index in start..<(start + 1_600) { samples[index] = 0 }
        }
        let spans = CohereTranscribe2Engine.windows(samples, rate: rate, windowSeconds: 35)
        #expect(spans.first?.lowerBound == 0)
        #expect(spans.last?.upperBound == samples.count)
        for (left, right) in zip(spans, spans.dropFirst()) { #expect(left.upperBound == right.lowerBound) }
        #expect(spans.allSatisfy { $0.count <= 35 * rate })
        #expect(spans[0].upperBound == 32 * rate)
        #expect(spans[1].upperBound == 66 * rate)
    }

    // MARK: - Contract

    @Test("the contract fills the prompt and counts encoder frames")
    func contract() throws {
        let json = """
            {"format": 1,
             "files": {"encoder": {"file": "CohereEncoder.mlmodelc"}, "timing_heads": {"file": "H.mlmodelc"},
                       "cross_kv": {"file": "K.mlmodelc"}, "decoder_step": {"file": "D.mlmodelc"}},
             "sample_rate": 16000,
             "mel": {"n_fft": 512, "win_length": 400, "hop_length": 160, "mels": 128, "preemphasis": 0.97,
                     "dither": 1e-05, "log_guard": 5.96e-08, "normalize_epsilon": 1e-05, "filters": "mel_filters.bin"},
             "windows": [{"seconds": 35, "mel_frames": 3501, "encoder_frames": 438},
                         {"seconds": 5, "mel_frames": 501, "encoder_frames": 63}],
             "subsampling_factor": 8,
             "decoder": {"layers": 8, "heads": 8, "kv_heads": 4, "head_dim": 128, "cache_length": 352, "vocab_size": 16384},
             "tokens": {"eos": 3, "prompt_template": [13764, 7, 4, 5, "<|{transcript_mode}|>", "<|{language}|>"],
                        "languages": {"en": 62, "auto": 21}, "transcript_modes": {"verbatim": 221, "clean": 222}},
             "timing": {"timestamp_layer": 8, "boundary_layer": 24, "ctc_classes": 14965, "blank": 14964,
                        "ctc_vocab": "ctc_vocab.json", "boundary_window_frames": 48, "boundary_penalty": 0.05,
                        "boundary_min_duration_frames": 6},
             "tokenizer": "tokenizer.json"}
            """
        let contract = try JSONDecoder().decode(CohereTranscribe2Contract.self, from: Data(json.utf8))
        #expect(contract.files.encoderFiles == ["CohereEncoder.mlmodelc"])
        #expect(contract.prompt(mode: "clean", language: "auto") == [13764, 7, 4, 5, 222, 21])
        #expect(contract.prompt(mode: "loud", language: "auto") == nil)
        #expect(contract.encoderFrames(forMelFrames: 3_500) == 438)
        #expect(contract.encoderFrames(forMelFrames: 500) == 63)
        #expect(contract.window(forSamples: 4 * 16_000).seconds == 5)
        #expect(contract.window(forSamples: 20 * 16_000).seconds == 35)
        #expect(contract.largestWindow.encoderFrames == 438)
        #expect(contract.computeUnits == nil)
    }

    // MARK: - Download list

    @Test("the checksum list is read, and a path that leaves the folder is refused")
    func checksums() throws {
        let digest = String(repeating: "ab", count: 32)
        let entries = try HuggingFaceSnapshot.parseChecksums("\(digest)  a/b.bin\n\n\(digest)  c.json\n")
        #expect(entries == [.init(path: "a/b.bin", sha256: digest), .init(path: "c.json", sha256: digest)])
        #expect(throws: HuggingFaceSnapshot.SnapshotError.self) {
            try HuggingFaceSnapshot.parseChecksums("\(digest)  ../escape")
        }
        #expect(throws: HuggingFaceSnapshot.SnapshotError.self) {
            try HuggingFaceSnapshot.parseChecksums("short  file")
        }
    }

    @Test("a file is checked against its digest")
    func digest() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("abc".utf8).write(to: folder.appendingPathComponent("x"))
        let sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        #expect(try HuggingFaceSnapshot.digest(of: folder.appendingPathComponent("x")) == sha)
        #expect(HuggingFaceSnapshot.verified([.init(path: "x", sha256: sha)], in: folder))
        #expect(
            !HuggingFaceSnapshot.verified([.init(path: "x", sha256: String(repeating: "0", count: 64))], in: folder))
        #expect(!CohereTranscribe2Engine.filesPresent(in: folder))
    }

    // MARK: - Settings

    @Test("Cohere Transcribe 2 needs its own unit and no aligner")
    func requiredUnits() {
        for model in [LocalTranscriptionModel.cohere2Nano, .cohere2] {
            var settings = AppSettings()
            settings.processing.transcription = .local
            settings.processing.localTranscriptionModel = model
            let units = LocalModelUnit.required(for: settings)
            #expect(units.contains(model == .cohere2 ? .cohere2 : .cohere2Nano))
            #expect(!units.contains(.ctcAligner))
            #expect(TranscriptWording.isOffered(by: model))
        }
        #expect(!TranscriptWording.isOffered(by: .parakeet))
        #expect(LocalTranscriptionModel.offered.contains(.cohere2Nano))
        #expect(LocalTranscriptionModel.offered.contains(.cohere2))
    }

    @Test("settings written before the wording choice read as word for word")
    func wordingDefault() throws {
        let decoded = try JSONDecoder().decode(
            ProcessingSettings.self, from: Data(#"{"localTranscriptionModel": "cohere-2-nano"}"#.utf8))
        #expect(decoded.localTranscriptWording == .verbatim)
        var settings = ProcessingSettings()
        settings.localTranscriptWording = .clean
        let roundTrip = try JSONDecoder().decode(ProcessingSettings.self, from: JSONEncoder().encode(settings))
        #expect(roundTrip.localTranscriptWording == .clean)
    }

    @Test("the backend names the build and the wording in its identifier")
    func backendIdentifier() {
        let models = LocalModelManager(
            applicationSupport: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let nano = CohereTranscribe2TranscriptionBackend(models: models, model: .cohere2Nano, wording: .verbatim)
        let full = CohereTranscribe2TranscriptionBackend(models: models, model: .cohere2, wording: .clean)
        #expect(nano.identifier == LocalSpeechStack.cohere2NanoBackendIdentifier)
        #expect(full.identifier == LocalSpeechStack.cohere2BackendIdentifier + "-clean")
        #expect(nano.timing == .words)
        #expect(nano.limits == .none)
    }
}

@Suite("CohereTranscribe2 review fixes")
struct CohereTranscribe2ReviewFixTests {
    private static func tokenizer() throws -> CohereTranscribe2Tokenizer {
        let json = """
            {"model": {"type": "BPE", "vocab": {"<unk>": 0, "▁hi": 1, "▁there": 2, ",": 3}, "merges": []},
             "added_tokens": [{"id": 4, "content": "<|endoftext|>", "special": true}]}
            """
        return try CohereTranscribe2Tokenizer(data: Data(json.utf8))
    }

    @Test("a window the timing heads cannot place keeps its words, spread over the window")
    func evenlySpacedFallback() throws {
        let tokenizer = try Self.tokenizer()
        let aligner = try CohereTranscribe2Aligner(
            tokenizer: tokenizer, ctcVocabulary: ["<unk>", "▁hi"],
            timing: .init(
                ctcClasses: 3, blank: 2, ctcVocab: "", boundaryWindowFrames: 48, boundaryPenalty: 0.05,
                boundaryMinDurationFrames: 6), melHop: 160)
        let words = aligner.evenlySpaced(tokens: [1, 3, 2, 4], noSpaces: false, from: 10, to: 12)
        #expect(words.map(\.text) == ["hi,", "there"])
        #expect(words.map(\.start) == [10, 11])
        #expect(words.map(\.end) == [11, 12])
        #expect(aligner.evenlySpaced(tokens: [4], noSpaces: false, from: 0, to: 1).isEmpty)
    }

    @Test("a checksum line marked binary keeps its path")
    func binaryMarker() throws {
        let digest = String(repeating: "cd", count: 32)
        let entries = try HuggingFaceSnapshot.parseChecksums("\(digest) *weights/weight.bin\n")
        #expect(entries == [.init(path: "weights/weight.bin", sha256: digest)])
    }

    @Test("an unknown transcript wording falls back without resetting the other settings")
    func unknownWording() throws {
        let json =
            #"{"localTranscriptionModel": "parakeet", "localTranscriptWording": "poetic", "transcription": "openai"}"#
        let decoded = try JSONDecoder().decode(ProcessingSettings.self, from: Data(json.utf8))
        #expect(decoded.localTranscriptWording == .verbatim)
        #expect(decoded.localTranscriptionModel == .parakeet)
        #expect(decoded.transcription == .openAI)
    }
}

/// Serves a fixed set of files for the downloader, and counts requests.
final class SnapshotStubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var files: [String: Data] = [:]
    nonisolated(unsafe) static var requested: [String] = []
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let body: Data? = Self.lock.withLock {
            Self.requested.append(path)
            if path.contains("/api/models/") {
                let items = Self.files.map {
                    ["type": "file", "path": $0.key, "size": $0.value.count] as [String: Any]
                }
                return try? JSONSerialization.data(withJSONObject: items)
            }
            return Self.files.first { path.hasSuffix("/" + $0.key) }?.value
        }
        let status = body == nil ? 404 : 200
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("HuggingFaceSnapshot download", .serialized)
struct HuggingFaceSnapshotDownloadTests {
    private static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SnapshotStubProtocol.self]
        return URLSession(configuration: configuration)
    }

    private static func sha(_ data: Data) -> String {
        SHA256Digest.hex(of: data)
    }

    @Test("files are fetched and checked, a good file on disk is kept, and progress reaches the end")
    func downloadsAndResumes() async throws {
        let model = Data("model weights".utf8)
        let config = Data("{}".utf8)
        let sums = "\(Self.sha(model))  weights/model.bin\n\(Self.sha(config))  config.json\n"
        SnapshotStubProtocol.lock.withLock {
            SnapshotStubProtocol.files = [
                "SHA256SUMS": Data(sums.utf8), "weights/model.bin": model, "config.json": config,
            ]
            SnapshotStubProtocol.requested = []
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Already on disk with the right digest: not fetched again.
        try config.write(to: folder.appendingPathComponent("config.json"))
        let snapshot = HuggingFaceSnapshot(repository: "owner/model", revision: "abc")
        let reports = ProgressLog()
        try await snapshot.download(to: folder, session: Self.session()) { reports.add($0) }
        #expect(try Data(contentsOf: folder.appendingPathComponent("weights/model.bin")) == model)
        #expect(CohereTranscribe2Engine.filesPresent(in: folder))
        let requested = SnapshotStubProtocol.lock.withLock { SnapshotStubProtocol.requested }
        #expect(requested.contains { $0.hasSuffix("/weights/model.bin") })
        #expect(!requested.contains { $0.hasSuffix("/config.json") })
        #expect(reports.values.last == 1)
    }

    @Test("an update swaps in the changed files, keeps an unchanged one, and clears files left by a quit")
    func anUpdateSwapsInTheChangedFiles() async throws {
        let same = Data("unchanged".utf8)
        let oldB = Data("old b".utf8)
        let newB = Data("new b".utf8)
        let newSums = "\(Self.sha(same))  a.bin\n\(Self.sha(newB))  b.bin\n"
        SnapshotStubProtocol.lock.withLock {
            SnapshotStubProtocol.files = ["SHA256SUMS": Data(newSums.utf8), "a.bin": same, "b.bin": newB]
            SnapshotStubProtocol.requested = []
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try same.write(to: folder.appendingPathComponent("a.bin"))
        try oldB.write(to: folder.appendingPathComponent("b.bin"))
        try Data("\(Self.sha(same))  a.bin\n\(Self.sha(oldB))  b.bin\n".utf8)
            .write(to: folder.appendingPathComponent("SHA256SUMS"))
        try Data("left by a quit".utf8).write(to: folder.appendingPathComponent(".download-stale"))
        let snapshot = HuggingFaceSnapshot(repository: "owner/model", revision: "def")
        try await snapshot.download(to: folder, session: Self.session()) { _ in }
        #expect(try Data(contentsOf: folder.appendingPathComponent("b.bin")) == newB)
        #expect(try Data(contentsOf: folder.appendingPathComponent("SHA256SUMS")) == Data(newSums.utf8))
        let requested = SnapshotStubProtocol.lock.withLock { SnapshotStubProtocol.requested }
        #expect(!requested.contains { $0.hasSuffix("/a.bin") }, "an unchanged file is not fetched")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter {
            $0.hasPrefix(".download-")
        }
        #expect(leftovers.isEmpty)
    }

    @Test("an update that fails part way leaves every file of the copy it found")
    func anUpdateThatFailsPartWayLeavesEveryFileOfTheCopyItFound() async throws {
        let oldA = Data("old a".utf8)
        let oldB = Data("old b".utf8)
        let newA = Data("new a".utf8)
        let oldSums = "\(Self.sha(oldA))  a.bin\n\(Self.sha(oldB))  b.bin\n"
        let newSums = "\(Self.sha(newA))  a.bin\n\(Self.sha(Data("new b".utf8)))  b.bin\n"
        SnapshotStubProtocol.lock.withLock {
            // b.bin arrives damaged, after a.bin arrived whole.
            SnapshotStubProtocol.files = [
                "SHA256SUMS": Data(newSums.utf8), "a.bin": newA, "b.bin": Data("damaged".utf8),
            ]
            SnapshotStubProtocol.requested = []
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try oldA.write(to: folder.appendingPathComponent("a.bin"))
        try oldB.write(to: folder.appendingPathComponent("b.bin"))
        try Data(oldSums.utf8).write(to: folder.appendingPathComponent("SHA256SUMS"))
        let snapshot = HuggingFaceSnapshot(repository: "owner/model", revision: "def")
        await #expect(throws: HuggingFaceSnapshot.SnapshotError.self) {
            try await snapshot.download(to: folder, session: Self.session()) { _ in }
        }
        #expect(try Data(contentsOf: folder.appendingPathComponent("a.bin")) == oldA, "no half-updated model")
        #expect(try Data(contentsOf: folder.appendingPathComponent("SHA256SUMS")) == Data(oldSums.utf8))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter {
            $0.hasPrefix(".download-")
        }
        #expect(leftovers.isEmpty)
    }

    @Test("a file that does not match its checksum is refused and not moved into place")
    func mismatchIsRefused() async throws {
        let sums = "\(Self.sha(Data("expected".utf8)))  model.bin\n"
        SnapshotStubProtocol.lock.withLock {
            SnapshotStubProtocol.files = ["SHA256SUMS": Data(sums.utf8), "model.bin": Data("tampered".utf8)]
            SnapshotStubProtocol.requested = []
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let snapshot = HuggingFaceSnapshot(repository: "owner/model", revision: "abc")
        await #expect(throws: HuggingFaceSnapshot.SnapshotError.self) {
            try await snapshot.download(to: folder, session: Self.session()) { _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("model.bin").path))
        #expect(!CohereTranscribe2Engine.filesPresent(in: folder))
    }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []
    func add(_ value: Double) { lock.withLock { stored.append(value) } }
    var values: [Double] { lock.withLock { stored } }
}

enum SHA256Digest {
    static func hex(of data: Data) -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? data.write(to: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        return (try? HuggingFaceSnapshot.digest(of: folder)) ?? ""
    }
}
