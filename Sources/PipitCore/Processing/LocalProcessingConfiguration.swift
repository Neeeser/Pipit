import Foundation

/// The on-device speech stack, named in one place.
///
/// These identifiers are pinned rather than resolved at runtime: the accuracy,
/// speed and threshold numbers Pipit ships against were measured on exactly
/// these revisions, so moving to another one is a re-evaluation.
public enum LocalSpeechStack {
    /// Whisper Large-v3-Turbo through WhisperKit. 624 MB, RTFx about 15 on an
    /// M2 Pro, content parity with `whisper-1` on technical vocabulary.
    public static let whisperModel = "openai_whisper-large-v3-v20240930_turbo_632MB"
    public static let whisperPackage = "argmax-oss-swift 1.1.0"
    public static let diarizerPackage = "FluidAudio 0.18.7"
    /// What goes in `DiarizationRun.backend`.
    public static let diarizerBackendIdentifier = "fluidaudio-offline-0.18.7"

    /// LS-EEND through FluidAudio. A benchmark candidate: end-to-end neural
    /// diarization that can mark two speakers at the same instant, which the
    /// offline clusterer structurally cannot. The checkpoint variant completes
    /// the identifier, because the variants behave like different models. Not
    /// constructed anywhere in the application until the comparative run says
    /// it should be.
    public static let lseendBackendIdentifierPrefix = "fluidaudio-lseend-"

    /// Nemotron 3 Diarization through FluidAudio. It marks overlapping
    /// speakers like LS-EEND and tracks up to eight. The preset name completes
    /// the identifier. The application uses the `offline` preset to diarize a
    /// finished meeting's remote speakers; the other presets are benchmark
    /// candidates.
    public static let nemotron3BackendIdentifierPrefix = "fluidaudio-nemotron3-"
    /// Speaker slots the model tracks. A meeting with more people than this
    /// keeps Nemotron's answer, which usually merges some voices, unless the
    /// person types a speaker count, which goes to the offline clusterer.
    public static let nemotron3SpeakerSlots = 8
    /// The checkpoint the published Core ML files were converted from, which
    /// FluidAudio writes beside them. A cache written for another checkpoint
    /// reads as not installed, because the file layout does not change.
    public static let nemotron3WeightsVersion = "ga-2026-09-23"
    public static let whisperBackendIdentifier = "whisperkit-large-v3-turbo"

    public static let approximateWhisperBytes: Int64 = 624 * 1_024 * 1_024
    public static let approximateDiarizerBytes: Int64 = 21 * 1_024 * 1_024
    /// The `offline` preset's Core ML bundle and the silence embedding beside
    /// it: 199,162,403 bytes on the model hub, 189.9 MiB.
    public static let approximateNemotron3Bytes: Int64 = 190 * 1_024 * 1_024

    /// Parakeet TDT v3 through FluidAudio. 25 languages, word timings, over
    /// 100x realtime on Apple Silicon, 9.4% WER on AMI meeting audio against
    /// Whisper Turbo's 13.9% (Open ASR leaderboard, cleaned references,
    /// 2026-08).
    public static let parakeetBackendIdentifier = "fluidaudio-parakeet-tdt-v3"
    public static let approximateParakeetBytes: Int64 = 460 * 1_024 * 1_024

    /// Parakeet Ultra through FluidAudio, `AsrModelVersion.ultra`: a
    /// full-precision post-training of Parakeet TDT v3 with the same
    /// architecture and word timings, and an int8 encoder. A benchmark
    /// comparison engine. It measured no more accurate than v3 through
    /// Pipit's pipeline, so the application keeps v3 and settings never offer
    /// Ultra.
    public static let parakeetUltraBackendIdentifier = "fluidaudio-parakeet-ultra"
    /// Measured on disk after install: 632,314,500 bytes, 603 MiB, of which the
    /// int8 encoder is 568 MiB. Parakeet TDT v3 is 460 MiB.
    public static let approximateParakeetUltraBytes: Int64 = 603 * 1_024 * 1_024

    /// Cohere Transcribe 03-2026 through FluidAudio, the INT8 hybrid build.
    /// The most accurate local model on meeting audio as a raw model (7.0% AMI
    /// WER), around 8x realtime warm, with a one-time ANE compile of several
    /// minutes on first load. Returns text with no timings; the CTC aligner
    /// supplies them.
    ///
    /// End to end that ranking reverses. Through this pipeline, chunked,
    /// aligned and assembled, it measured 36.0% median filler-stripped WER
    /// over 14 AMI cases against Parakeet's 20.2%, and lost every one of the
    /// 14, which is why Parakeet is the default.
    public static let cohereBackendIdentifier = "fluidaudio-cohere-transcribe-03-2026-q8"
    public static let approximateCohereBytes: Int64 = 2_100 * 1_024 * 1_024

    /// Cohere Transcribe 2 Nano and Cohere Transcribe 2, run from FluidVoice's
    /// 8-bit Core ML builds, which keep the model's own word timing heads. The
    /// Nano build runs on the Neural Engine; the 2B build's encoder runs on the
    /// GPU and its decoder on the Neural Engine. Through this pipeline both
    /// scored lower tcpWER than Parakeet on every one of the 30 simulated
    /// calls, and put about 97% of call words under the right person against
    /// Parakeet's 88% (`Benchmarks/results/2026-12-07-cohere-transcribe-2-native`).
    ///
    /// Pipit downloads them from its copies of FluidVoice's repositories,
    /// byte for byte but the model card, so the files it was measured with
    /// stay fixed. `scripts/model-mirrors.json` records the upstream commit
    /// each copy came from. The revisions are pinned: the files at another
    /// revision are a different measurement.
    public static let cohere2NanoRepository = "pipit-ai/cohere-transcribe-2.0-nano-coreml-8bit"
    public static let cohere2NanoRevision = "4a91eb814153320b5b35fc364cf41a549afcfafb"
    public static let cohere2NanoBackendIdentifier = "fluidvoice-cohere-transcribe-2-nano-coreml-8bit"
    /// 532,462,618 bytes on the model hub.
    public static let approximateCohere2NanoBytes: Int64 = 508 * 1_024 * 1_024
    public static let cohere2Repository = "pipit-ai/cohere-transcribe-2.0-coreml-8bit"
    public static let cohere2Revision = "a835adff290e041fcd41d5841a80f88c75d77e6c"
    public static let cohere2BackendIdentifier = "fluidvoice-cohere-transcribe-2-coreml-8bit"
    /// 2,279,677,827 bytes on the model hub.
    public static let approximateCohere2Bytes: Int64 = 2_175 * 1_024 * 1_024

    /// Canary-1B-v2 through FluidAudio, the INT4 build, beta in 0.15.6. A
    /// benchmark candidate: text-only like Cohere, so it takes the chunked
    /// path and the aligner supplies its timings. Not offered in settings
    /// until the comparative run says it should be.
    public static let canaryBackendIdentifier = "fluidaudio-canary-1b-v2-int4"
    public static let approximateCanaryBytes: Int64 = 700 * 1_024 * 1_024

    /// Apple's SpeechAnalyzer, macOS 26 and later. A benchmark candidate with
    /// word timings of its own and no download Pipit manages: the models
    /// are system assets the OS installs and owns.
    public static let appleBackendIdentifier = "apple-speechanalyzer"

    /// Parakeet CTC 0.6B, the forced-alignment model. Recorded as alignment
    /// provenance on every aligned chunk. The 110M variant was measured first
    /// and warped badly where a voice gave it weak posteriors, stacking whole
    /// turns onto single frames; the 0.6B held the same audio to about a
    /// second. Both measurements spelled transcripts with the wrong
    /// tokenizer; the suffix marks chunks aligned with the right one (see
    /// `AlignerTokenizer`).
    public static let alignerIdentifier = "fluidaudio-parakeet-ctc-0.6b-nvidia-tokenizer"
    public static let approximateAlignerBytes: Int64 = 600 * 1_024 * 1_024

    /// Silero VAD v6.2.1 through FluidAudio, the unified 256 ms Core ML build.
    /// Recorded on the speech evidence as what judged the microphone track.
    /// 1.1 MB installed. Measuring a 29-minute meeting, both tracks levelled
    /// and the microphone judged, took under two seconds, so it costs nothing
    /// measurable against a transcription pass.
    public static let voiceActivityIdentifier = "silero-vad-unified-256ms-v6.2.1"
    /// Rounded up from the 1.1 MB the install leaves on disk.
    public static let approximateVoiceActivityBytes: Int64 = 2 * 1_024 * 1_024

    /// Pipit's copies of the FluidAudio repositories it installs by default,
    /// keyed by the upstream repository FluidAudio names.
    ///
    /// FluidAudio fetches these at `main` whatever its own version, so the
    /// upstream owner could change the files a released Pipit installs. The
    /// copies hold the upstream files byte for byte and change only when
    /// Pipit changes them; `scripts/model-mirrors.json` records the upstream
    /// commit each one came from, and a weekly workflow reports upstream
    /// changes for evaluation. Downloads still ask for `main`, because
    /// FluidAudio tags an install with the revision it asked for and loads
    /// offline only from a folder whose tag matches: asking for a copy's
    /// commit would make every existing install read as missing.
    ///
    /// The offline diarizer has a copy too but is not listed here: FluidAudio
    /// pins it to an upstream commit the copy does not carry, so pointing it
    /// at the copy would break the same tag check.
    public static let modelMirrors: [String: String] = [
        "FluidInference/parakeet-tdt-0.6b-v3-coreml": "pipit-ai/parakeet-tdt-0.6b-v3-coreml",
        "FluidInference/parakeet-ctc-0.6b-coreml": "pipit-ai/parakeet-ctc-0.6b-coreml",
        "FluidInference/nemotron-3-diarization-coreml": "pipit-ai/nemotron-3-diarization-coreml",
        "FluidInference/silero-vad-coreml": "pipit-ai/silero-vad-coreml",
    ]

    /// What each unit's files came from, written into its receipt so a
    /// dependency or variant bump reads as a stale install rather than as
    /// strange results.
    public static func revision(for unit: LocalModelUnit) -> String {
        if let identity = modelIdentity(for: unit) { return "\(identity) @ \(diarizerPackage)" }
        return unit == .whisper ? "\(whisperModel) @ \(whisperPackage)" : diarizerPackage
    }

    /// The files a FluidAudio unit loads, for the units whose receipt is
    /// judged by model alone. Nil for a unit whose whole revision counts.
    ///
    /// FluidAudio fetches these repositories at their `main` branch whatever
    /// its own version, and the repositories add fixes under new file names
    /// rather than changing published ones, so a package bump alone leaves the
    /// same files on disk. Comparing the package version too offered a 460 MB
    /// download of files already installed. The diarizer is left out: its
    /// repository is pinned to a commit and an older install needs adopting
    /// before it loads offline.
    public static func modelIdentity(for unit: LocalModelUnit) -> String? {
        switch unit {
        case .parakeet: "parakeet-tdt-0.6b-v3-int8"
        case .parakeetUltra: "parakeet-ultra-int8"
        case .cohere: "cohere-transcribe-03-2026-q8"
        // Short enough that the diagnostics token, which adds the package,
        // stays within its 64 characters.
        case .cohere2Nano: "cohere-2-nano-coreml-8bit-\(cohere2NanoRevision.prefix(12))"
        case .cohere2: "cohere-2-coreml-8bit-\(cohere2Revision.prefix(12))"
        case .canary: "canary-1b-v2-int4"
        case .ctcAligner: "parakeet-ctc-0.6b"
        case .nemotronDiarizer: "nemotron-3-diarization-offline \(nemotron3WeightsVersion)"
        case .voiceActivity: voiceActivityIdentifier
        case .whisper, .diarizer: nil
        }
    }

    /// Whether a receipt's revision names the files this build loads.
    public static func isCurrent(revision receipt: String, for unit: LocalModelUnit) -> Bool {
        guard let identity = modelIdentity(for: unit) else {
            return receipt == revision(for: unit)
        }
        let model = receipt.components(separatedBy: " @ ").first ?? receipt
        return model == identity
    }
}

/// One independently installable set of model files.
///
/// Which units a configuration needs is a pure decision made here; how each is
/// fetched and loaded lives with the implementations.
public enum LocalModelUnit: String, Codable, CaseIterable, Sendable {
    case whisper
    case parakeet
    case parakeetUltra = "parakeet-ultra"
    case cohere
    case cohere2Nano = "cohere-2-nano"
    case cohere2 = "cohere-2"
    case canary
    case ctcAligner = "ctc-aligner"
    case diarizer
    /// Nemotron 3 Diarization, which separates a finished meeting's remote
    /// speakers. The offline clusterer above stays installed beside it: voice
    /// memory embeds with its models, and it diarizes the meetings Nemotron
    /// cannot.
    case nemotronDiarizer = "nemotron-diarizer"
    case voiceActivity = "voice-activity"

    /// The units the given settings actually use.
    ///
    /// The diarizer is always in the set when anything local runs: local
    /// diarization needs it outright, and voice memory embeds with its models
    /// in every configuration. The aligner is required by any chosen
    /// transcription model that returns text without timings.
    public static func required(for settings: AppSettings) -> Set<LocalModelUnit> {
        // Always. Local diarization needs it outright, and voice memory embeds
        // a cloud diarizer's intervals with the same models, so a cloud-only
        // configuration needs it too. Leaving it out of that set made
        // `ensureInstalled` report success for a machine with no models at
        // all, and the embedding extractor then threw from inside a stage
        // instead of the meeting skipping voice memory.
        // The detector is required for the same reason and in the same set.
        // Every backend fabricates filler for a microphone track that is mostly
        // not speech, cloud ones included: 181 of 222 segments over four
        // meetings on the local user's track were words nobody said. Leaving it
        // optional would mean the configuration most exposed to the defect,
        // cloud transcription of a listener's own microphone, is the one
        // shipped without the guard.
        //
        // The previous diarizer's unit stays required even though Nemotron
        // separates speakers: voice profiles, recurring-voice memory and the
        // live speaker labels all embed through `FluidAudioEmbeddingExtractor`,
        // which reads that unit's embedding model, and Nemotron produces no
        // embeddings of its own. It is also the fallback for a typed speaker
        // count and a machine without the Nemotron unit.
        var units: Set<LocalModelUnit> = [.diarizer, .voiceActivity]
        if settings.processing.usesLocalTranscription {
            units.formUnion(settings.processing.localTranscriptionModel.downloadUnits)
        }
        if !settings.processing.usesLocalTranscription,
            AIModelSettings.transcriptionTiming(for: settings.models.transcription) == .text
        {
            units.insert(.ctcAligner)
        }
        return units
    }

    /// What a fresh install fetches: the required units, plus the ones that
    /// improve results but have a fallback.
    ///
    /// Nemotron is not required because a machine that upgraded without it
    /// diarizes with the previous model, and that machine must not download 190 MB
    /// to process a meeting or to read as having no models. Setup installs it,
    /// and launch fetches it on a machine that updated without it.
    public static func recommended(for settings: AppSettings) -> Set<LocalModelUnit> {
        var units = required(for: settings)
        // Only where diarization runs on this Mac: a cloud diarizer never
        // reaches it.
        if settings.processing.usesLocalDiarization { units.insert(.nemotronDiarizer) }
        return units
    }

    public var approximateBytes: Int64 {
        switch self {
        case .whisper: LocalSpeechStack.approximateWhisperBytes
        case .parakeet: LocalSpeechStack.approximateParakeetBytes
        case .parakeetUltra: LocalSpeechStack.approximateParakeetUltraBytes
        case .cohere: LocalSpeechStack.approximateCohereBytes
        case .cohere2Nano: LocalSpeechStack.approximateCohere2NanoBytes
        case .cohere2: LocalSpeechStack.approximateCohere2Bytes
        case .canary: LocalSpeechStack.approximateCanaryBytes
        case .ctcAligner: LocalSpeechStack.approximateAlignerBytes
        case .diarizer: LocalSpeechStack.approximateDiarizerBytes
        case .nemotronDiarizer: LocalSpeechStack.approximateNemotron3Bytes
        case .voiceActivity: LocalSpeechStack.approximateVoiceActivityBytes
        }
    }
}

/// Which engine transcribes when transcription runs on this Mac.
public enum LocalTranscriptionModel: String, Codable, CaseIterable, Sendable {
    /// The strongest raw model on the meeting-audio leaderboard, and behind
    /// Parakeet through this pipeline: 36.0% median filler-stripped WER over
    /// 14 AMI cases against Parakeet's 20.2%. Text only, aligned locally.
    /// Retired from the application; `pipit-eval` still runs it.
    case cohere
    /// Cohere Transcribe 2 Nano: word timings of its own, 14 languages, a
    /// transcript as spoken or without hesitations and repeats.
    case cohere2Nano = "cohere-2-nano"
    /// Cohere Transcribe 2, the 2B model: the same, more accurate, four times
    /// the download.
    case cohere2 = "cohere-2"
    /// Fast, word timings of its own, 25 languages.
    case parakeet
    /// Benchmark candidate: Parakeet TDT v3 post-trained further, with word
    /// timings of its own. Reachable through `pipit-eval bench --engine
    /// parakeet-ultra` alone: it is not in `offered`, so no settings surface
    /// can select it.
    case parakeetUltra = "parakeet-ultra"
    /// The original local engine. Retired from the application;
    /// `pipit-eval` still runs it.
    case whisper
    /// Benchmark candidate, beta in the pinned FluidAudio. Text only, aligned
    /// locally, and reachable through `pipit-eval bench --engine canary`
    /// alone: it is not in `offered`, so no settings surface can select it.
    case canary
    /// Apple's SpeechAnalyzer, macOS 26 and later. Word timings of its own,
    /// system-managed model assets, zero install cost. The fresh-install
    /// default where it exists: 1.3 tcpWER points behind Parakeet on the
    /// deciding run at the same speed, with nothing to download.
    case apple

    /// The engines in the order they are offered, default first.
    ///
    /// The 2026-08-24 deciding run over held-out audio set this list. Apple
    /// leads where it exists because a fresh install transcribes immediately
    /// with nothing to download, and it finished 1.3 tcpWER points behind
    /// Parakeet at the same speed; Parakeet is the only choice with nothing
    /// extra to download before macOS 26. Cohere Transcribe 03-2026 (lost all
    /// 14 clean cases, 178 repeated 8-grams, 4.6 GB) and Whisper (0 case wins
    /// over Parakeet) left the list on the same data and are now `retired`;
    /// the bench still runs them. The two
    /// Cohere Transcribe 2 models follow, the most accurate on the 2026-12-07
    /// runs, for whoever chooses the larger download.
    public static var offered: [LocalTranscriptionModel] {
        // Two gates, both required. The runtime check keeps Apple off
        // machines older than macOS 26; the compiler check keeps it out of a
        // binary built against an SDK without the SpeechAnalyzer API, which
        // would otherwise offer a default it cannot run. Swift 6.2 is the
        // toolchain the macOS 26 SDK first shipped with, which is what makes
        // it the compile-time proxy for "the API exists".
        #if compiler(>=6.2)
            if #available(macOS 26.0, *) { return [.apple, .parakeet, .cohere2Nano, .cohere2] }
        #endif
        return [.parakeet, .cohere2Nano, .cohere2]
    }

    /// Engines the application no longer runs. A saved choice of one decodes
    /// as `preferred` and no list shows it, so nothing downloads it again;
    /// `pipit-eval` still runs them, and their models stay where an earlier
    /// version put them until deleted by hand.
    public static let retired: Set<LocalTranscriptionModel> = [.cohere, .whisper]

    /// What a fresh install gets: the first offered engine on this OS.
    public static var preferred: LocalTranscriptionModel {
        #if compiler(>=6.2)
            if #available(macOS 26.0, *) { return .apple }
        #endif
        return .parakeet
    }

    /// What an engine picker shows: the offered engines, plus whatever this
    /// install already has selected unless it is retired. A stored choice is
    /// otherwise never migrated, so a model that left the offered list keeps
    /// its row on the machines that chose it; hiding it would show a picker
    /// with nothing selected and one
    /// click away from a download nobody asked for.
    public static func pickerRows(selected: LocalTranscriptionModel) -> [LocalTranscriptionModel] {
        offered.contains(selected) || retired.contains(selected) ? offered : offered + [selected]
    }

    /// What the Settings list shows: the offered engines, then any other
    /// engine whose model is still on this Mac, then the selected one. An
    /// installed engine keeps its row after it leaves the offered list, so it
    /// can still be chosen or deleted; a retired one does not.
    public static func settingsRows(
        selected: LocalTranscriptionModel, installed: Set<LocalModelUnit>,
        offered: [LocalTranscriptionModel] = offered
    ) -> [LocalTranscriptionModel] {
        var rows = offered
        for model in allCases where !rows.contains(model) && !retired.contains(model) {
            if model == selected || model.modelUnit.map(installed.contains) == true { rows.append(model) }
        }
        return rows
    }

    /// What this engine downloads beyond the units every configuration has.
    /// Empty for Apple Speech, whose assets the system owns.
    public var downloadUnits: Set<LocalModelUnit> {
        switch self {
        case .apple: []
        case .parakeet: [.parakeet]
        case .parakeetUltra: [.parakeetUltra]
        case .cohere: [.cohere, .ctcAligner]
        case .cohere2Nano: [.cohere2Nano]
        case .cohere2: [.cohere2]
        case .canary: [.canary, .ctcAligner]
        case .whisper: [.whisper]
        }
    }

    /// The unit that is this engine's own model, which Settings downloads,
    /// shows and deletes as the engine. The aligner some engines also need is
    /// shared, so it is never deleted with one of them.
    public var modelUnit: LocalModelUnit? {
        switch self {
        case .apple: nil
        case .parakeet: .parakeet
        case .parakeetUltra: .parakeetUltra
        case .cohere: .cohere
        case .cohere2Nano: .cohere2Nano
        case .cohere2: .cohere2
        case .canary: .canary
        case .whisper: .whisper
        }
    }

    /// What to switch to when `selected` has nothing on disk to run with, or
    /// nil to keep it.
    ///
    /// Settings only lets a person pick an engine that is on this Mac, so a
    /// missing one was deleted, or its download never finished. Apple Speech
    /// needs no download and is the answer wherever it is offered. Before
    /// macOS 26 it is the first offered engine that is installed; with none,
    /// the choice stays and the next meeting downloads it, so a meeting is
    /// never left without a transcript.
    public static func fallback(
        for selected: LocalTranscriptionModel, installed: Set<LocalModelUnit>,
        offered: [LocalTranscriptionModel] = offered
    ) -> LocalTranscriptionModel? {
        guard !selected.downloadUnits.isSubset(of: installed) else { return nil }
        if offered.contains(.apple) { return .apple }
        return offered.first { $0 != selected && $0.downloadUnits.isSubset(of: installed) }
    }

    /// Whether the engine can also write a transcript while the meeting is
    /// still recording. Every engine still writes the post-call transcript;
    /// this only says whether live text is on offer. A new engine starts at
    /// `.none` and moves once its live path is built and measured.
    public var liveTranscription: LiveTranscriptionSupport {
        switch self {
        case .apple: .streaming
        case .parakeet, .cohere2Nano, .cohere2: .phrases
        case .canary, .cohere, .parakeetUltra, .whisper: .none
        }
    }

    public var backendIdentifier: String {
        switch self {
        case .apple: LocalSpeechStack.appleBackendIdentifier
        case .canary: LocalSpeechStack.canaryBackendIdentifier
        case .cohere: LocalSpeechStack.cohereBackendIdentifier
        case .cohere2Nano: LocalSpeechStack.cohere2NanoBackendIdentifier
        case .cohere2: LocalSpeechStack.cohere2BackendIdentifier
        case .parakeet: LocalSpeechStack.parakeetBackendIdentifier
        case .parakeetUltra: LocalSpeechStack.parakeetUltraBackendIdentifier
        case .whisper: LocalSpeechStack.whisperBackendIdentifier
        }
    }
}

/// Which words a transcript keeps, for the engines that can leave some out.
public enum TranscriptWording: String, Codable, CaseIterable, Sendable {
    /// Everything said, hesitations and repeated words included.
    case verbatim
    /// Hesitations, repeated words and false starts left out.
    case clean

    /// Whether the engine can write `.clean` transcripts.
    public static func isOffered(by model: LocalTranscriptionModel) -> Bool {
        model == .cohere2Nano || model == .cohere2
    }
}

/// How an engine can produce text during a meeting.
public enum LiveTranscriptionSupport: String, Sendable, Equatable, Codable {
    /// After the meeting only.
    case none
    /// Each track is cut into phrases at pauses and every phrase is
    /// transcribed as it closes. `LiveSpeechSegmenter` does the cutting.
    case phrases
    /// The engine takes the audio as one continuous stream and revises its
    /// own text as more arrives.
    case streaming
}

/// The forced-alignment settings Pipit depends on.
public enum LocalAlignmentTuning {
    /// Aligned words group into segments at pauses past this, before the
    /// assembler applies its own tuned utterance thresholds.
    public static let segmentPauseSeconds: Double = 1.0
    /// And never longer than this, so duplicate detection over chunk overlaps
    /// keeps something to compare.
    public static let segmentMaximumSeconds: Double = 30
    /// A cloud text-only backend is chunked to this length so every chunk's
    /// Viterbi trellis stays small; the planner still moves boundaries to
    /// silence.
    public static let chunkSeconds: Double = 300
}

/// The local Cohere engine's chunking.
public enum LocalCohereTuning {
    /// One model window per chunk, so the library's own overlap stitching
    /// never runs. Its LCS merge dropped a five-second span at the 35-second
    /// window boundary on the 38.5-second fixture; Pipit's energy-guided
    /// chunk boundaries and the assembler's overlap dedup do the same job and
    /// are the machinery the cloud path has always used. Matches
    /// `CohereAsrConfig.maxAudioSeconds`.
    public static let chunkSeconds: Double = 35
}

/// The local Canary engine's chunking.
public enum LocalCanaryTuning {
    /// One fixed model window per chunk. Canary's CoreML pipeline runs a 15 s
    /// window and stitches longer audio with a 3 s overlap of its own; the
    /// Cohere lesson applies unchanged, so Pipit cuts at the window and
    /// keeps the library's stitching out of the path. Matches
    /// `CanaryConfig`'s window length.
    public static let chunkSeconds: Double = 15
}

/// The offline diarizer settings Pipit overrides, and why.
///
/// Held here, in the module that imports nothing, so the values are assertable
/// in a test without loading a CoreML model, and so the one tuned number is not
/// a literal buried in a call site.
public enum LocalDiarizationTuning {
    /// VBx acoustic scaling. The library ships 0.07, which under-counts badly
    /// once a meeting passes eight speakers: over 32 recordings of 2 to 21
    /// speakers it found 8 where there were 17, left 35.4% of reference
    /// speakers without a cluster, and put 92.8% of words on the right speaker.
    /// At 0.20 the same corpus gives DER 6.22% to 4.06%, JER 51.3% to 30.7%,
    /// mean speaker-count error at ten or more speakers 6.25 to 1.38, word
    /// attribution 95.5%, and 11.9% of speakers lost.
    ///
    /// Tuned on VoxConverse, which is broadcast panels rather than conference
    /// calls, so it is a measured default and not a solved constant.
    public static let warmStartFa: Double = 0.20

    /// The library default, kept so the A/B comparison in the evaluation tool
    /// names the same number the probe did.
    public static let libraryDefaultWarmStartFa: Double = 0.07

    /// Never set automatically. The tuned configuration beats even the exact
    /// true speaker count on word attribution (95.5% against 94.4%), on merges
    /// a user has to perform (0.8 against 2.2 per recording) and on speakers
    /// recovered. A participant list, a calendar attendee count and a human
    /// guess are all worse than not asking, and the first two are usually wrong
    /// in the expensive direction, because an invited-but-silent attendee
    /// inflates the count and under-counting cannot be undone with a merge.
    public static let automaticSpeakerCount: Int? = nil
}

/// Whisper decode options Pipit depends on.
public enum LocalTranscriptionTuning {
    /// The default is false, which leaks `<|startoftranscript|><|en|>` into the
    /// transcript text.
    public static let skipSpecialTokens = true
    /// Word timings are what speaker attribution consumes.
    public static let wordTimestamps = true
    /// Prompt conditioning improves punctuation and destroys word timings: 198
    /// distinct word starts became 153, with 43 words reporting zero duration
    /// and 16 collapsed onto one timestamp. Punctuation is a rendering problem;
    /// timings are not recoverable.
    public static let usesPromptConditioning = false
    /// VAD chunking was 15% faster over 65 minutes and dropped 231 of 9278
    /// words, and introduced a segment whose start went backwards. WhisperKit's
    /// own long-file handling held timestamps monotonic over the same file.
    public static let usesVADChunking = false
}
