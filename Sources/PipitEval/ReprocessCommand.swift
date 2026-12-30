import Foundation
import PipitCore
import PipitIntegrations
import PipitLocalAI
import PipitServices
import PipitSpeakers

/// Runs the processing pipeline again over one meeting folder, from the audio
/// up, with the local engines and no cloud calls.
///
/// The developer tool for the third half of what `echo` measures: `echo` says
/// what the canceller would do to a recording, this runs the whole pipeline
/// over it, cleaning included, and writes the result back. Every derived file
/// is backed up and then removed first. The recording and the manifest are
/// never touched.
///
/// No profile is written. Known voices are recognised so the transcript comes
/// back with names, and nothing is enrolled, remembered or learned from a run
/// of this tool.
///
/// The occurrence rows are written, which is not the same thing and used to be
/// described as if it were. Every run records one row per cluster in
/// `speaker_occurrence`, keyed on the meeting identifier, because that is how
/// the pipeline stores what it heard. A copy of a meeting keeps the original's
/// identifier, so reprocessing a copy of a meeting that is still in the archive
/// overwrites the real one's rows. `--support` is what keeps a run off the
/// store the app is using, and the store a run opened is printed before it
/// starts so there is no guessing which one it was.
enum ReprocessCommand {
    /// Why a run cannot go ahead, or nil where it can.
    ///
    /// A mode other than `current` rewrites the meeting's transcript and
    /// speaker names with attribution the app does not use, so it must not run
    /// over the meetings the app itself reads. The backup it takes is not a
    /// way back that the app knows about.
    static func refusal(
        attribution: SensorAttributionMode, archive: URL, appArchive: URL
    ) -> String? {
        guard attribution != .current else { return nil }
        func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
        guard resolved(archive) == resolved(appArchive) else { return nil }
        return "--attribution \(attribution.rawValue) would rewrite a meeting in the app's own archive at "
            + "\(archive.path); reprocess a copy kept in another folder"
    }

    static func makeScratch(applicationSupport: URL) -> ProcessingScratch {
        // Copies keep the meeting ID. Sharing the app's cache lets one
        // replay reuse or delete another run's decoded audio.
        let root = applicationSupport.appendingPathComponent("reprocess", isDirectory: true)
        return ProcessingScratch(root: root.appendingPathComponent(UUID().uuidString, isDirectory: true))
    }

    static func resultStore(id: String, repository: MeetingRepository) -> MeetingStore? {
        // Finishing a meeting can rename its folder. Only the ID stays fixed.
        repository.findMeeting(id: id, includingMerged: true)?.store
    }

    static func run(
        meeting: URL, applicationSupport: URL, backups: URL, recognize: Bool,
        attribution: SensorAttributionMode = .current, engine: LocalTranscriptionModel? = nil
    ) async -> Int32 {
        let store = MeetingStore(layout: MeetingLayout(root: meeting))
        let original: MeetingMetadata
        do {
            original = try store.readMetadata()
        } catch {
            note("cannot read \(meeting.path): \(error)")
            return 1
        }
        let root = MeetingArchiveRoot.resolve(for: meeting)
        if let message = refusal(
            attribution: attribution, archive: root, appArchive: MeetingArchiveLayout.defaultRoot)
        {
            note(message)
            return 1
        }
        let repository = MeetingRepository(root: root)
        guard repository.findMeeting(id: original.id, includingMerged: true) != nil else {
            note("\(original.id) is not in the archive at \(root.path)")
            return 1
        }

        let backup = Reprocessing.backupDirectory(under: backups, meetingID: original.id, at: Date())
        do {
            try Reprocessing.backUp(store: store, to: backup)
            try Reprocessing.reset(store: store)
        } catch {
            note("cannot reset \(meeting.path): \(error)")
            return 1
        }

        let before = summary(store: store, backup: backup)
        // Printed before anything runs, because the answer decides whether this
        // run is safe to make. A copy of a meeting carries the original's
        // identifier, so a run pointed at the app's own store rewrites the real
        // meeting's rows in it.
        note("voice store    \(SpeakerStore.defaultURL(applicationSupport: applicationSupport).path)")
        let manager = LocalModelManager(applicationSupport: applicationSupport)
        var configuration = SettingsStore(directory: applicationSupport).load()
        configuration.enrichment = EnrichmentSettings(
            generateTitle: false, generateDescription: false, generateNotes: false,
            generateSummary: false, suggestSpeakers: false
        )
        configuration.processing.transcription = .local
        if let engine { configuration.processing.localTranscriptionModel = engine }
        note("engine         \(configuration.processing.localTranscriptionModel.rawValue)")
        configuration.processing.diarization = .local
        configuration.processing.speakers = SpeakerRecognitionSettings(
            recognizeKnownVoices: recognize, rememberRecurringVoices: false,
            learnMyVoice: false, learnFromCorrections: false
        )

        var recognition: SpeakerRecognitionService?
        if recognize {
            do {
                let speakers = try SpeakerStore(
                    url: SpeakerStore.defaultURL(applicationSupport: applicationSupport)
                )
                recognition = SpeakerRecognitionService(store: speakers)
            } catch {
                note("voice memory unavailable: \(error)")
                return 1
            }
        }
        let cloud = OpenAIClient(keyProvider: EnvironmentAPIKeyStore())
        let settings = configuration
        let backends = ProcessingBackends(
            transcription: { settings, model in
                ProcessingBackends.transcriptionBackend(
                    settings: settings, model: model,
                    local: { choice in
                        switch choice {
                        case .cohere: CohereTranscriptionBackend(models: manager)
                        case .cohere2Nano, .cohere2:
                            CohereTranscribe2TranscriptionBackend(
                                models: manager, model: choice, wording: settings.processing.localTranscriptWording)
                        case .canary: CanaryTranscriptionBackend(models: manager)
                        case .apple: AppleSpeechTranscriptionBackend()
                        case .parakeet: ParakeetTranscriptionBackend(models: manager)
                        case .parakeetUltra: ParakeetUltraTranscriptionBackend(models: manager)
                        case .whisper: WhisperTranscriptionBackend(models: manager)
                        }
                    },
                    cloud: { OpenAITranscriptionBackend(backend: cloud, model: $0) }
                )
            },
            diarization: { settings, model in
                ProcessingBackends.diarizationBackend(
                    settings: settings, model: model,
                    local: { LocalDiarizationBackend(models: manager) },
                    cloud: { OpenAIDiarizationBackend(backend: cloud, model: $0) }
                )
            },
            embeddings: FluidAudioEmbeddingExtractor(models: manager),
            speakers: recognition,
            prepareLocalModels: {
                _ = try await manager.install(units: LocalModelUnit.recommended(for: settings))
            },
            requireLocalModels: { try await manager.ensureInstalled(units: [.diarizer]) },
            voiceActivity: FluidAudioVoiceActivityBackend(models: manager),
            prepareVoiceActivity: { _ = try await manager.install(units: [.voiceActivity]) },
            aligner: CtcTranscriptAligner(models: manager),
            prepareAligner: { _ = try await manager.install(units: [.ctcAligner]) },
            prepareDiarizer: { _ = try await manager.install(units: [.diarizer]) }
        )
        let scratch = makeScratch(applicationSupport: applicationSupport)
        defer { try? FileManager.default.removeItem(at: scratch.root) }
        let pipeline = ProcessingPipeline(
            repository: repository, backend: cloud, backends: backends,
            scratch: scratch,
            settingsProvider: { settings },
            sensorMode: attribution
        )

        let started = Date()
        await pipeline.process(meetingID: original.id)
        let elapsed = Date().timeIntervalSince(started)
        guard let result = resultStore(id: original.id, repository: repository) else {
            note("Cannot find the meeting after processing.")
            return 1
        }
        let after = summary(store: result, backup: nil)

        print("meeting         \(original.id)")
        print("source          \(original.source.rawValue)")
        print("backup          \(backup.path)")
        print("processing      \(String(format: "%.1f", elapsed))s, ended \(after.state)")
        if let failure = after.failure { print("failure         \(failure)") }
        print("cleaning        \(after.cleaning)")
        print("")
        print("                      before      after")
        print("mic words       \(pad("\(before.micWords)", 12))\(after.micWords)")
        print("remote words    \(pad("\(before.remoteWords)", 12))\(after.remoteWords)")
        print("utterances      \(pad("\(before.utterances)", 12))\(after.utterances)")
        print("named speakers  \(pad("\(before.named)", 12))\(after.named)")
        if !recognize {
            print("voice memory    off, so no speaker is named from a voice profile (pass --recognize)")
        }
        print("attribution     \(attribution.rawValue)")
        print("")
        for name in after.names { print("  \(name)") }
        return after.state == "complete" ? 0 : 1
    }

    private struct Summary {
        var state = "unknown"
        var failure: String?
        var cleaning = "none"
        var micWords = 0
        var remoteWords = 0
        var utterances = 0
        var named = 0
        var names: [String] = []
    }

    /// Counts from the meeting folder, or from the backup taken before the
    /// reset for the "before" column.
    private static func summary(store: MeetingStore, backup: URL?) -> Summary {
        var result = Summary()
        let layout = backup.map { MeetingLayout(root: $0) } ?? store.layout
        let source = MeetingStore(layout: layout)
        if let metadata = try? source.readMetadata() {
            result.state = metadata.processing.state.rawValue
            result.failure = metadata.processing.lastFailure?.message
            result.cleaning = metadata.cleaningOutcome?.rawValue ?? "none"
            if let cleaned = metadata.cleanedMic {
                result.cleaning += String(
                    format: " (%.1f dB over %d windows)",
                    cleaned.echoRemovedMedianDB, cleaned.remoteActiveWindows
                )
            }
        }
        if let transcript = try? source.readCanonicalTranscript() {
            result.utterances = transcript.utterances.count
            for utterance in transcript.utterances {
                let words = utterance.text.split(separator: " ").count
                if utterance.track == .mic { result.micWords += words } else { result.remoteWords += words }
            }
        }
        if let speakers = try? source.readSpeakerMap() {
            let named = Set(speakers.entries.values.map(\.displayName).filter { !$0.isEmpty })
            result.named = named.count
            result.names = named.sorted()
        }
        return result
    }

    private static func pad(_ value: String, _ width: Int) -> String {
        value.count >= width ? value + " " : value + String(repeating: " ", count: width - value.count)
    }

    private static func note(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}
