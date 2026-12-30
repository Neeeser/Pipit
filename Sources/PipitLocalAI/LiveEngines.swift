import Foundation
import PipitAudio
import PipitCore

/// One live engine for one track of one recording.
///
/// The caller hands it 16 kHz mono samples in timeline order and reads text
/// from `updates`. Every engine with a live path fits behind this, so the live
/// transcript does not care which one the person chose.
public protocol LiveTrackEngine: Sendable {
    /// Text as the engine produces it, in seconds on the recording's timeline.
    var updates: AsyncStream<LiveTextUpdate> { get }
    /// The next samples, starting `start` samples into the timeline. Calls
    /// for one engine are made one after another, never overlapping.
    func feed(_ samples: [Float], start: Int) async
    /// Settles whatever is still provisional and ends `updates`.
    func finish() async
}

public enum LiveEngineError: Error, Sendable, Equatable {
    /// The engine has no live path, or this Mac cannot run it.
    case unavailable
}

extension LocalModelManager {
    /// A live engine for one track, of the kind `engine` names. `wording`
    /// applies to the engines that offer clean text and is ignored by the rest.
    ///
    /// Throws when the engine cannot run live here: Apple's needs macOS 26,
    /// and the phrase engines need their model and the voice detector
    /// installed.
    public func liveEngine(
        _ engine: LocalTranscriptionModel, wording: TranscriptWording = .verbatim, track: CaptureTrack? = nil
    ) async throws -> any LiveTrackEngine {
        switch engine.liveTranscription {
        case .streaming:
            #if compiler(>=6.2)
                if #available(macOS 26.0, *) { return try await AppleLiveEngine.start() }
            #endif
            throw LiveEngineError.unavailable
        case .phrases:
            // Held until the engine finishes or is dropped, so a quiet stretch
            // in a long call does not release the models and make the next
            // phrase wait for a reload.
            let modelLease = lease()
            let activity = try await liveVoiceActivity()
            let transcribe: PhraseLiveEngine.Transcribe
            switch engine {
            case .cohere2, .cohere2Nano:
                // Loaded here rather than on the first phrase: the first load
                // on a Mac compiles the model for its chips, which takes most
                // of a minute, and the session is still starting then.
                try await loadedCohere2(engine == .cohere2 ? .cohere2 : .cohere2Nano).load()
                let clean = TranscriptWording.isOffered(by: engine) ? wording : .verbatim
                transcribe = { [self] samples in
                    try await transcribeCohere2Phrase(samples, model: engine, wording: clean)
                }
            default:
                _ = try await loadedParakeet()
                transcribe = { [self] samples in try await transcribeLivePhrase(samples) }
            }
            return PhraseLiveEngine(
                activity: { try await activity.probability($0) }, lease: modelLease, track: track,
                transcribe: transcribe)
        case .none:
            throw LiveEngineError.unavailable
        }
    }
}

/// An engine that reads short phrases, cut at pauses: the voice detector
/// closes a phrase after a short silence and the phrase is transcribed on its
/// own. While a phrase is still open it is read again every couple of seconds,
/// so words show up before the speaker pauses and settle when the phrase
/// closes. Parakeet and Cohere Transcribe 2 run live this way.
public actor PhraseLiveEngine: LiveTrackEngine {
    /// Reads one phrase of 16 kHz mono samples.
    public typealias Transcribe = @Sendable ([Float]) async throws -> LivePhraseText

    private static let window = LiveVoiceActivity.windowSamples
    /// Windows between provisional readings of an open phrase.
    private static let provisionalEvery = 8
    /// The shortest open phrase worth a provisional reading, in windows.
    private static let provisionalMinimum = 4
    /// A gap longer than this restarts the detector, as for echo removal.
    private static let restartGap = Int(2 * LiveTrackResampler.sampleRate)

    public nonisolated let updates: AsyncStream<LiveTextUpdate>
    private let publish: AsyncStream<LiveTextUpdate>.Continuation
    private let activity: @Sendable ([Float]) async throws -> Float
    private let lease: ModelLease
    private let read: Transcribe
    private let isMicrophone: Bool
    private var recentLevels: [(end: Double, level: Float)] = []
    private var segmenter = LiveSpeechSegmenter(tuning: .live)
    /// Samples from `bufferStart`, the timeline index of the first one.
    private var buffer: [Float] = []
    private var bufferStart: Int?
    /// Timeline index of window zero.
    private var origin = 0
    /// Samples of `buffer` already scored by the voice detector.
    private var scored = 0
    private var lastProvisional = 0

    init(
        activity: @escaping @Sendable ([Float]) async throws -> Float, lease: ModelLease,
        track: CaptureTrack? = nil, transcribe: @escaping Transcribe
    ) {
        self.activity = activity
        self.lease = lease
        self.read = transcribe
        self.isMicrophone = track == .mic
        (updates, publish) = AsyncStream<LiveTextUpdate>.makeStream()
    }

    public func feed(_ samples: [Float], start: Int) async {
        if let bufferStart, start - (bufferStart + buffer.count) > Self.restartGap {
            // A paused recording: settle the phrase that was open and start
            // again at the new position rather than scoring the silence.
            await settlePhrase()
            segmenter = LiveSpeechSegmenter(tuning: .live)
            buffer = []
            scored = 0
            lastProvisional = 0
            recentLevels = []
            self.bufferStart = nil
        }
        if bufferStart == nil {
            bufferStart = start
            origin = start
        }
        guard let bufferStart else { return }
        let end = bufferStart + buffer.count
        if start > end { buffer += [Float](repeating: 0, count: start - end) }
        if start >= end {
            buffer += samples
        } else if end - start < samples.count {
            buffer += samples[(end - start)...]
        }
        while buffer.count - scored >= Self.window {
            let window = Array(buffer[scored..<(scored + Self.window)])
            scored += Self.window
            let probability = (try? await activity(window)) ?? 0
            if let phrase = segmenter.push(probability) {
                await transcribe(phrase.start, phrase.end, speechWindows: phrase.speechWindows)
                trim(beforeWindow: phrase.end)
            } else if let open = segmenter.openPhraseStart {
                let length = segmenter.windowCount - open
                if length >= Self.provisionalMinimum, segmenter.windowCount - lastProvisional >= Self.provisionalEvery {
                    lastProvisional = segmenter.windowCount
                    await transcribe(open, segmenter.windowCount)
                }
            } else {
                // The next phrase opens up to its padding before the window
                // that first sounds like speech, which is the next one.
                trim(beforeWindow: max(0, segmenter.windowCount - segmenter.tuning.paddingWindows - 1))
            }
        }
    }

    public func finish() async {
        await settlePhrase()
        publish.finish()
        lease.release()
    }

    private func settlePhrase() async {
        // A short reply at a pause or stop can fit entirely in the last
        // partial window. Only the detector needs a whole window.
        var closed: LiveSpeechSegmenter.Phrase?
        if scored < buffer.count {
            var tail = Array(buffer[scored...])
            tail += [Float](repeating: 0, count: Self.window - tail.count)
            let probability = (try? await activity(tail)) ?? 0
            closed = segmenter.push(probability)
        }
        if let phrase = closed ?? segmenter.finish() {
            await transcribe(phrase.start, phrase.end, speechWindows: phrase.speechWindows)
        }
    }

    /// Reads windows `from..<to` and publishes the text.
    private func transcribe(_ from: Int, _ to: Int, speechWindows: Int? = nil) async {
        let isFinal = speechWindows != nil
        guard let bufferStart else { return }
        let first = origin + from * Self.window - bufferStart
        let last = origin + to * Self.window - bufferStart
        let lower = max(0, first)
        let upper = min(buffer.count, last)
        guard upper > lower else { return }
        let start = Double(origin + from * Self.window) / LiveTrackResampler.sampleRate
        let end = Double(bufferStart + upper) / LiveTrackResampler.sampleRate
        let samples = buffer[lower..<upper]
        let level = isMicrophone ? Self.loudestWindowDB(samples) : nil
        let sustained = (speechWindows ?? 0) * Self.window >= Int(2 * LiveTrackResampler.sampleRate)
        if let level, isDistant(level: level, start: start), !isFinal || sustained {
            // Wait for a quiet phrase to finish before deciding. A short
            // answer still gets a final reading, even if it was whispered.
            if isFinal { recentLevels = [] }
            return
        }
        guard let phrase = try? await read(Array(samples)) else {
            if isFinal { publish.yield(LiveTextUpdate(text: "", isFinal: true, start: start, end: end)) }
            return
        }
        if let level, isFinal, LocalSpeechPolicy.holdsWords(phrase.text) {
            recentLevels.append((end, level))
            if recentLevels.count > 2 { recentLevels.removeFirst() }
        }
        publish.yield(LiveTextUpdate(text: phrase.text, isFinal: isFinal, start: start, end: end))
    }

    /// A level alone cannot tell a distant voice from a quiet microphone.
    /// Require two recent, much louder phrases on this same microphone. A
    /// change of level clears that history so a quieter speaker can take over.
    private func isDistant(level: Float, start: Double) -> Bool {
        level < -48 && recentLevels.count == 2
            && recentLevels.allSatisfy { start - $0.end <= 30 && $0.level - level >= 24 }
    }

    /// Compare the loudest detector windows so silence around short replies
    /// does not make those replies sound quieter.
    private static func loudestWindowDB(_ samples: ArraySlice<Float>) -> Float {
        var peak = Float.leastNormalMagnitude
        for start in stride(from: samples.startIndex, to: samples.endIndex, by: window) {
            let chunk = samples[start..<min(start + window, samples.endIndex)]
            let power = chunk.reduce(Float.zero) { $0 + $1 * $1 } / Float(chunk.count)
            peak = max(peak, power)
        }
        return 10 * log10(peak)
    }

    /// Drops samples before window `index`, which no phrase can reach back to.
    private func trim(beforeWindow index: Int) {
        guard let bufferStart else { return }
        let drop = min(origin + index * Self.window - bufferStart, scored)
        guard drop > 0 else { return }
        buffer.removeFirst(drop)
        scored -= drop
        self.bufferStart = bufferStart + drop
    }
}

#if compiler(>=6.2)
    /// Apple's SpeechAnalyzer behind the live engine interface. Its result
    /// times count from the first sample it was fed, so they are moved onto
    /// the recording's timeline here.
    @available(macOS 26.0, *)
    public actor AppleLiveEngine: LiveTrackEngine {
        public nonisolated let updates: AsyncStream<LiveTextUpdate>
        private let publish: AsyncStream<LiveTextUpdate>.Continuation
        private let transcriber: AppleLiveTranscriber
        private var fed: Int?
        private let offset = LockedBox<Double>(0)
        private var reader: Task<Void, Never>?

        static func start() async throws -> AppleLiveEngine {
            AppleLiveEngine(transcriber: try await AppleLiveTranscriber.start())
        }

        private init(transcriber: AppleLiveTranscriber) {
            self.transcriber = transcriber
            let (updates, publish) = AsyncStream<LiveTextUpdate>.makeStream()
            self.updates = updates
            self.publish = publish
            let offset = self.offset
            reader = Task {
                do {
                    for try await result in transcriber.results {
                        let shift = offset.withLock { $0 }
                        publish.yield(
                            LiveTextUpdate(
                                text: result.text, isFinal: result.isFinal,
                                start: result.start + shift, end: result.end + shift
                            ))
                    }
                } catch {
                    Log.processing.notice("live speech results stopped")
                }
                publish.finish()
            }
        }

        public func feed(_ samples: [Float], start: Int) async {
            if fed == nil {
                fed = start
                offset.withLock { $0 = Double(start) / LiveTrackResampler.sampleRate }
            }
            guard let next = fed else { return }
            // The analyzer counts time by samples fed, so a gap is fed as
            // silence to keep its clock on the recording's. A long one, from a
            // paused recording, is fed as two seconds and the rest is moved
            // into the offset, so minutes of silence are not analysed.
            if start > next {
                let limit = Int(2 * LiveTrackResampler.sampleRate)
                let silence = min(start - next, limit)
                await transcriber.feed([Float](repeating: 0, count: silence))
                let skipped = start - next - silence
                if skipped > 0 { offset.withLock { $0 += Double(skipped) / LiveTrackResampler.sampleRate } }
            }
            let skip = max(0, next - start)
            guard skip < samples.count else { return }
            await transcriber.feed(skip == 0 ? samples : Array(samples[skip...]))
            fed = max(next, start) + samples.count - skip
        }

        public func finish() async {
            try? await transcriber.finish()
            await reader?.value
        }
    }
#endif

/// The live engine the app runs during a call, over a whole recorded track,
/// keeping only the text the engine settled on.
///
/// A benchmark candidate, reachable through `pipit-eval bench --live-engine`
/// with any engine that has a live path. It scores exactly what the
/// live window shows once each line has settled, so the engines can be
/// compared as live engines rather than as after-call passes.
public struct LiveEngineTranscriptionBackend: TranscriptionBackend {
    private let models: LocalModelManager
    private let engine: LocalTranscriptionModel
    private let wording: TranscriptWording

    public init(models: LocalModelManager, engine: LocalTranscriptionModel, wording: TranscriptWording = .verbatim) {
        self.models = models
        self.engine = engine
        self.wording = wording
    }

    public var identifier: String { engine.backendIdentifier + "-live" }
    public var isLocal: Bool { true }
    public var limits: BackendAudioLimits { .none }
    public var timing: TranscriptTiming { .segments }

    public func transcribe(
        audio: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranscriptionOutput {
        let samples = try MonoAudioDecoder.loadMono16k(audio)
        let live = try await models.liveEngine(engine, wording: wording)
        let collector = Task {
            var settled: [LiveTextUpdate] = []
            for await update in live.updates where update.isFinal && !update.text.isEmpty {
                settled.append(update)
            }
            return settled
        }
        let step = Int(LiveTrackResampler.sampleRate)
        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + step)
            await live.feed(Array(samples[offset..<end]), start: offset)
            offset = end
            progress(Double(offset) / Double(max(samples.count, 1)))
        }
        await live.finish()
        let settled = await collector.value.sorted { $0.start < $1.start }
        return TranscriptionOutput(
            segments: settled.map {
                RawTranscriptSegment(start: $0.start, end: $0.end, text: $0.text, speaker: nil)
            },
            text: settled.map(\.text).joined(separator: " "),
            durationSeconds: Double(samples.count) / LiveTrackResampler.sampleRate
        )
    }
}
