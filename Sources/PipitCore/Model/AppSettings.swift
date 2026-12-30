import Foundation

/// Model identifiers, held as configuration rather than scattered through the
/// code so a newer model is a settings change, not a rewrite.
public struct AIModelSettings: Codable, Sendable, Equatable {
    /// The cloud transcription model. One that returns text with no timings
    /// gets them from the local alignment stage.
    public var transcription: String
    /// Speaker-attributed transcription for the remote track.
    public var diarization: String
    /// Names and jargon the transcription should expect, comma or newline
    /// separated. Sent as keyword hints to models that take them, and only to
    /// them. Empty means nothing extra is sent anywhere. Only the text-only
    /// `gpt-transcribe` takes them, which the app no longer runs, so Settings
    /// has no field for them and the app sends none.
    public var vocabularyHints: String
    /// Who writes speaker suggestions, titles, summaries and notes.
    public var metadataProvider: LanguageModelProvider
    /// The model and context window picked for each provider, by raw value.
    /// Kept for all of them so switching provider and back finds the last choice.
    public var metadataSelections: [String: LanguageModelChoice]
    /// The address typed for the custom endpoint.
    public var customEndpoint: String

    public static let defaultMetadataModel = "gpt-6-luna"

    public init(
        transcription: String = "gpt-4o-transcribe-diarize",
        diarization: String = "gpt-4o-transcribe-diarize",
        metadata: String = AIModelSettings.defaultMetadataModel,
        vocabularyHints: String = "",
        metadataProvider: LanguageModelProvider = .openAI,
        customEndpoint: String = ""
    ) {
        self.transcription = transcription
        self.diarization = diarization
        self.vocabularyHints = vocabularyHints
        self.metadataProvider = metadataProvider
        self.metadataSelections = [:]
        self.customEndpoint = customEndpoint
        self.metadata = metadata
    }

    /// The model the selected provider uses for speaker suggestions, titles,
    /// summaries and notes. Empty means none is chosen yet, and those stages
    /// wait for one.
    public var metadata: String {
        get { metadataModel(for: metadataProvider) }
        set { setMetadataModel(newValue, for: metadataProvider) }
    }

    /// The model chosen for one provider, whichever provider is selected. A
    /// control that is about OpenAI, such as the setup wizard's, reads and
    /// writes this rather than `metadata`, so it never touches the choice made
    /// for another provider.
    public func metadataModel(for provider: LanguageModelProvider) -> String {
        metadataSelections[provider.rawValue]?.model ?? provider.defaultModel
    }

    public mutating func setMetadataModel(_ model: String, for provider: LanguageModelProvider) {
        var choice = metadataSelections[provider.rawValue] ?? LanguageModelChoice()
        choice.model = model
        metadataSelections[provider.rawValue] = choice
    }

    /// The context window the selected provider's requests are sized to.
    public var metadataContextTokens: Int {
        get {
            metadataSelections[metadataProvider.rawValue]?.contextTokens
                ?? metadataProvider.defaultContextTokens
        }
        set {
            var choice = metadataSelections[metadataProvider.rawValue] ?? LanguageModelChoice()
            choice.contextTokens = newValue
            metadataSelections[metadataProvider.rawValue] = choice
        }
    }

    /// The cloud transcription models Settings offers, default first.
    ///
    /// whisper-1 left the list after the 2026-08-24 deciding run: zero case
    /// wins against the free local default, and the word timings that were
    /// its reason to exist come from the local aligner now. It still parses,
    /// times and runs for anyone who types it under Custom. gpt-transcribe
    /// left the list too: it returned empty output on the five hardest bench
    /// meetings, and its text-only output made a 2 GB local aligner part of
    /// the app. A stored choice of it decodes as the default, including one
    /// typed under Custom, since a settings file cannot tell the two apart.
    public static let transcriptionChoices = ["gpt-4o-transcribe-diarize"]

    /// The cloud transcription model the app no longer runs.
    static let retiredTranscription = "gpt-transcribe"
    public static let diarizationChoices = ["gpt-4o-transcribe-diarize"]
    public static let metadataChoices = ["gpt-6-luna", "gpt-5.6-luna", "gpt-5.1", "gpt-5.1-mini", "gpt-4.1"]

    /// What timing structure each cloud transcription model returns.
    ///
    /// `whisper-1` is the only OpenAI model with word timings; the diarize
    /// model returns speaker segments; `gpt-transcribe`, which only
    /// `pipit-eval` runs now, returns text alone. An
    /// unknown identifier is requested as `verbose_json`, which yields
    /// segments when the model honours it at all.
    public static func transcriptionTiming(for model: String) -> TranscriptTiming {
        switch model {
        case "gpt-transcribe": return .text
        case "whisper-1": return .words
        default: return .segments
        }
    }

    /// `vocabularyHints` as the list the request field wants.
    public var keywordList: [String] {
        vocabularyHints
            .split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private enum CodingKeys: String, CodingKey {
        case transcription, diarization, metadata, vocabularyHints
        case metadataProvider, metadataSelections, customEndpoint
    }

    /// One missing key must not reset the others.
    ///
    /// The synthesized decoder throws on an absent field, and the enclosing
    /// `AppSettings` decoder falls back to the whole default struct when this
    /// one throws, so adding a field here would silently discard every model
    /// identifier the user had chosen.
    ///
    /// `metadata` is still written, as the selected provider's model, so a file
    /// read by an older build names the model that was in use. Read back, it is
    /// the choice for the selected provider when `metadataSelections` has none.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AIModelSettings()
        let storedTranscription =
            try container.decodeIfPresent(String.self, forKey: .transcription) ?? defaults.transcription
        transcription =
            storedTranscription == Self.retiredTranscription ? defaults.transcription : storedTranscription
        diarization =
            try container.decodeIfPresent(String.self, forKey: .diarization) ?? defaults.diarization
        vocabularyHints =
            try container.decodeIfPresent(String.self, forKey: .vocabularyHints)
            ?? defaults.vocabularyHints
        // A provider a newer build wrote and this one does not know reads as
        // the default, rather than failing the whole struct.
        metadataProvider =
            (try? container.decodeIfPresent(LanguageModelProvider.self, forKey: .metadataProvider))
            ?? defaults.metadataProvider
        customEndpoint =
            try container.decodeIfPresent(String.self, forKey: .customEndpoint) ?? defaults.customEndpoint
        metadataSelections =
            (try? container.decodeIfPresent([String: LanguageModelChoice].self, forKey: .metadataSelections))
            ?? [:]
        if metadataSelections[metadataProvider.rawValue] == nil,
            let legacy = try container.decodeIfPresent(String.self, forKey: .metadata)
        {
            metadata = legacy
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(transcription, forKey: .transcription)
        try container.encode(diarization, forKey: .diarization)
        try container.encode(metadata, forKey: .metadata)
        try container.encode(vocabularyHints, forKey: .vocabularyHints)
        try container.encode(metadataProvider, forKey: .metadataProvider)
        try container.encode(metadataSelections, forKey: .metadataSelections)
        try container.encode(customEndpoint, forKey: .customEndpoint)
    }

    /// Whether the responses endpoint accepts a `reasoning` parameter for this
    /// model. GPT-4-generation models reject the field with a 400.
    public static func acceptsReasoningEffort(_ model: String) -> Bool {
        if model.hasPrefix("gpt-5") || model.hasPrefix("gpt-6") { return true }
        // The o-series: o1, o3, o4-mini and their dated variants.
        return model.range(of: "^o[0-9]", options: .regularExpression) != nil
    }
}

/// Which AI enrichment runs. Recording and the transcript stay useful with every
/// one of these switched off.
public struct EnrichmentSettings: Codable, Sendable, Equatable {
    public var generateTitle: Bool
    public var generateDescription: Bool
    public var generateNotes: Bool
    public var generateSummary: Bool
    public var suggestSpeakers: Bool
    /// Whether a finished meeting is offered a folder at all, and how far the
    /// offer may reach. Recurrence costs nothing and reads no transcript; the
    /// model rung rides the request this stage already makes.
    public var suggestFolders: Bool
    public var folderReach: SuggestionReach
    /// Whether a folder with its own switch on may file a matching meeting
    /// without offering it first. Off here turns every folder's switch off at
    /// once, without editing any of them.
    public var filesMatchingMeetings: Bool
    /// Whether being filed by hand offers to make a rule out of the meetings
    /// that look like this one.
    public var noticesRecurringMeetings: Bool

    public init(
        generateTitle: Bool = true,
        generateDescription: Bool = true,
        generateNotes: Bool = true,
        generateSummary: Bool = true,
        suggestSpeakers: Bool = true,
        suggestFolders: Bool = true,
        folderReach: SuggestionReach = .clearTopics,
        filesMatchingMeetings: Bool = true,
        noticesRecurringMeetings: Bool = true
    ) {
        self.generateTitle = generateTitle
        self.generateDescription = generateDescription
        self.generateNotes = generateNotes
        self.generateSummary = generateSummary
        self.suggestSpeakers = suggestSpeakers
        self.suggestFolders = suggestFolders
        self.folderReach = folderReach
        self.filesMatchingMeetings = filesMatchingMeetings
        self.noticesRecurringMeetings = noticesRecurringMeetings
    }

    /// The reach in force, which is nothing at all when folder suggestions are
    /// switched off outright.
    public var effectiveFolderReach: SuggestionReach {
        suggestFolders ? folderReach : .recurringOnly
    }

    public var wantsAnything: Bool {
        generateTitle || generateDescription || generateNotes || generateSummary
    }

    /// As above: one absent switch must not reset the rest.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = EnrichmentSettings()
        generateTitle =
            try container.decodeIfPresent(Bool.self, forKey: .generateTitle) ?? defaults.generateTitle
        generateDescription =
            try container.decodeIfPresent(Bool.self, forKey: .generateDescription)
            ?? defaults.generateDescription
        generateNotes =
            try container.decodeIfPresent(Bool.self, forKey: .generateNotes) ?? defaults.generateNotes
        generateSummary =
            try container.decodeIfPresent(Bool.self, forKey: .generateSummary)
            ?? defaults.generateSummary
        suggestSpeakers =
            try container.decodeIfPresent(Bool.self, forKey: .suggestSpeakers) ?? defaults.suggestSpeakers
        suggestFolders =
            try container.decodeIfPresent(Bool.self, forKey: .suggestFolders) ?? defaults.suggestFolders
        folderReach =
            try container.decodeIfPresent(SuggestionReach.self, forKey: .folderReach)
            ?? defaults.folderReach
        filesMatchingMeetings =
            try container.decodeIfPresent(Bool.self, forKey: .filesMatchingMeetings)
            ?? defaults.filesMatchingMeetings
        noticesRecurringMeetings =
            try container.decodeIfPresent(Bool.self, forKey: .noticesRecurringMeetings)
            ?? defaults.noticesRecurringMeetings
    }
}

/// Which backend runs one processing stage.
///
/// Transcription and diarization choose independently, and neither is tied to
/// enrichment. A user can run words locally and speakers in the cloud, or the
/// reverse, and speaker memory stays local either way.
public enum ProcessingBackendChoice: String, Codable, Sendable, CaseIterable {
    case local
    case openAI = "openai"

    /// The name Settings gives the place a stage runs.
    public var displayName: String {
        switch self {
        case .local: "This Mac"
        case .openAI: "OpenAI"
        }
    }
}

/// What the local voice memory is allowed to do.
public struct SpeakerRecognitionSettings: Codable, Sendable, Equatable {
    /// Match speakers against the people the user has named.
    public var recognizeKnownVoices: Bool
    /// Keep a profile for a voice that recurs across meetings but has no name.
    public var rememberRecurringVoices: Bool
    /// Build the local user's own profile from microphone-track audio, where
    /// the speaker is known by construction. That profile is what makes an
    /// in-person or imported recording recognizable.
    public var learnMyVoice: Bool
    /// Turn confirmed speaker corrections into enrolment material once enough
    /// clean speech has accumulated.
    public var learnFromCorrections: Bool

    public init(
        recognizeKnownVoices: Bool = true,
        rememberRecurringVoices: Bool = true,
        learnMyVoice: Bool = true,
        learnFromCorrections: Bool = true
    ) {
        self.recognizeKnownVoices = recognizeKnownVoices
        self.rememberRecurringVoices = rememberRecurringVoices
        self.learnMyVoice = learnMyVoice
        self.learnFromCorrections = learnFromCorrections
    }

    /// As above.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = SpeakerRecognitionSettings()
        recognizeKnownVoices =
            try container.decodeIfPresent(Bool.self, forKey: .recognizeKnownVoices)
            ?? defaults.recognizeKnownVoices
        rememberRecurringVoices =
            try container.decodeIfPresent(Bool.self, forKey: .rememberRecurringVoices)
            ?? defaults.rememberRecurringVoices
        learnMyVoice =
            try container.decodeIfPresent(Bool.self, forKey: .learnMyVoice) ?? defaults.learnMyVoice
        learnFromCorrections =
            try container.decodeIfPresent(Bool.self, forKey: .learnFromCorrections)
            ?? defaults.learnFromCorrections
    }
}

/// Where each processing stage runs.
///
/// Local is the default for both, so a fresh installation records,
/// transcribes, diarizes and recognizes speakers with no API key at all.
public struct ProcessingSettings: Codable, Sendable, Equatable {
    public var transcription: ProcessingBackendChoice
    public var diarization: ProcessingBackendChoice
    /// Which engine runs when transcription is local.
    public var localTranscriptionModel: LocalTranscriptionModel
    /// Which words the local engine keeps, where it can leave some out.
    public var localTranscriptWording: TranscriptWording
    public var speakers: SpeakerRecognitionSettings
    /// The identity that represents the person using this Mac.
    public var localUserIdentityID: IdentityID?
    /// Whether the pass that writes the local user into meetings recorded
    /// before that row existed has run. One shot: it walks every meeting in the
    /// archive, and every launch after the first has nothing to find.
    public var localUserOccurrencesBackfilled: Bool

    public init(
        transcription: ProcessingBackendChoice = .local,
        diarization: ProcessingBackendChoice = .local,
        localTranscriptionModel: LocalTranscriptionModel = .preferred,
        localTranscriptWording: TranscriptWording = .verbatim,
        speakers: SpeakerRecognitionSettings = SpeakerRecognitionSettings(),
        localUserIdentityID: IdentityID? = nil,
        localUserOccurrencesBackfilled: Bool = false
    ) {
        self.transcription = transcription
        self.diarization = diarization
        self.localTranscriptionModel = localTranscriptionModel
        self.localTranscriptWording = localTranscriptWording
        self.speakers = speakers
        self.localUserIdentityID = localUserIdentityID
        self.localUserOccurrencesBackfilled = localUserOccurrencesBackfilled
    }

    public var usesLocalTranscription: Bool { transcription == .local }
    public var usesLocalDiarization: Bool { diarization == .local }

    /// Whether this transcription configuration also names the speakers:
    /// cloud, with a model whose one request labels both.
    public static func transcriptionCoversDiarization(
        transcription: ProcessingBackendChoice, model: String
    ) -> Bool {
        transcription == .openAI && AIModelSettings.diarizationChoices.contains(model)
    }
    /// True when nothing in the transcript path needs an API key.
    public var isFullyLocal: Bool { usesLocalTranscription && usesLocalDiarization }

    /// As above.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ProcessingSettings()
        transcription =
            try container.decodeIfPresent(ProcessingBackendChoice.self, forKey: .transcription)
            ?? defaults.transcription
        diarization =
            try container.decodeIfPresent(ProcessingBackendChoice.self, forKey: .diarization)
            ?? defaults.diarization
        // The key's absence means the file predates the model choice, when
        // Whisper was the only engine. A stored engine is otherwise kept, so
        // an upgrade does not change the transcript or the models on disk,
        // unless the application retired it and can no longer run it.
        let storedModel =
            try container.decodeIfPresent(LocalTranscriptionModel.self, forKey: .localTranscriptionModel)
            ?? .whisper
        localTranscriptionModel =
            LocalTranscriptionModel.retired.contains(storedModel) ? .preferred : storedModel
        // An unknown value, from a later build, falls back to the default
        // rather than failing the whole settings file.
        localTranscriptWording =
            (try? container.decodeIfPresent(TranscriptWording.self, forKey: .localTranscriptWording))
            ?? defaults.localTranscriptWording
        speakers =
            try container.decodeIfPresent(SpeakerRecognitionSettings.self, forKey: .speakers)
            ?? defaults.speakers
        localUserIdentityID = try container.decodeIfPresent(IdentityID.self, forKey: .localUserIdentityID)
        localUserOccurrencesBackfilled =
            try container.decodeIfPresent(Bool.self, forKey: .localUserOccurrencesBackfilled) ?? false
    }
}

/// Whether Pipit may read Firefox's add-on list.
///
/// Reading another application's data raises a macOS prompt once, and a
/// refusal has no switch in System Settings to undo it. The read therefore
/// happens only after the person asks for it on the Firefox page, and the
/// answer is kept so the folder is never read again by accident.
public enum FirefoxProfileAccess: String, Codable, Sendable {
    /// Never tried. Nothing reads the profile.
    case notAsked
    /// The read worked. It may run on its own from now on.
    case allowed
    /// macOS refused the read. Nothing reads the profile until asked again.
    case blocked
}

/// Everything the user can configure. Stored as JSON in Application Support so it
/// is readable and portable, with the API key deliberately absent: that lives in
/// the keychain and nowhere else.
public struct AppSettings: Codable, Sendable, Equatable {
    /// 2 added the processing backends; 3 added the cloud model migration and
    /// the local model choice. The number is read on decode, because a file
    /// written before it existed was configured under a different default and
    /// must not be moved off it silently.
    public static let currentVersion = 3

    public var version: Int
    public var storageRootPath: String
    public var launchAtLogin: Bool
    public var showNotifications: Bool
    /// Show a Dock icon and appear in the app switcher, rather than running
    /// from the menu bar alone. On by default: a person who has just installed
    /// an application looks for it in the Dock and the app switcher. Menu bar
    /// only is a choice made on the Finish page or in General.
    public var showsDockIcon: Bool
    /// Whether the updater also offers pre-releases. It is off by default. A
    /// beta carries work that is not finished, and nobody is moved onto one by
    /// an upgrade.
    public var receivesBetaUpdates: Bool
    public var models: AIModelSettings
    public var processing: ProcessingSettings
    public var enrichment: EnrichmentSettings
    public var providers: ProviderPolicies
    /// Name used for the local speaker, which the microphone track is by
    /// construction on a remote call.
    public var localUserName: String
    public var segmentSeconds: Double
    public var preRollSeconds: Double
    /// Applications the user chose to always or never record.
    public var alwaysRecordApplications: [String]
    public var neverRecordApplications: [String]
    public var hasCompletedOnboarding: Bool
    /// Steps of setup the user has continued past, by `SetupStepID` raw
    /// value. An optional step continued past with its offer left off is a
    /// choice, and the rail shows it as one rather than as a step never seen.
    public var setupStepsVisited: [String]
    /// How long a paused meeting waits for a rejoin before it is saved. A
    /// rejoin after this becomes a separate meeting.
    public var meetingReconnectWindowSeconds: Double
    /// Whether the Firefox add-on has ever connected on this machine.
    ///
    /// A latch rather than a preference. It is what separates an add-on that
    /// was dropped, which Firefox does to a temporary add-on every time it
    /// quits, from one the user never installed. Only the first is worth
    /// warning about.
    public var firefoxSensorHasConnected: Bool
    /// Whether the Safari add-on has ever connected on this machine.
    ///
    /// Safari runs the add-on only while it has a page open, so with Safari
    /// closed nothing is talking. This latch is what says the add-on is there
    /// when Safari itself gives no answer about it.
    public var safariSensorHasConnected: Bool
    public var firefoxProfileAccess: FirefoxProfileAccess
    /// What the Firefox add-on said about itself the last time it called in.
    ///
    /// Kept on disk because the answer is needed on the launch after an app
    /// update, and the add-on takes up to a minute to call back after Pipit
    /// restarts. Nil until an add-on has reported. An add-on that sends no
    /// number is stored as `SensorProtocol.unnumbered`.
    public var firefoxAddOnProtocol: Int?
    public var firefoxAddOnVersion: String?
    /// The app version that last ran. A launch under a different version is
    /// the first launch after an update, which is when the update window
    /// asks for the add-on. Sparkle offers no hook for that moment: its
    /// installer tells the old process, which is already gone.
    public var lastLaunchedVersion: String?
    /// Whether diagnostic reports go to the report service without asking: a
    /// crash report after a crash, and a daily report of app events. Off by
    /// default and in every file written before it existed
    /// (`docs/DIAGNOSTICS.md`, Automatic sharing).
    public var sharesDiagnosticsAutomatically: Bool
    /// How long a processed meeting keeps its separate tracks and raw
    /// transcription. Seven days by default and in every file written before it
    /// existed. Whether they are in a visible `raw` folder, which is what
    /// `.always` means, is settled when the meeting is created; the number of
    /// days is read when they are due to go.
    public var diagnosticFileRetention: DiagnosticFileRetention
    /// The transcript shown while a meeting records.
    public var live: LiveTranscriptSettings
    /// The headings the meetings list is grouped under.
    public var meetingsGrouping: MeetingsGrouping

    public init(
        version: Int = AppSettings.currentVersion,
        storageRootPath: String = MeetingArchiveLayout.defaultRoot.path,
        launchAtLogin: Bool = false,
        showNotifications: Bool = true,
        showsDockIcon: Bool = true,
        receivesBetaUpdates: Bool = false,
        models: AIModelSettings = AIModelSettings(),
        processing: ProcessingSettings = ProcessingSettings(),
        enrichment: EnrichmentSettings = EnrichmentSettings(),
        providers: ProviderPolicies = ProviderPolicies(),
        localUserName: String = "Me",
        segmentSeconds: Double = 30,
        preRollSeconds: Double = 15,
        alwaysRecordApplications: [String] = [],
        neverRecordApplications: [String] = [],
        hasCompletedOnboarding: Bool = false,
        setupStepsVisited: [String] = [],
        meetingReconnectWindowSeconds: Double = SessionController.Configuration()
            .reconnectWindowSeconds,
        firefoxSensorHasConnected: Bool = false,
        safariSensorHasConnected: Bool = false,
        firefoxProfileAccess: FirefoxProfileAccess = .notAsked,
        firefoxAddOnProtocol: Int? = nil,
        firefoxAddOnVersion: String? = nil,
        lastLaunchedVersion: String? = nil,
        sharesDiagnosticsAutomatically: Bool = false,
        diagnosticFileRetention: DiagnosticFileRetention = .sevenDays,
        live: LiveTranscriptSettings = LiveTranscriptSettings(),
        meetingsGrouping: MeetingsGrouping = .automatic
    ) {
        self.version = version
        self.storageRootPath = storageRootPath
        self.launchAtLogin = launchAtLogin
        self.showsDockIcon = showsDockIcon
        self.receivesBetaUpdates = receivesBetaUpdates
        self.showNotifications = showNotifications
        self.models = models
        self.processing = processing
        self.enrichment = enrichment
        self.providers = providers
        self.localUserName = localUserName
        self.segmentSeconds = segmentSeconds
        self.preRollSeconds = preRollSeconds
        self.alwaysRecordApplications = alwaysRecordApplications
        self.neverRecordApplications = neverRecordApplications
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.setupStepsVisited = setupStepsVisited
        self.meetingReconnectWindowSeconds = meetingReconnectWindowSeconds
        self.firefoxSensorHasConnected = firefoxSensorHasConnected
        self.safariSensorHasConnected = safariSensorHasConnected
        self.firefoxProfileAccess = firefoxProfileAccess
        self.firefoxAddOnProtocol = firefoxAddOnProtocol
        self.firefoxAddOnVersion = firefoxAddOnVersion
        self.lastLaunchedVersion = lastLaunchedVersion
        self.sharesDiagnosticsAutomatically = sharesDiagnosticsAutomatically
        self.diagnosticFileRetention = diagnosticFileRetention
        self.live = live
        self.meetingsGrouping = meetingsGrouping
    }

    /// Every field decodes with its default when absent, so a settings file
    /// written by an older build survives a new field instead of resetting the
    /// whole configuration to defaults.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppSettings()
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? defaults.version
        storageRootPath =
            try container.decodeIfPresent(String.self, forKey: .storageRootPath)
            ?? defaults.storageRootPath
        launchAtLogin =
            try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin
        showNotifications =
            try container.decodeIfPresent(Bool.self, forKey: .showNotifications)
            ?? defaults.showNotifications
        showsDockIcon =
            try container.decodeIfPresent(Bool.self, forKey: .showsDockIcon) ?? defaults.showsDockIcon
        receivesBetaUpdates =
            try container.decodeIfPresent(Bool.self, forKey: .receivesBetaUpdates)
            ?? defaults.receivesBetaUpdates
        // Deliberately not migrated to the newer default. A cloud model that
        // returns no timings commits the machine to an aligner download, and
        // an upgrade that starts one mid-meeting is the thing the processing
        // block below refuses to do for local models. An existing
        // installation keeps the model it was configured with, unless it is
        // the retired gpt-transcribe (see `AIModelSettings.init(from:)`).
        models = try container.decodeIfPresent(AIModelSettings.self, forKey: .models) ?? defaults.models
        // An existing installation keeps the backend it was configured with. A
        // settings file written before local processing existed described a
        // machine that transcribed in the cloud, and switching it over on the
        // next launch would change the transcript, the model recorded on every
        // chunk, and start a 650 MB download nobody asked for. Local is the
        // default for a fresh installation, which has no file at all.
        if let stored = try container.decodeIfPresent(ProcessingSettings.self, forKey: .processing) {
            processing = stored
        } else if version < 2 {
            processing = ProcessingSettings(transcription: .openAI, diarization: .openAI)
        } else {
            // Version 2 is the version that added the block, and nothing
            // encodes the struct selectively, so every file a build with
            // processing settings wrote carries one. A version 2 or 3 file
            // without the key is therefore hand-edited or truncated, not an
            // older install, and the fresh defaults are the right answer for
            // it. The absent-key path inside the block is the one that carries
            // the upgrade rule.
            processing = defaults.processing
        }
        enrichment =
            try container.decodeIfPresent(EnrichmentSettings.self, forKey: .enrichment)
            ?? defaults.enrichment
        providers =
            try container.decodeIfPresent(ProviderPolicies.self, forKey: .providers)
            ?? defaults.providers
        localUserName =
            try container.decodeIfPresent(String.self, forKey: .localUserName) ?? defaults.localUserName
        segmentSeconds =
            try container.decodeIfPresent(Double.self, forKey: .segmentSeconds)
            ?? defaults.segmentSeconds
        preRollSeconds =
            try container.decodeIfPresent(Double.self, forKey: .preRollSeconds)
            ?? defaults.preRollSeconds
        // Both lists hold applications. Reading them through the same
        // normalisation the prompt writes means a choice saved when the
        // identifier was stored verbatim covers the application it was always
        // meant to, and three helpers of one application read back as the one
        // application the user chose.
        alwaysRecordApplications = Self.applications(
            try container.decodeIfPresent([String].self, forKey: .alwaysRecordApplications)
                ?? defaults.alwaysRecordApplications
        )
        neverRecordApplications = Self.applications(
            try container.decodeIfPresent([String].self, forKey: .neverRecordApplications)
                ?? defaults.neverRecordApplications
        )
        hasCompletedOnboarding =
            try container.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding)
            ?? defaults.hasCompletedOnboarding
        setupStepsVisited =
            try container.decodeIfPresent([String].self, forKey: .setupStepsVisited)
            ?? defaults.setupStepsVisited
        // An absent key takes the current default. A file from an older build
        // can also carry `meetingEndGraceSeconds`, a wait that no longer
        // exists, which is ignored.
        meetingReconnectWindowSeconds =
            try container.decodeIfPresent(Double.self, forKey: .meetingReconnectWindowSeconds)
            ?? defaults.meetingReconnectWindowSeconds
        firefoxSensorHasConnected =
            try container.decodeIfPresent(Bool.self, forKey: .firefoxSensorHasConnected)
            ?? defaults.firefoxSensorHasConnected
        safariSensorHasConnected =
            try container.decodeIfPresent(Bool.self, forKey: .safariSensorHasConnected)
            ?? defaults.safariSensorHasConnected
        firefoxProfileAccess =
            try container.decodeIfPresent(FirefoxProfileAccess.self, forKey: .firefoxProfileAccess)
            ?? defaults.firefoxProfileAccess
        firefoxAddOnProtocol = try container.decodeIfPresent(Int.self, forKey: .firefoxAddOnProtocol)
        firefoxAddOnVersion = try container.decodeIfPresent(String.self, forKey: .firefoxAddOnVersion)
        lastLaunchedVersion = try container.decodeIfPresent(String.self, forKey: .lastLaunchedVersion)
        // Sending needs a yes given in Settings, so a file without the key,
        // or with one that does not read as a boolean, is off.
        sharesDiagnosticsAutomatically =
            (try? container.decodeIfPresent(Bool.self, forKey: .sharesDiagnosticsAutomatically)) ?? false
        diagnosticFileRetention =
            (try? container.decodeIfPresent(DiagnosticFileRetention.self, forKey: .diagnosticFileRetention))
            ?? defaults.diagnosticFileRetention
        live =
            try container.decodeIfPresent(LiveTranscriptSettings.self, forKey: .live) ?? defaults.live
        // A value this build does not know, written by a newer one, reads as
        // the default rather than failing the whole file.
        meetingsGrouping =
            (try? container.decodeIfPresent(MeetingsGrouping.self, forKey: .meetingsGrouping))
            ?? defaults.meetingsGrouping
        // The stored number gated the migrations above; the decoded struct is
        // current-schema, and writing it back as such is what stops a
        // migration from re-running against a value the user has since chosen.
        version = Self.currentVersion
    }

    /// The applications a saved list of process identifiers names, in the order
    /// the user chose them and without repeats.
    private static func applications(_ identifiers: [String]) -> [String] {
        identifiers
            .map(MicrophoneIgnoreList.applicationIdentifier(for:))
            .reduce(into: [String]()) { unique, application in
                guard !unique.contains(application) else { return }
                unique.append(application)
            }
    }

    public var storageRoot: URL { URL(fileURLWithPath: storageRootPath) }

    public var genericDetectorConfiguration: GenericCallDetector.Configuration {
        GenericCallDetector.Configuration(
            alwaysRecord: Set(alwaysRecordApplications),
            neverRecord: Set(neverRecordApplications)
        )
    }

    /// The lifecycle wait, held to the range the picker offers. A file edited
    /// by hand can name a zero-second window, which ends a meeting on one
    /// dropped poll, or one long enough to leave a meeting unsaved for an
    /// afternoon.
    public var sessionConfiguration: SessionController.Configuration {
        SessionController.Configuration(
            reconnectWindowSeconds: Self.held(
                meetingReconnectWindowSeconds,
                to: SessionController.Configuration.reconnectWindowRange
            )
        )
    }

    private static func held(_ seconds: Double, to range: ClosedRange<Double>) -> Double {
        min(max(seconds, range.lowerBound), range.upperBound)
    }
}

/// Reads and writes `settings.json`.
public struct SettingsStore: Sendable {
    public let url: URL

    public init(directory: URL) {
        self.url = directory.appendingPathComponent("settings.json")
    }

    /// Whether settings were ever saved here, which is false on a new install.
    public var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    public func load() -> AppSettings {
        guard let data = try? Data(contentsOf: url),
            let settings = try? ArchiveCoding.decode(AppSettings.self, from: data, path: url.path)
        else { return AppSettings() }
        return settings
    }

    public func save(_ settings: AppSettings) throws {
        try AtomicFile.write(try ArchiveCoding.encode(settings), to: url)
    }
}

extension AppSettings {
    /// Derives diarization from the transcription choice.
    ///
    /// Settings show one knob: pick the diarize model and it does both jobs
    /// in its one request; pick anything else, a local engine, a cloud text
    /// model, a custom identifier, and the local clusterer names the
    /// speakers, which the 2026-08-24 deciding run measured as the stronger
    /// diarizer anyway. The stored field survives for the pipeline and the
    /// bench, which still exercise the combinations directly; this runs when
    /// settings are saved, so a stale pairing normalizes on the next change.
    public mutating func coupleDiarization() {
        processing.diarization =
            ProcessingSettings.transcriptionCoversDiarization(
                transcription: processing.transcription, model: models.transcription
            ) ? .openAI : .local
        if processing.diarization == .openAI {
            models.diarization = models.transcription
        }
    }
}

/// What the live transcript does while a meeting records.
///
/// The live text is for reading during the call. The transcript saved with the
/// meeting still comes from the pass over the whole recording afterwards, so
/// none of these choices changes what is written to disk.
public struct LiveTranscriptSettings: Codable, Sendable, Equatable {
    /// Transcribe while recording. On by default; off frees the processor and
    /// the Neural Engine on a Mac that needs them for the call itself.
    public var isEnabled: Bool
    /// The engine that writes the live text, which can differ from the one
    /// that writes the saved transcript.
    public var engine: LocalTranscriptionModel
    /// Open the live window when a recording starts, instead of waiting to be
    /// opened from the menu.
    public var opensWithRecording: Bool
    /// Keep the live window out of screen shares and screenshots.
    public var hiddenFromScreenSharing: Bool
    /// Keep the live window above other windows, the meeting's included.
    public var keepsWindowOnTop: Bool
    /// The person picked `engine` in Settings. Until they do, the engine
    /// follows `automaticEngine` as models come and go.
    public var enginePickedInSettings: Bool

    public init(
        isEnabled: Bool = true,
        engine: LocalTranscriptionModel = LiveTranscriptSettings.preferredEngine,
        opensWithRecording: Bool = false,
        hiddenFromScreenSharing: Bool = true,
        keepsWindowOnTop: Bool = false,
        enginePickedInSettings: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.engine = engine
        self.opensWithRecording = opensWithRecording
        self.hiddenFromScreenSharing = hiddenFromScreenSharing
        self.keepsWindowOnTop = keepsWindowOnTop
        self.enginePickedInSettings = enginePickedInSettings
    }

    /// Every field decodes with its default when absent, like the settings
    /// file around it.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = LiveTranscriptSettings()
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? defaults.isEnabled
        let stored = try? container.decodeIfPresent(LocalTranscriptionModel.self, forKey: .engine)
        engine = stored.flatMap { Self.engines.contains($0) ? $0 : nil } ?? defaults.engine
        opensWithRecording =
            try container.decodeIfPresent(Bool.self, forKey: .opensWithRecording) ?? defaults.opensWithRecording
        hiddenFromScreenSharing =
            try container.decodeIfPresent(Bool.self, forKey: .hiddenFromScreenSharing)
            ?? defaults.hiddenFromScreenSharing
        keepsWindowOnTop =
            try container.decodeIfPresent(Bool.self, forKey: .keepsWindowOnTop) ?? defaults.keepsWindowOnTop
        // Settings saved before the pick was recorded: an engine other than
        // the default can only have come from the person choosing it.
        enginePickedInSettings =
            try container.decodeIfPresent(Bool.self, forKey: .enginePickedInSettings)
            ?? (engine != defaults.engine)
    }

    /// The engines that can write live text on this Mac, in the order they
    /// are offered: the offered engines that have a live path.
    public static var engines: [LocalTranscriptionModel] {
        LocalTranscriptionModel.offered.filter { $0.liveTranscription != .none }
    }

    /// The first live engine on offer, which is Apple's where it exists:
    /// nothing to download, so live text works on a fresh install.
    public static var preferredEngine: LocalTranscriptionModel {
        engines.first ?? .parakeet
    }

    /// The live engine Settings marks as recommended: Cohere Transcribe 2
    /// Nano. Replayed at real speed it keeps up as Apple's engine does, gets
    /// far fewer words wrong, and uses a fraction of the full Cohere model's
    /// memory for nearly its accuracy.
    public static let recommendedEngine = LocalTranscriptionModel.cohere2Nano

    /// The engine for a person who has not picked one: the recommended engine
    /// when its model is on this Mac, the preferred one otherwise.
    public static func automaticEngine(
        installed: Set<LocalModelUnit>, offered: [LocalTranscriptionModel] = engines
    ) -> LocalTranscriptionModel {
        if offered.contains(recommendedEngine), recommendedEngine.downloadUnits.isSubset(of: installed) {
            return recommendedEngine
        }
        return offered.first ?? .parakeet
    }
}
