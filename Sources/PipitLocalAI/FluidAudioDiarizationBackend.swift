import FluidAudio
import Foundation
import PipitAudio
import PipitCore

/// On-device diarization with the FluidAudio offline VBx pipeline.
///
/// Not the classic WeSpeaker pipeline: on the same 15-minute call the offline
/// one ran at RTFx 250 against 99 and found two speakers where the classic one
/// invented a third.
public struct FluidAudioDiarizationBackend: DiarizationBackend {
    private let models: LocalModelManager
    /// Cached under this key so "re-analyze speakers" can skip segmentation and
    /// embedding extraction, which are 97% of the work.
    private let cacheKey: String?
    fileprivate var live = false

    public init(models: LocalModelManager, cacheKey: String? = nil) {
        self.models = models
        self.cacheKey = cacheKey
    }

    public var identifier: String { LocalSpeechStack.diarizerBackendIdentifier }
    public var isLocal: Bool { true }
    public var limits: BackendAudioLimits { .none }
    public var producesEmbeddings: Bool { true }
    /// Speakers only. The track's words come from the transcription backend,
    /// whichever one that is.
    public var producesTranscript: Bool { false }

    public func diarize(
        audio: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> DiarizationOutput {
        try await models.diarize(
            audio: audio, cacheKey: cacheKey, speakerCount: nil, live: live, progress: progress
        )
    }
}

/// Extracts speaker vectors for intervals another backend decided.
///
/// What keeps voice memory local when diarization is not: choosing the cloud
/// diarizer costs the vectors, and this puts them back without a second
/// diarization pass.
public struct FluidAudioEmbeddingExtractor: SpeakerEmbeddingExtractor {
    private let models: LocalModelManager

    public init(models: LocalModelManager) {
        self.models = models
    }

    public var model: EmbeddingModelIdentifier { .fluidAudioOffline }

    public func embed(
        audio: URL, intervals: [DiarizationInterval]
    ) async throws -> [DiarizationChunkEmbedding] {
        try await models.embed(audio: audio, intervals: intervals)
    }
}

extension LocalModelManager {
    /// The configuration Pipit ships, with the one tuned field applied.
    public static func diarizerConfiguration(speakerCount: Int?) -> OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig.default
        config.exposeChunkEmbeddings = true
        config.clustering.warmStartFa = LocalDiarizationTuning.warmStartFa
        // Each transcript word takes one speaker label, so overlapping turns are
        // trimmed to one speaker at a time, as FluidAudio advises for ASR words.
        config.postProcessing.exclusiveSegments = true
        // Never set from a participant list, a calendar or a guess. Only a
        // person asking for a specific count on the re-analysis control reaches
        // this, and then it is their number under their review. A count too low
        // merges two real voices into one cluster, renaming cannot split them
        // again, and the merged voice is then enrolled into somebody's profile.
        config.clustering.numSpeakers = speakerCount
        return config
    }

    /// The provenance recorded with every run, so a result can be explained.
    ///
    /// `diarizer` names which diarizer ran. A count a person typed is the one
    /// reason that is known here, since Nemotron cannot be told a count; any
    /// other reason the clusterer ran in place of Nemotron is added by
    /// `LocalDiarizationBackend`.
    public static func diarizerProvenance(speakerCount: Int?) -> [String: String] {
        var provenance = [
            "backend": LocalSpeechStack.diarizerBackendIdentifier,
            "warmStartFa": String(LocalDiarizationTuning.warmStartFa),
            "pipeline": "offline-vbx",
            "diarizer": "vbx",
        ]
        if let speakerCount {
            provenance["numSpeakers"] = String(speakerCount)
            provenance["diarizerReason"] = LocalDiarizationBackend.Reason.speakerCountRequested.rawValue
        }
        return provenance
    }

    /// A live line can straddle several turns. Keep interjections until the
    /// transcript can compare how long each voice spoke over that line.
    public static func liveDiarizerConfiguration() -> OfflineDiarizerConfig {
        var config = diarizerConfiguration(speakerCount: nil)
        config.postProcessing.exclusiveSegments = false
        return config
    }

    /// Keep the first passes on the clusterer. With little solo speech the
    /// overlap model missed more known voices in the first two minutes.
    /// A replay can wait for a cold model load. A recording never should.
    public func diarizeLive(
        audio: URL, waitForModel: Bool = true, matchVoices: Bool = true
    ) async throws -> DiarizationOutput {
        var fallback = FluidAudioDiarizationBackend(models: self)
        fallback.live = true
        guard waitForModel || nemotronReadyForLive,
            MonoAudioDecoder.durationSeconds(audio) >= 180,
            Self.nemotron3FilesPresent(.offline, directory: locations.nemotronDiarizerDirectory)
        else {
            return try await fallback.diarize(audio: audio) { _ in }
        }
        // Do not queue a live update behind a meeting still being processed.
        if !waitForModel, await Self.nemotron3Runs.isBusy {
            return try await fallback.diarize(audio: audio) { _ in }
        }
        let backend = LocalDiarizationBackend(
            primary: Nemotron3DiarizationBackend(models: self), fallback: fallback)
        var output = try await backend.diarize(audio: audio) { _ in }
        guard matchVoices, output.configuration["diarizer"] == "nemotron3" else { return output }
        try Task.checkCancellation()
        let solo = DiarizationInterval.soloSpeech(output.intervals)
        output.chunkEmbeddings = try await embed(audio: audio, intervals: solo, live: true)
        return output
    }

    /// Diarizes one file.
    ///
    /// When `cacheKey` is given, segmentation and embedding extraction are kept
    /// so a later run at a different speaker count re-clusters instead of
    /// starting again. On a 60-minute meeting that is about 1.2 seconds instead
    /// of about 15.
    func diarize(
        audio: URL,
        cacheKey: String?,
        speakerCount: Int?,
        live: Bool = false,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> DiarizationOutput {
        let modelLease = lease()
        defer { modelLease.release() }
        let models = try await loadedDiarizerModels()
        let config = live ? Self.liveDiarizerConfiguration() : Self.diarizerConfiguration(speakerCount: speakerCount)
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: models)

        let result: DiarizationResult
        if let cacheKey, let cached = preparedDiarization(for: cacheKey) {
            progress(0.9)
            do {
                result = try manager.cluster(cached)
            } catch {
                guard let empty = Self.silentMeeting(error, speakerCount: speakerCount)
                else { throw error }
                progress(1)
                return empty
            }
        } else {
            let factory = AudioSourceFactory()
            let (source, loadSeconds) = try factory.makeDiskBackedSource(
                from: audio, targetSampleRate: config.segmentation.sampleRate
            )
            let prepared = try await manager.prepare(
                audioSource: source,
                audioLoadingSeconds: loadSeconds,
                progressCallback: { done, total in
                    guard total > 0 else { return }
                    progress(min(0.9, Double(done) / Double(total) * 0.9))
                }
            )
            do {
                result = try manager.cluster(prepared)
            } catch {
                guard let empty = Self.silentMeeting(error, speakerCount: speakerCount) else {
                    if cacheKey == nil { source.cleanup() }
                    throw error
                }
                if cacheKey == nil { source.cleanup() }
                progress(1)
                return empty
            }
            if let cacheKey {
                cachePreparedDiarization(prepared, source: source, for: cacheKey)
            } else {
                source.cleanup()
            }
        }
        progress(1)
        return Self.output(from: result, configuration: Self.diarizerProvenance(speakerCount: speakerCount))
    }

    /// A diarizer that found no speech has not failed.
    ///
    /// A recording where nobody spoke holds no speaker turns, which is an
    /// answer. Raised as an error it failed the meeting: the transcript,
    /// the markdown and the mixdown were never written, and a recording that
    /// captured exactly what happened was filed as needing attention.
    public static func silentMeeting(_ error: any Error, speakerCount: Int?) -> DiarizationOutput? {
        guard case OfflineDiarizationError.noSpeechDetected = error else { return nil }
        return DiarizationOutput(
            intervals: [], clusters: [],
            configuration: diarizerProvenance(speakerCount: speakerCount)
        )
    }

    /// Re-clusters a meeting already prepared in this session.
    ///
    /// Returns nil when nothing is cached, which happens after a relaunch:
    /// `PreparedDiarization` holds decoded audio, so it is kept in memory and
    /// not written to disk. The caller falls back to a full re-diarization.
    func recluster(cacheKey: String, speakerCount: Int?) async throws -> DiarizationOutput? {
        guard let cached = preparedDiarization(for: cacheKey) else { return nil }
        let modelLease = lease()
        defer { modelLease.release() }
        let models = try await loadedDiarizerModels()
        let manager = OfflineDiarizerManager(config: Self.diarizerConfiguration(speakerCount: speakerCount))
        manager.initialize(models: models)
        let result: DiarizationResult
        do {
            result = try manager.cluster(cached)
        } catch {
            guard let empty = Self.silentMeeting(error, speakerCount: speakerCount)
            else { throw error }
            return empty
        }
        return Self.output(
            from: result, configuration: Self.diarizerProvenance(speakerCount: speakerCount)
        )
    }

    /// Re-analysis entry point. Uses the prepared state from the meeting's
    /// first pass when it is still in memory, and pays the full pass when it is
    /// not: `PreparedDiarization` holds decoded audio and cannot be persisted.
    public func reanalyze(
        meetingID: String, audio: URL, speakerCount: Int?
    ) async throws -> DiarizationOutput {
        if let cached = try await recluster(cacheKey: meetingID, speakerCount: speakerCount) {
            return cached
        }
        return try await diarize(
            audio: audio, cacheKey: meetingID, speakerCount: speakerCount, progress: { _ in }
        )
    }

    /// Diarizes at a given acoustic scaling, for the developer evaluation tool.
    ///
    /// The production path never takes this parameter: `warmStartFa` is a tuned
    /// constant, not a setting. This exists so the A/B that produced the number
    /// can be repeated on real meeting audio.
    public func evaluateDiarization(
        audio: URL, warmStartFa: Double, speakerCount: Int? = nil
    ) async throws -> DiarizationOutput {
        let modelLease = lease()
        defer { modelLease.release() }
        let models = try await loadedDiarizerModels()
        var config = Self.diarizerConfiguration(speakerCount: speakerCount)
        config.clustering.warmStartFa = warmStartFa
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: models)
        let result = try await manager.process(audio)
        var provenance = Self.diarizerProvenance(speakerCount: speakerCount)
        provenance["warmStartFa"] = String(warmStartFa)
        return Self.output(from: result, configuration: provenance)
    }

    func hasPreparedDiarization(cacheKey: String) -> Bool {
        preparedDiarization(for: cacheKey) != nil
    }

    private static func output(
        from result: DiarizationResult, configuration: [String: String]
    ) -> DiarizationOutput {
        let intervals = result.segments.map {
            DiarizationInterval(
                start: Double($0.startTimeSeconds),
                end: Double($0.endTimeSeconds),
                clusterID: $0.speakerId,
                quality: Double($0.qualityScore)
            )
        }
        let chunks = (result.chunkEmbeddings ?? []).map {
            DiarizationChunkEmbedding(
                clusterID: $0.speakerId,
                start: $0.startTimeSeconds,
                end: $0.endTimeSeconds,
                vector: $0.embedding256
            )
        }
        var speechByCluster: [String: Double] = [:]
        var qualityByCluster: [String: (total: Double, count: Int)] = [:]
        for interval in intervals {
            speechByCluster[interval.clusterID, default: 0] += interval.duration
            var entry = qualityByCluster[interval.clusterID] ?? (0, 0)
            entry.total += interval.quality
            entry.count += 1
            qualityByCluster[interval.clusterID] = entry
        }
        var chunkCounts: [String: Int] = [:]
        for chunk in chunks { chunkCounts[chunk.clusterID, default: 0] += 1 }

        let clusters = speechByCluster.keys.sorted().map { id -> DiarizationCluster in
            let quality = qualityByCluster[id].map { $0.count > 0 ? $0.total / Double($0.count) : 1 } ?? 1
            return DiarizationCluster(
                id: id,
                speechSeconds: speechByCluster[id] ?? 0,
                quality: quality,
                chunkCount: chunkCounts[id] ?? 0
            )
        }
        return DiarizationOutput(
            intervals: intervals, clusters: clusters, chunkEmbeddings: chunks,
            configuration: configuration
        )
    }

    // MARK: - embedding a track whose speakers are already known

    /// One vector for the dominant voice in a file that should hold one person.
    ///
    /// Used on the microphone track of a remote call. It is not forced to a
    /// single cluster: a user on speakers records the remote side onto their own
    /// track, which the transcript assembler already exists to undo, and forcing
    /// one cluster would fold that person into the local user's profile. This is
    /// the one profile built without a human confirmation, so it refuses
    /// anything it cannot attribute cleanly.
    ///
    /// Returns nil when the track's dominant voice does not clearly dominate.
    public func embedSingleSpeaker(
        audio: URL, minimumDominantShare: Double = 0.75
    ) async throws -> SingleSpeakerSample? {
        let modelLease = lease()
        defer { modelLease.release() }
        let models = try await loadedDiarizerModels()
        var config = Self.diarizerConfiguration(speakerCount: nil)
        config.exposeChunkEmbeddings = true
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: models)
        let result = try await manager.process(audio)
        guard !result.segments.isEmpty else { return nil }

        var speech: [String: Double] = [:]
        for segment in result.segments {
            speech[segment.speakerId, default: 0] +=
                Double(segment.endTimeSeconds - segment.startTimeSeconds)
        }
        let total = speech.values.reduce(0, +)
        guard total > 0, let dominant = speech.max(by: { $0.value < $1.value }) else { return nil }
        guard dominant.value / total >= minimumDominantShare else {
            Log.processing.notice(
                "mic track not enrolled: dominant voice holds \(Int(dominant.value / total * 100), privacy: .public)% of speech"
            )
            return nil
        }

        let vectors = (result.chunkEmbeddings ?? [])
            .filter { $0.speakerId == dominant.key }
            .map(\.embedding256)
        guard !vectors.isEmpty else { return nil }
        let ownSegments = result.segments.filter { $0.speakerId == dominant.key }
        let quality =
            ownSegments.isEmpty
            ? 1.0
            : ownSegments.reduce(0.0) { $0 + Double($1.qualityScore) } / Double(ownSegments.count)
        return SingleSpeakerSample(
            vector: VoiceVector.centroid(vectors),
            speechSeconds: dominant.value,
            quality: quality,
            spans: ownSegments.map {
                AudioSpan(start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
            }
        )
    }

    /// Vectors for intervals another backend decided.
    ///
    /// Each cluster's audio is concatenated and embedded in one pass, because a
    /// single interval is often under a second and the embedding model needs
    /// more than that. The returned times are mapped back onto the original
    /// timeline, so a later line-level correction can find the vectors that
    /// cover it.
    func embed(audio: URL, intervals: [DiarizationInterval], live: Bool = false) async throws
        -> [DiarizationChunkEmbedding]
    {
        guard !intervals.isEmpty else { return [] }
        let modelLease = lease()
        defer { modelLease.release() }
        let models = try await loadedDiarizerModels()
        // A live pass reads the growing file repeatedly. Keep the source
        // on disk and limit each voice to three minutes of solo speech.
        let disk = live ? try AudioSourceFactory().makeDiskBackedSource(from: audio, targetSampleRate: 16_000).0 : nil
        defer { disk?.cleanup() }
        let samples: any AudioSampleSource
        if let disk {
            samples = disk
        } else {
            samples = ArrayAudioSampleSource(samples: try MonoAudioDecoder.loadMono16k(audio))
        }
        guard samples.sampleCount > 0 else { return [] }
        let rate = 16_000.0

        var byCluster: [String: [DiarizationInterval]] = [:]
        for interval in intervals where interval.duration > 0 {
            byCluster[interval.clusterID, default: []].append(interval)
        }

        var config = Self.diarizerConfiguration(speakerCount: 1)
        config.exposeChunkEmbeddings = true

        var output: [DiarizationChunkEmbedding] = []
        for (clusterID, clusterIntervals) in byCluster {
            let ordered = clusterIntervals.sorted { $0.start < $1.start }
            var concatenated: [Float] = []
            // Where each concatenated span came from, so an embedding's time can
            // be translated back.
            var mapping: [(concatStart: Double, concatEnd: Double, originalStart: Double)] = []
            for interval in ordered {
                let first = max(0, Int(interval.start * rate))
                try Task.checkCancellation()
                let last = min(samples.sampleCount, Int(interval.end * rate))
                guard last > first else { continue }
                let count = live ? min(last - first, 180 * 16_000 - concatenated.count) : last - first
                guard count > 0 else { break }
                let offset = concatenated.count
                let concatStart = Double(offset) / rate
                concatenated.append(contentsOf: repeatElement(0, count: count))
                try concatenated.withUnsafeMutableBufferPointer { buffer in
                    if let base = buffer.baseAddress {
                        try samples.copySamples(into: base.advanced(by: offset), offset: first, count: count)
                    }
                }
                mapping.append(
                    (
                        concatStart: concatStart,
                        concatEnd: Double(concatenated.count) / rate,
                        originalStart: interval.start
                    ))
            }
            // Below a second the embedding model has nothing to work with.
            guard concatenated.count >= Int(rate) else { continue }

            let manager = OfflineDiarizerManager(config: config)
            manager.initialize(models: models)
            // A cluster with no speech in it has no vector to give. Skipping it
            // keeps the other clusters' vectors, which one throw would discard.
            let result: DiarizationResult
            do {
                result = try await manager.process(audio: concatenated)
            } catch OfflineDiarizationError.noSpeechDetected {
                continue
            }
            for chunk in result.chunkEmbeddings ?? [] {
                let (start, end) = Self.originalSpan(
                    concatStart: chunk.startTimeSeconds, concatEnd: chunk.endTimeSeconds, mapping: mapping
                )
                output.append(
                    DiarizationChunkEmbedding(
                        clusterID: clusterID, start: start, end: end, vector: chunk.embedding256
                    ))
            }
        }
        return output.sorted { $0.start < $1.start }
    }

    /// Translates a span in the concatenated audio back to the timeline.
    ///
    /// A span that crosses a join is reported against the piece its start fell
    /// in and clamped to that piece's end, so a returned span never covers audio
    /// the speaker was not in.
    private static func originalSpan(
        concatStart: Double,
        concatEnd: Double,
        mapping: [(concatStart: Double, concatEnd: Double, originalStart: Double)]
    ) -> (Double, Double) {
        for piece in mapping where concatStart >= piece.concatStart && concatStart < piece.concatEnd {
            let offset = concatStart - piece.concatStart
            let length = min(concatEnd, piece.concatEnd) - concatStart
            return (piece.originalStart + offset, piece.originalStart + offset + max(length, 0))
        }
        guard let last = mapping.last else { return (concatStart, concatEnd) }
        return (last.originalStart, last.originalStart + (concatEnd - concatStart))
    }
}
