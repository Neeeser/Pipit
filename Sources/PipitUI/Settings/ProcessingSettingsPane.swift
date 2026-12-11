import PipitCore
import PipitLocalAI
import PipitServices
import SwiftUI

/// Where transcription runs, which model it uses, and what Pipit learns about
/// speakers.
///
/// An on-device model is a choice once it is on this Mac and a download until
/// then, on the same row. The models every configuration needs download on
/// their own and have no controls here.
struct ProcessingSettingsPane: View {
    let model: SettingsModel
    private var runtime: PipitRuntime { model.runtime }

    var body: some View {
        Form {
            Section("Transcription") {
                backendPicker
                switch runtime.settings.processing.transcription {
                case .local:
                    ForEach(
                        LocalTranscriptionModel.settingsRows(
                            selected: runtime.settings.processing.localTranscriptionModel,
                            installed: Set(
                                LocalModelUnit.allCases.filter { runtime.localModelState.present.bytes(for: $0) != nil }
                            )),
                        id: \.rawValue
                    ) { engine in
                        localRow(engine)
                    }
                    if TranscriptWording.isOffered(by: runtime.settings.processing.localTranscriptionModel) {
                        wordingPicker
                    }
                case .openAI:
                    cloudTranscriptionRows
                }
            }
            Section("Speakers") {
                speakerToggle("Recognize known voices", keyPath: \.recognizeKnownVoices)
                speakerToggle("Remember unnamed voices", keyPath: \.rememberRecurringVoices)
                speakerToggle("Learn my voice", keyPath: \.learnMyVoice)
                speakerToggle("Learn from corrections", keyPath: \.learnFromCorrections)
            }
        }
        .formStyle(.grouped)
        .task { await runtime.refreshLocalModelState() }
    }

    private var backendPicker: some View {
        Picker(
            "Runs on",
            selection: Binding(
                get: { runtime.settings.processing.transcription },
                set: { newValue in
                    var settings = runtime.settings
                    settings.processing.transcription = newValue
                    runtime.update(settings: settings)
                    // Back on this Mac, a model deleted meanwhile is not
                    // fetched again: the choice falls back first, so what
                    // downloads is only what every configuration needs.
                    runtime.fallBackFromMissingTranscriptionModel()
                    Task { await runtime.installLocalModels() }
                }
            )
        ) {
            ForEach(ProcessingBackendChoice.allCases, id: \.self) { choice in
                Text(choice.displayName).tag(choice)
            }
        }
        .pickerStyle(.segmented)
    }

    private var wordingPicker: some View {
        let wording = runtime.settings.processing.localTranscriptWording
        return VStack(alignment: .leading, spacing: 8) {
            Picker(
                "Transcript",
                selection: Binding(
                    get: { wording },
                    set: { newValue in
                        var settings = runtime.settings
                        settings.processing.localTranscriptWording = newValue
                        withAnimation(.easeInOut(duration: 0.35)) { runtime.update(settings: settings) }
                    }
                )
            ) {
                Text("Word for word").tag(TranscriptWording.verbatim)
                Text("Cleaned up").tag(TranscriptWording.clean)
            }
            .pickerStyle(.segmented)
            // One sentence in the chosen style. The two cross-fade, so the
            // words that drop out are what the eye catches.
            ZStack(alignment: .topLeading) {
                Text(Self.wordingExample(wording))
                    .id(wording)
                    .transition(.opacity)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityLabel("Example: \(Self.wordingExample(wording))")
        }
    }

    nonisolated static func wordingExample(_ wording: TranscriptWording) -> String {
        switch wording {
        case .verbatim: "“So, um, I think we, we should ship it on, uh, Friday.”"
        case .clean: "“So I think we should ship it on Friday.”"
        }
    }

    /// The OpenAI models, then a row for one typed by hand.
    @ViewBuilder private var cloudTranscriptionRows: some View {
        let current = runtime.settings.models.transcription
        let isPreset = AIModelSettings.transcriptionChoices.contains(current)
        ForEach(AIModelSettings.transcriptionChoices, id: \.self) { choice in
            ChoiceRow(
                title: choice, caption: Self.cloudCaption(choice), isSelected: current == choice,
                availability: .ready(detail: cloudDownload(choice)), select: { chooseCloudModel(choice) })
        }
        ChoiceRow(
            title: "Custom", isSelected: !isPreset, availability: .ready(),
            select: { if isPreset { chooseCloudModel("") } })
        if !isPreset {
            TextField(
                "Model identifier",
                text: Binding(
                    get: { runtime.settings.models.transcription },
                    set: { newValue in
                        var settings = runtime.settings
                        settings.models.transcription = newValue
                        runtime.update(settings: settings)
                    }
                )
            )
        }
        if AIModelSettings.transcriptionTiming(for: current) == .text, isPreset {
            TextField(
                "Vocabulary hints, comma separated",
                text: Binding(
                    get: { runtime.settings.models.vocabularyHints },
                    set: { newValue in
                        var settings = runtime.settings
                        settings.models.vocabularyHints = newValue
                        runtime.update(settings: settings)
                    }
                )
            )
        }
    }

    private func chooseCloudModel(_ identifier: String) {
        var settings = runtime.settings
        settings.models.transcription = identifier
        runtime.update(settings: settings)
        // gpt-transcribe returns no timings; the aligner that supplies them
        // is a local download.
        Task { await runtime.installLocalModels() }
    }

    private static func cloudCaption(_ identifier: String) -> String? {
        switch identifier {
        case "gpt-4o-transcribe-diarize": "Includes speakers"
        case "gpt-transcribe": "Takes vocabulary hints"
        default: nil
        }
    }

    /// What choosing a cloud model downloads to this Mac, if anything: a model
    /// that returns text alone needs the timing aligner.
    private func cloudDownload(_ identifier: String) -> String? {
        guard AIModelSettings.transcriptionTiming(for: identifier) == .text,
            runtime.localModelState.present.bytes(for: .ctcAligner) == nil
        else { return nil }
        return "Downloads \(Self.megabytes(LocalModelUnit.ctcAligner.approximateBytes))"
    }

    /// The share of an install's progress that is the download; see
    /// `LocalModelManager.installUnit`.
    private static let downloadShare = 0.9

    /// An on-device engine for the saved transcript.
    private func localRow(_ engine: LocalTranscriptionModel) -> ChoiceRow {
        ChoiceRow(
            title: engine.title, caption: engine.summary,
            isSelected: runtime.settings.processing.localTranscriptionModel == engine,
            availability: Self.availability(of: engine, for: .savedTranscript, in: runtime),
            problem: runtime.transcriptionDownloadFailed == engine ? "Download failed" : nil,
            select: { runtime.applyLocalTranscriptionModel(engine) })
    }

    /// An on-device engine's row state, the same in the saved transcript's
    /// list and the live text's: a choice once its model is on this Mac, a
    /// download until then, and the download's progress while it runs. A
    /// download makes the engine the choice of the list it started from.
    static func availability(
        of engine: LocalTranscriptionModel, for use: PipitRuntime.TranscriptionModelUse, in runtime: PipitRuntime
    ) -> ChoiceRow.Availability {
        let present = runtime.localModelState.present
        let missing = engine.downloadUnits.filter { present.bytes(for: $0) == nil }
        if runtime.transcriptionDownload == engine {
            let fraction: Double =
                if case .downloading(let fraction, _, _) = runtime.localModelState { fraction } else { 0 }
            let total = missing.reduce(Int64(0)) { $0 + $1.approximateBytes }
            // The last tenth of an install is the first load, which compiles
            // the model for this Mac and moves no bytes.
            let downloaded = min(fraction / downloadShare, 1)
            return .downloading(
                fraction: fraction >= downloadShare ? nil : fraction,
                progress: fraction >= downloadShare
                    ? "Installing"
                    : "\(megabytes(Int64(Double(total) * downloaded))) of \(megabytes(total))",
                cancel: { Task { await runtime.cancelTranscriptionDownload() } })
        }
        guard missing.isEmpty else {
            return .needsDownload(
                size: megabytes(missing.reduce(Int64(0)) { $0 + $1.approximateBytes }),
                // One download at a time: the bar and its byte count belong
                // to one row.
                isEnabled: runtime.transcriptionDownload == nil && !runtime.localModelState.isBusy,
                start: { Task { await runtime.downloadTranscriptionModel(engine, for: use) } })
        }
        guard !engine.downloadUnits.isEmpty else { return .ready() }
        let bytes = engine.downloadUnits.reduce(Int64(0)) { $0 + (present.bytes(for: $1) ?? 0) }
        // Deleting an engine in use needs something to fall back to; without
        // one (before macOS 26, nothing else installed) the next meeting
        // would only download it again.
        let others = Set(present.units).subtracting(engine.modelUnit.map { [$0] } ?? [])
        let savedCanMove =
            runtime.settings.processing.localTranscriptionModel != engine
            || LocalTranscriptionModel.fallback(for: engine, installed: others) != nil
        let liveCanMove =
            runtime.settings.live.engine != engine
            || LocalTranscriptionModel.fallback(
                for: engine, installed: others, offered: LiveTranscriptSettings.engines) != nil
        return .ready(
            detail: megabytes(bytes),
            delete: savedCanMove && liveCanMove ? { Task { await runtime.deleteTranscriptionModel(engine) } } : nil)
    }

    static func unitName(_ unit: LocalModelUnit) -> String {
        switch unit {
        case .whisper: "Whisper Large-v3-Turbo"
        case .parakeet: "Parakeet TDT v3"
        case .parakeetUltra: "Parakeet Ultra"
        case .cohere: "Cohere Transcribe"
        case .cohere2Nano: "Cohere Transcribe 2 Nano"
        case .cohere2: "Cohere Transcribe 2"
        case .canary: "Canary 1B v2"
        case .ctcAligner: "Timing aligner"
        case .diarizer: "Speaker models"
        case .nemotronDiarizer: "Nemotron 3 Diarization"
        case .voiceActivity: "Voice detector"
        }
    }

    static func megabytes(_ bytes: Int64) -> String {
        bytes >= 1_024 * 1_024 * 1_024
            ? String(format: "%.1f GB", Double(bytes) / (1_024 * 1_024 * 1_024))
            : "\(max(1, bytes / 1_048_576)) MB"
    }

    private func speakerToggle(
        _ title: String, keyPath: WritableKeyPath<SpeakerRecognitionSettings, Bool>
    ) -> some View {
        Toggle(
            title,
            isOn: Binding(
                get: { runtime.settings.processing.speakers[keyPath: keyPath] },
                set: { newValue in
                    var settings = runtime.settings
                    settings.processing.speakers[keyPath: keyPath] = newValue
                    runtime.update(settings: settings)
                }
            ))
    }
}
