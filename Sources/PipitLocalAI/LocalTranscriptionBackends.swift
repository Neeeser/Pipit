import Foundation
import PipitCore

/// Parakeet TDT v3 behind the transcription protocol.
///
/// Takes a whole track in one pass and returns word timings of its own, so it
/// needs neither chunking nor the aligner.
public struct ParakeetTranscriptionBackend: TranscriptionBackend {
    private let models: LocalModelManager

    public init(models: LocalModelManager) {
        self.models = models
    }

    public var identifier: String { LocalSpeechStack.parakeetBackendIdentifier }
    public var isLocal: Bool { true }
    public var limits: BackendAudioLimits { .none }
    public var timing: TranscriptTiming { .words }

    public func transcribe(
        audio: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranscriptionOutput {
        let result = try await models.transcribeParakeet(audio: audio)
        progress(1)
        return TranscriptionOutput(
            segments: CtcForcedAlignment.segments(
                from: result.words,
                pauseSeconds: LocalAlignmentTuning.segmentPauseSeconds,
                maximumSeconds: LocalAlignmentTuning.segmentMaximumSeconds
            ),
            text: result.text,
            durationSeconds: result.durationSeconds
        )
    }
}

/// Parakeet Ultra behind the transcription protocol: the Parakeet pass with
/// post-trained weights. A benchmark candidate, wired only where the
/// evaluation tool asks for it.
public struct ParakeetUltraTranscriptionBackend: TranscriptionBackend {
    private let models: LocalModelManager

    public init(models: LocalModelManager) {
        self.models = models
    }

    public var identifier: String { LocalSpeechStack.parakeetUltraBackendIdentifier }
    public var isLocal: Bool { true }
    public var limits: BackendAudioLimits { .none }
    public var timing: TranscriptTiming { .words }

    public func transcribe(
        audio: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranscriptionOutput {
        let result = try await models.transcribeParakeetUltra(audio: audio)
        progress(1)
        return TranscriptionOutput(
            segments: CtcForcedAlignment.segments(
                from: result.words,
                pauseSeconds: LocalAlignmentTuning.segmentPauseSeconds,
                maximumSeconds: LocalAlignmentTuning.segmentMaximumSeconds
            ),
            text: result.text,
            durationSeconds: result.durationSeconds
        )
    }
}

/// Cohere Transcribe behind the transcription protocol.
///
/// The strongest raw model on the meeting-audio leaderboard, and a text-only
/// one: it returns no timings, so the alignment stage supplies them per chunk.
/// Chunks are one model window long, which keeps the library's own window
/// stitching out of the path and every alignment trellis short.
///
/// End to end it ranks behind Parakeet: 36.0% median filler-stripped WER over
/// 14 AMI cases against Parakeet's 20.2%, which is why Parakeet is the
/// default.
public struct CohereTranscriptionBackend: TranscriptionBackend {
    private let models: LocalModelManager

    public init(models: LocalModelManager) {
        self.models = models
    }

    public var identifier: String { LocalSpeechStack.cohereBackendIdentifier }
    public var isLocal: Bool { true }
    public var limits: BackendAudioLimits {
        BackendAudioLimits(maximumSeconds: LocalCohereTuning.chunkSeconds)
    }
    public var timing: TranscriptTiming { .text }

    public func transcribe(
        audio: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranscriptionOutput {
        let text = try await models.transcribeCohere(audio: audio)
        progress(1)
        return TranscriptionOutput(segments: [], text: text)
    }
}

/// Canary-1B-v2 behind the transcription protocol.
///
/// Cohere Transcribe 2 or its Nano model behind the transcription protocol.
/// Takes a whole track, cuts its own windows, and returns word timings from
/// the model's own heads, so like Parakeet it needs no alignment stage.
public struct CohereTranscribe2TranscriptionBackend: TranscriptionBackend {
    private let models: LocalModelManager
    private let unit: LocalModelUnit
    private let wording: TranscriptWording

    /// `model` is `.cohere2Nano` or `.cohere2`.
    public init(models: LocalModelManager, model: LocalTranscriptionModel, wording: TranscriptWording) {
        self.models = models
        unit = model == .cohere2 ? .cohere2 : .cohere2Nano
        self.wording = wording
    }

    public var identifier: String {
        let base =
            unit == .cohere2
            ? LocalSpeechStack.cohere2BackendIdentifier : LocalSpeechStack.cohere2NanoBackendIdentifier
        return wording == .clean ? base + "-clean" : base
    }

    public var isLocal: Bool { true }
    public var limits: BackendAudioLimits { .none }
    public var timing: TranscriptTiming { .words }

    public func transcribe(
        audio: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranscriptionOutput {
        let result = try await models.transcribeCohere2(unit: unit, audio: audio, wording: wording)
        progress(1)
        return TranscriptionOutput(
            segments: CtcForcedAlignment.segments(
                from: result.words,
                pauseSeconds: LocalAlignmentTuning.segmentPauseSeconds,
                maximumSeconds: LocalAlignmentTuning.segmentMaximumSeconds
            ),
            text: result.text,
            durationSeconds: result.durationSeconds
        )
    }
}

/// A benchmark candidate, beta in the pinned FluidAudio, constructed only for
/// a meeting whose settings name it, which no settings surface offers yet.
/// Text-only like Cohere, so the alignment stage supplies its timings, and
/// chunked at Canary's own 15-second model window so the library's overlap
/// stitching never runs.
public struct CanaryTranscriptionBackend: TranscriptionBackend {
    private let models: LocalModelManager

    public init(models: LocalModelManager) {
        self.models = models
    }

    public var identifier: String { LocalSpeechStack.canaryBackendIdentifier }
    public var isLocal: Bool { true }
    public var limits: BackendAudioLimits {
        BackendAudioLimits(maximumSeconds: LocalCanaryTuning.chunkSeconds)
    }
    public var timing: TranscriptTiming { .text }

    public func transcribe(
        audio: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranscriptionOutput {
        let text = try await models.transcribeCanary(audio: audio)
        progress(1)
        return TranscriptionOutput(segments: [], text: text)
    }
}

/// The CTC forced aligner behind the alignment protocol.
public struct CtcTranscriptAligner: TranscriptAligner {
    private let models: LocalModelManager

    public init(models: LocalModelManager) {
        self.models = models
    }

    public var identifier: String { LocalSpeechStack.alignerIdentifier }

    public func align(audio: URL, text: String) async throws -> [RawTranscriptSegment] {
        try await models.alignTranscript(audio: audio, text: text)
    }
}
