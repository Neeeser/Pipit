import AppKit
import Foundation
import Observation
import PipitAudio
import PipitCore
import PipitDetection
import PipitIntegrations
import PipitLocalAI
import PipitSpeakers

/// What the menu bar and panels display.
public struct RuntimeStatus: Sendable, Equatable {
    public var sessionState: SessionState = .idle
    public var source: MeetingSource?
    public var provider: MeetingProvider = .unknown
    public var title: String?
    public var startedAt: Date?
    public var health = CaptureHealthSnapshot()
    public var isProvisional = false
    public var detectionPaused = false
    public var sensorConnection: BrowserSensorTracker.Connection = .absent
    /// Every browser's add-on. `sensorConnection` is the Firefox entry.
    public var browserSensors: [BrowserKind: BrowserSensorTracker.Connection] = [:]
    /// What each browser's add-on said about itself when it last connected,
    /// for a diagnostic report.
    public var browserHellos: [BrowserKind: SensorMessage.Hello] = [:]
    /// Whether the Firefox add-on has ever connected on this machine, carried
    /// from settings so the menu bar can tell "dropped" from "never installed".
    public var firefoxSensorHasConnected = false
    /// Whether the Safari add-on has ever connected, from the settings latch.
    public var safariSensorHasConnected = false
    public var isFirefoxRunning = false
    /// Whether a Firefox profile holds the add-on, which is the answer while it
    /// is installed but has not called in yet.
    public var firefoxAddOnInProfile = false
    /// Pipit started a moment ago and the add-on that connected before has not
    /// called back yet. An update relaunches Pipit while the add-on waits out
    /// its retry delay, so until then a silent add-on is not a dropped one.
    public var isAwaitingAddOnReconnect = false
    /// The wire shape the add-on last reported, from the settings latch, so
    /// the answer is there before the add-on calls back after a restart.
    public var firefoxAddOnProtocol: Int?
    public var firefoxAddOnVersion: String?
    public var slackState: SlackHuddleDetector.State = .idle
    public var lastWarning: CaptureWarning?
    /// A recording was refused or crippled for a missing grant, and the
    /// grant has not been seen since. Drives the red menu bar icon and the
    /// menu item that opens Setup.
    public var permissionNotice: PermissionNotice?
    /// When the meeting ends unless its call comes back. Set through the
    /// reconnect window, which starts the moment the call is missed.
    public var endsAt: Date?

    public init() {}

    /// Audio is being written to disk right now. During the reconnect window
    /// this is false: the segments are closed and capture waits in memory.
    public var isRecording: Bool { sessionState == .recording }
    /// The meeting lost its evidence and is waiting out the reconnect window.
    public var isInReconnectWindow: Bool { sessionState == .reconnecting }
    /// A meeting is open, whether writing or waiting to reconnect.
    public var hasActiveSession: Bool { isRecording || isInReconnectWindow }

    /// Whether the microphone is open, which starts before anything is written.
    ///
    /// Capture is armed on entering `candidate` and runs into the memory ring:
    /// Slack opens the microphone about twelve seconds before the user joins,
    /// and a Meet prejoin screen is invisible to native detection for longer.
    /// That is real capture, so heavy processing has to stand back from it, and
    /// gating on `hasActiveSession` alone let a job take the Neural Engine and
    /// the disk during exactly that window.
    public var isCapturing: Bool {
        hasActiveSession || sessionState == .candidate || sessionState == .ending
    }

    /// The add-on was loaded before and is not now, while Firefox is open to
    /// load it again.
    ///
    /// Firefox drops a temporary add-on every time it quits, which is silent:
    /// recordings keep happening, they just start at the prejoin screen again.
    /// Nothing is claimed for a machine where the add-on was never installed.
    public var sensorNeedsAttention: Bool {
        guard firefoxSensorHasConnected, isFirefoxRunning, !sensorConnection.isLoaded,
            !isAwaitingAddOnReconnect
        else { return false }
        // An add-on sitting in the profile is installed and between
        // connections, which restarting Pipit causes and which fixes itself.
        return !firefoxAddOnInProfile
    }

    /// How long after Pipit starts a silent add-on still counts as calling
    /// back. The add-on retries a dropped connection after at most 60 seconds
    /// (`RECONNECT_MAX_MS` in extension/shared/background.js), plus time for
    /// the host to start and say hello.
    public static let addOnReconnectGraceSeconds: Double = 75

    public static func isAwaitingAddOnReconnect(
        hasConnected: Bool, isLoaded: Bool, secondsSinceLaunch: Double
    ) -> Bool {
        hasConnected && !isLoaded && secondsSinceLaunch < addOnReconnectGraceSeconds
    }

    /// Where the add-on that last reported stands against this build.
    public var firefoxAddOnCompatibility: SensorProtocol.Compatibility? {
        guard firefoxSensorHasConnected else { return nil }
        return SensorProtocol.compatibility(of: firefoxAddOnProtocol ?? SensorProtocol.unnumbered)
    }

    /// The add-on is older than this build needs. Drives the menu bar row,
    /// the Browsers card and the second step of the update window.
    public var firefoxAddOnNeedsUpdate: Bool { firefoxAddOnCompatibility == .behind }

    /// The add-on is newer than this build. Nothing is lost, and the Browsers
    /// card says an app update is what would use it.
    public var firefoxAddOnIsAhead: Bool { firefoxAddOnCompatibility == .ahead }

    /// Never show a healthy recording while a required source is known to be
    /// failing.
    public var displayHealth: CaptureHealthState {
        isRecording ? health.overall : .idle
    }

    public func elapsed(now: Date) -> TimeInterval {
        guard let startedAt else { return 0 }
        return max(0, now.timeIntervalSince(startedAt))
    }
}

/// A meeting waiting for the user to say whether to keep it.
public struct ProvisionalPrompt: Sendable, Equatable, Identifiable {
    public let meetingID: String
    public let applicationBundleID: String
    public let applicationName: String
    public let title: String?
    public var id: String { meetingID }

    public init(
        meetingID: String, applicationBundleID: String, applicationName: String, title: String?
    ) {
        self.meetingID = meetingID
        self.applicationBundleID = applicationBundleID
        self.applicationName = applicationName
        self.title = title
    }
}

/// Owns every subsystem and turns session decisions into real work.
///
/// Detection produces evidence, `SessionController` decides the lifecycle, and
/// this object performs the resulting actions: arming capture, creating the
/// meeting directory, finalising, and handing the recording to processing.
@MainActor
@Observable
public final class PipitRuntime {
    public private(set) var status = RuntimeStatus()
    public private(set) var processing: [String: ProcessingPipeline.Progress] = [:]
    /// When each running meeting's current step started, for the progress bar.
    public private(set) var stepClock = ProcessingStepClock()
    /// How long each step has taken on this Mac, for the steps that report no
    /// progress of their own.
    public private(set) var processingTimes: ProcessingTimeHistory
    /// The time on the clock the step times are measured with, so a view
    /// reading how long a step has run agrees with it.
    public var now: Double { clock.monotonicSeconds }
    @ObservationIgnored private let processingTimeStore: ProcessingTimeStore
    /// The menu bar opens and closes the prompt from `onStatusChange`, and a
    /// prompt can end on a path that changes nothing else in the status (a
    /// provisional recording that fails to finish), so a change here notifies
    /// on its own.
    public private(set) var provisionalPrompt: ProvisionalPrompt? {
        didSet { if oldValue != provisionalPrompt { onStatusChange?() } }
    }
    /// The live transcript of the recording in progress, for the live window.
    @ObservationIgnored public let live = LiveTranscriptModel()
    @ObservationIgnored private var liveSession: LiveTranscriptSession?
    /// The last read of Firefox's add-on list and when it was made. Detection
    /// reports every poll, and the list changes only when the person installs
    /// or removes the add-on, so a read a few seconds old is as good as a new
    /// one and the profile folder is not listed on every poll.
    @ObservationIgnored private var firefoxProfileRead: (at: Double, probe: FirefoxProfile.Probe)?
    /// When `start()` ran, on the monotonic clock, for the add-on's reconnect window.
    @ObservationIgnored private var launchedAt: Double?
    static let firefoxProfileReadInterval: Double = 15
    public private(set) var settings: AppSettings
    /// Whether the on-device speech models are installed, and how far a
    /// download has got. Recording never waits on this.
    public internal(set) var localModelState: LocalModelState = .notInstalled(LocalModelSnapshot())
    /// Whether a speaker separation update is running, so a second one does
    /// not start beside it.
    public internal(set) var speakerSeparationUpdating = false
    /// The transcription model Settings is downloading, from the click on its
    /// Download button until the download ends, so its row shows the bar.
    public internal(set) var transcriptionDownload: LocalTranscriptionModel?
    /// The transcription model whose last download stopped before it
    /// finished, so its row can say so.
    public internal(set) var transcriptionDownloadFailed: LocalTranscriptionModel?

    /// Called when a meeting's processing state changes, so an open review
    /// window can reload its files without the user refreshing by hand.
    @ObservationIgnored public var onProcessingUpdate: ((String) -> Void)?
    /// A recording was asked for without a permission it needs. The window
    /// layer puts the notice in front of everything, with a button into
    /// Setup.
    @ObservationIgnored public var onPermissionRequired: ((PermissionNotice) -> Void)?
    /// When the notice was last put on screen for a detected call. See
    /// `PermissionPromptPolicy`.
    @ObservationIgnored private var permissionPromptedAt: Date?
    /// A manual recording refused for a missing grant, to start once the
    /// grant is given from the panel. Cleared when the panel is dismissed.
    @ObservationIgnored private var pendingStart: MeetingSource?
    /// The grants that refusal was waiting on.
    @ObservationIgnored private var pendingStartNeeds: [PermissionKind] = []
    /// Every grant probed so far, by kind. The red icon is decided from this
    /// whole picture, not from the last recording that asked.
    @ObservationIgnored private var permissionStates: [PermissionKind: PermissionState] = [:]
    /// Re-reads the grants every half minute while the application runs, so
    /// a grant removed in System Settings, or dropped by a reinstall, turns
    /// the icon red before a meeting finds out.
    @ObservationIgnored private var permissionWatch: Task<Void, Never>?

    @ObservationIgnored public let repository: MeetingRepository
    @ObservationIgnored public var notifications = NotificationService()
    /// Conversations whose summary is being written again right now.
    public private(set) var summariesBeingWritten: Set<String> = []
    /// Conversations waiting for `tidyFolders`' next pass.
    @ObservationIgnored private var pendingFolderTidy: [String] = []
    @ObservationIgnored private var pendingTranscriptRewrites: [String] = []
    /// The latest pass of `tidyFolders`, which waits for the one before it.
    @ObservationIgnored private var folderTidy: Task<Void, Never>?
    @ObservationIgnored private var recentSummaryProblems: [(error: ProcessingError, at: Date)] = []
    /// Conversations whose rewrite the person asked for with the button.
    @ObservationIgnored private var summariesAskedByPerson: Set<String> = []
    @ObservationIgnored public let permissions = PermissionsService()
    /// The OpenAI key, read from the keychain once and held for the process.
    /// Exposed so saving a rotated key updates it without a relaunch.
    @ObservationIgnored public let apiKeys: CachingAPIKeyStore
    /// The key for every provider that writes titles and summaries. OpenAI's is
    /// `apiKeys`.
    @ObservationIgnored public let languageModelKeys: LanguageModelKeyring
    // The disable is a pair rather than `disable:next` because a `//` line
    // between a doc comment and its declaration detaches the doc comment.
    // swiftlint:disable implicitly_unwrapped_optional
    /// The on-device speech models, and the local voice memory. Both exist
    /// whichever backends are selected: choosing the cloud diarizer costs the
    /// vectors it would have returned, not the ability to remember a voice.
    /// It is set once in `init` and left implicitly unwrapped so that no use
    /// has to unwrap it.
    @ObservationIgnored public internal(set) var models: LocalModelManager!
    // swiftlint:enable implicitly_unwrapped_optional
    @ObservationIgnored public private(set) var speakers: SpeakerRecognitionService?
    @ObservationIgnored public private(set) var speakerStore: SpeakerStore?

    @ObservationIgnored private let settingsStore: SettingsStore
    /// A snapshot the processing actor can read without hopping to the main
    /// actor. `MainActor.assumeIsolated` from an actor's executor is a runtime
    /// trap, not a shortcut.
    @ObservationIgnored private let settingsSnapshot: LockedBox<AppSettings>
    /// The same trick for the recording state, which is what the processing
    /// gate consults. Read on a timer from the processing actor, written here
    /// on every lifecycle transition.
    @ObservationIgnored private let recordingSnapshot: LockedBox<RecordingAwareGate.CaptureState>
    /// Main-actor work is chained so state updates arrive in the order they were
    /// produced; independent tasks give no ordering guarantee.
    @ObservationIgnored private var workChain: Task<Void, Never>?
    @ObservationIgnored private let clock: any Clock
    /// How a meeting leaves the archive. The Finder's own Trash in the app, so
    /// a folder deleted by mistake is one drag from being back. Injected
    /// because the tests must not fill the developer's Trash with the temporary
    /// archives they build.
    @ObservationIgnored private let trash: @Sendable (URL) throws -> Void
    @ObservationIgnored private var sessionController: SessionController
    /// The session's end deadline that `status.endsAt` was last converted from.
    @ObservationIgnored private var shownEndDeadline: Double?
    // These three are set once in `init` and left implicitly unwrapped so that
    // no use has to unwrap them.
    // swiftlint:disable:next implicitly_unwrapped_optional
    @ObservationIgnored private var captureEngine: CaptureEngine!
    // swiftlint:disable:next implicitly_unwrapped_optional
    @ObservationIgnored private var detectionEngine: DetectionEngine!
    // swiftlint:disable:next implicitly_unwrapped_optional
    @ObservationIgnored private(set) var pipeline: ProcessingPipeline!
    @ObservationIgnored private var powerObserver: PowerEventObserver?
    @ObservationIgnored private var currentMeeting: (metadata: MeetingMetadata, store: MeetingStore)?
    /// When writing last stopped for a dropped call, and why. A rejoin gives
    /// the run before it this end.
    @ObservationIgnored private var lastPause: (at: Date, reason: String)?
    /// Every distinct warning raised since capture was last armed, written into
    /// the meeting when it ends. `status.lastWarning` holds one for the menu
    /// bar; this holds all of them for the folder.
    @ObservationIgnored private var sessionWarnings: [CaptureWarning] = []
    /// Meetings trashed in this session. A meeting identifier carries the
    /// moment it started, so none of these is ever handed out again.
    @ObservationIgnored private var trashedMeetingIDs: Set<String> = []
    /// What the meeting client said while this recording ran. Started when a
    /// meeting is committed and written once at the end, because the artifact is
    /// immutable and a half-written one would be worse than none.
    @ObservationIgnored private var sensorRecorder: SensorRecorder?
    @ObservationIgnored private var onStatusChange: (@MainActor @Sendable () -> Void)?
    @ObservationIgnored private let relay = RuntimeRelay()
    /// Where everything that is not a meeting lives: settings, the voice
    /// database, the models, and the audio of a spoken enrolment.
    @ObservationIgnored public let applicationSupport: URL
    /// The meetings list as it last read, so a meetings window opened again
    /// draws it on its first frame while the fresh read runs.
    @ObservationIgnored public internal(set) var lastMeetingRows: [MeetingRow]?
    /// The local event log. `disabled` unless the application passes one, so a
    /// runtime a test builds never writes into the real Logs folder.
    @ObservationIgnored public let diagnostics: DiagnosticLog
    /// The diagnostic session of the capture armed now, made fresh at every
    /// arm and stamped on that capture's events and its manifest.
    @ObservationIgnored private var diagnosticSession: DiagnosticSessionID?
    /// The launch record and crash-report reading, present only when the log
    /// writes to disk.
    @ObservationIgnored private var launchDiagnostics: LaunchDiagnostics?
    /// Sends reports, and keeps the outbox and the receipts. Nil when the log
    /// writes nowhere, which is every runtime a test builds without one.
    @ObservationIgnored public private(set) var reports: DiagnosticReportSender?
    /// Automatic sharing, and the retries of every queued report.
    @ObservationIgnored public private(set) var sharing: DiagnosticSharingScheduler?
    @ObservationIgnored private var networkMonitor: DiagnosticNetworkMonitor?
    @ObservationIgnored private var sharingLoop: Task<Void, Never>?
    @ObservationIgnored private var diagnosticFilesLoop: Task<Void, Never>?
    /// Turning sharing on and off, in the order the person did it.
    @ObservationIgnored private var sharingChange: Task<Void, Never>?
    /// The crash of the previous launch the person was asked about. While it
    /// is set the menu highlights Report a Problem. Kept in memory only: a
    /// crash is offered once, at the launch after it.
    public internal(set) var crashReportOffer: CrashReportOffer?

    /// No settings saved and no meetings recorded. A missing settings file
    /// alone could be someone who has used Pipit without changing a setting,
    /// whose provider must not change under them.
    nonisolated static func isNewInstall(_ store: SettingsStore, meetings: URL) -> Bool {
        guard !store.exists else { return false }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: meetings.path)) ?? []
        return entries.allSatisfy { $0.hasPrefix(".") }
    }

    /// `backend` is the cloud client the pipeline and its cloud stages use.
    /// It is a parameter so a test can drive the pipeline this runtime files
    /// through, which is the same object the folder holds live on.
    ///
    /// `firstLaunchLanguageModel` replaces the default summary provider on a
    /// new install, and is saved straight away. The app passes Apple
    /// Intelligence on a Mac that can run it, so a new install writes
    /// summaries with nothing to install or sign in to. Nil, as in tests,
    /// keeps the stored default.
    ///
    /// `diagnostics` is handed to every subsystem that records events.
    /// `reportTransport` and `deletionSecrets` stand in for the report
    /// service and the Keychain; nil means the real ones, and only when the
    /// log writes to disk.
    public init(
        settingsDirectory: URL = SensorTransport.defaultApplicationSupport,
        clock: any Clock = SystemClock(),
        backend: (any AIBackend)? = nil,
        diagnostics: DiagnosticLog = .disabled,
        reportTransport: (any DiagnosticReportTransport)? = nil,
        deletionSecrets: (any DiagnosticDeletionSecrets)? = nil,
        firstLaunchLanguageModel: LanguageModelProvider? = nil,
        trash: @escaping @Sendable (URL) throws -> Void = {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    ) {
        self.clock = clock
        self.trash = trash
        self.applicationSupport = settingsDirectory
        self.diagnostics = diagnostics
        self.settingsStore = SettingsStore(directory: settingsDirectory)
        self.processingTimeStore = ProcessingTimeStore(directory: settingsDirectory)
        self.processingTimes = processingTimeStore.load()
        var loaded = settingsStore.load()
        if let firstLaunchLanguageModel, Self.isNewInstall(settingsStore, meetings: loaded.storageRoot) {
            loaded.models.metadataProvider = firstLaunchLanguageModel
            // Saved at once, so the next launch keeps it rather than deciding
            // again, and a Mac where it later becomes unavailable says so
            // instead of quietly going back to a provider with no key.
            try? settingsStore.save(loaded)
        }
        self.settings = loaded
        let snapshot = LockedBox(loaded)
        self.settingsSnapshot = snapshot
        let recording = LockedBox(RecordingAwareGate.CaptureState.idle)
        self.recordingSnapshot = recording
        // Reads the current setting on every use, so a folder chosen in Settings
        // applies straight away.
        self.repository = MeetingRepository(rootProvider: { snapshot.withLock { $0.storageRoot } })
        self.sessionController = SessionController(
            configuration: loaded.sessionConfiguration, policies: loaded.providers
        )

        captureEngine = CaptureEngine(
            clock: clock,
            segmentSeconds: loaded.segmentSeconds,
            preRollSeconds: loaded.preRollSeconds,
            makeMicrophone: { sink, onChange in
                MicrophoneSource(sink: sink, onConfigurationChange: onChange)
            },
            diagnostics: diagnostics,
            delegate: relay
        )
        detectionEngine = DetectionEngine(clock: clock, diagnostics: diagnostics, delegate: relay)
        detectionEngine.updateGenericConfiguration(loaded.genericDetectorConfiguration)
        detectionEngine.updateLocalUserName(loaded.localUserName)

        // Release builds read the key from the keychain only. A process
        // environment is readable by any same-user process.
        #if DEBUG
            let keyStore = LayeredAPIKeyStore(providers: [KeychainAPIKeyStore(), EnvironmentAPIKeyStore()])
        #else
            let keyStore: any APIKeyProviding = KeychainAPIKeyStore()
        #endif
        // Read once per process. Every request reading for itself meant a
        // keychain prompt per request on a build the item's access control no
        // longer trusts.
        let cachedKeys = CachingAPIKeyStore(keyStore)
        apiKeys = cachedKeys
        let keyring = LanguageModelKeyring(openAI: cachedKeys) { provider in
            #if DEBUG
                var layers: [any APIKeyProviding] = [KeychainAPIKeyStore(provider: provider)]
                if let variable = provider.environmentKeyVariable {
                    layers.append(EnvironmentAPIKeyStore(variableName: variable))
                }
                return LayeredAPIKeyStore(providers: layers)
            #else
                return KeychainAPIKeyStore(provider: provider)
            #endif
        }
        languageModelKeys = keyring
        let cloud: any AIBackend = backend ?? OpenAIClient(keyProvider: cachedKeys)
        let modelManager = LocalModelManager(
            applicationSupport: settingsDirectory,
            required: LocalModelUnit.required(for: loaded),
            diagnostics: diagnostics,
            onStateChange: { [weak relay] state in
                Task { @MainActor in relay?.runtimeForCallbacks?.localModelState = state }
            }
        )
        models = modelManager

        // The identity store is deliberately not in the meeting archive. A
        // speaker embedding is a biometric identifier, and the archive is what a
        // user copies, syncs and shares.
        var recognition: SpeakerRecognitionService?
        do {
            let store = try SpeakerStore(url: SpeakerStore.defaultURL(applicationSupport: settingsDirectory))
            speakerStore = store
            recognition = SpeakerRecognitionService(store: store)
            speakers = recognition
        } catch {
            Log.app.error("voice memory unavailable: \(logSafeDescription(error), privacy: .public)")
        }

        pipeline = ProcessingPipeline(
            repository: repository,
            backend: cloud,
            languageModels: { settings in
                LanguageModelFactory.make(
                    models: settings.models, openAI: cloud, keys: { keyring.store(for: $0) }
                )
            },
            backends: ProcessingBackends(
                transcription: { settings, model in
                    ProcessingBackends.transcriptionBackend(
                        settings: settings, model: model,
                        local: { choice in
                            switch choice {
                            case .cohere: CohereTranscriptionBackend(models: modelManager)
                            case .cohere2Nano, .cohere2:
                                CohereTranscribe2TranscriptionBackend(
                                    models: modelManager, model: choice,
                                    wording: settings.processing.localTranscriptWording)
                            case .canary: CanaryTranscriptionBackend(models: modelManager)
                            case .apple: AppleSpeechTranscriptionBackend()
                            case .parakeet: ParakeetTranscriptionBackend(models: modelManager)
                            case .parakeetUltra: ParakeetUltraTranscriptionBackend(models: modelManager)
                            case .whisper: WhisperTranscriptionBackend(models: modelManager)
                            }
                        },
                        cloud: {
                            OpenAITranscriptionBackend(
                                backend: cloud, model: $0,
                                keywords: settings.models.keywordList
                            )
                        }
                    )
                },
                diarization: { settings, model in
                    ProcessingBackends.diarizationBackend(
                        settings: settings, model: model,
                        local: { LocalDiarizationBackend(models: modelManager) },
                        cloud: { OpenAIDiarizationBackend(backend: cloud, model: $0) }
                    )
                },
                embeddings: FluidAudioEmbeddingExtractor(models: modelManager),
                speakers: recognition,
                prepareLocalModels: { [snapshot = settingsSnapshot] in
                    let current = snapshot.withLock { $0 }
                    _ = try await modelManager.install(
                        units: LocalModelUnit.required(for: current)
                    )
                },
                // The diarizer by name. Voice memory embeds with those models
                // and needs nothing else, and asking for the whole required set
                // meant that every unit added to it since a machine was
                // installed read as "no models" and skipped voice memory.
                requireLocalModels: { try await modelManager.ensureInstalled(units: [.diarizer]) },
                voiceActivity: FluidAudioVoiceActivityBackend(models: modelManager),
                prepareVoiceActivity: { _ = try await modelManager.install(units: [.voiceActivity]) },
                aligner: CtcTranscriptAligner(models: modelManager),
                prepareAligner: { _ = try await modelManager.install(units: [.ctcAligner]) },
                prepareDiarizer: { _ = try await modelManager.install(units: [.diarizer]) },
                singleSpeakerEmbedding: { url in
                    try await modelManager.embedSingleSpeaker(audio: url)
                },
                reanalyzeDiarization: { meetingID, url, count in
                    try await modelManager.reanalyzeSpeakers(
                        meetingID: meetingID, audio: url, speakerCount: count
                    )
                }
            ),
            gate: RecordingAwareGate(capture: { recording.withLock { $0 } }),
            calendar: CalendarService(),
            clock: clock,
            diagnostics: diagnostics,
            settingsProvider: { [snapshot = settingsSnapshot] in snapshot.withLock { $0 } },
            onProgress: { [weak relay] progress in
                Task { @MainActor in relay?.runtimeForCallbacks?.apply(progress) }
            },
            onFailure: { [weak relay] meetingID, failure in
                Task { @MainActor in
                    relay?.runtimeForCallbacks?.handleProcessingFailure(meetingID, failure)
                }
            },
            onSummaryRewritten: { [weak relay] meetingID in
                Task { @MainActor in
                    relay?.runtimeForCallbacks?.reportMeetingsChanged()
                    relay?.runtimeForCallbacks?.onProcessingUpdate?(meetingID)
                }
            },
            onSummaryFailure: { [weak relay] meetingID, error in
                Task { @MainActor in
                    guard let runtime = relay?.runtimeForCallbacks, runtime.settings.showNotifications
                    else { return }
                    runtime.postSummaryProblem(error, meetingID: meetingID)
                }
            },
            onSummaryRewriting: { [weak relay] meetingID, running in
                Task { @MainActor in
                    guard let runtime = relay?.runtimeForCallbacks else { return }
                    if running {
                        runtime.summariesBeingWritten.insert(meetingID)
                    } else {
                        runtime.summariesBeingWritten.remove(meetingID)
                    }
                }
            },
            onAudioArchived: { [weak relay] meetingID in
                Task { @MainActor in relay?.runtimeForCallbacks?.onProcessingUpdate?(meetingID) }
            },
            summaryBackups: settingsDirectory.appendingPathComponent("Backups", isDirectory: true)
        )
        relay.connect(runtime: self)
        seedStatus(from: loaded)
        if let layout = diagnostics.layout {
            configureReports(layout: layout, transport: reportTransport, secrets: deletionSecrets)
        }
    }

    /// The sender and the scheduler, over this log's folder. The scheduler
    /// reads the setting from the snapshot, asks the main actor whether Pipit
    /// is busy, and asks the monitor about the network.
    private func configureReports(
        layout: DiagnosticLayout, transport: (any DiagnosticReportTransport)?,
        secrets: (any DiagnosticDeletionSecrets)?
    ) {
        let sender = DiagnosticReportSender(
            layout: layout,
            transport: transport ?? DiagnosticReportClient(configuration: .standard()),
            secrets: secrets ?? KeychainDeletionSecrets(),
            diagnostics: diagnostics
        )
        let monitor = DiagnosticNetworkMonitor()
        let snapshot = settingsSnapshot
        reports = sender
        networkMonitor = monitor
        sharing = DiagnosticSharingScheduler(
            sender: sender,
            layout: layout,
            isEnabled: { snapshot.withLock { $0.sharesDiagnosticsAutomatically } },
            isBusy: { [relay] in await relay.runtimeForCallbacks?.isBusyForDiagnostics ?? true },
            network: { monitor.condition }
        )
    }

    /// What the add-on last reported, carried into the status before detection
    /// has polled once. Sparkle reports the relaunch after an update the moment
    /// the updater starts, and the update window's second step reads this.
    private func seedStatus(from settings: AppSettings) {
        status.firefoxSensorHasConnected = settings.firefoxSensorHasConnected
        status.safariSensorHasConnected = settings.safariSensorHasConnected
        status.firefoxAddOnProtocol = settings.firefoxAddOnProtocol
        status.firefoxAddOnVersion = settings.firefoxAddOnVersion
    }

    public func observeStatus(_ handler: @escaping @MainActor @Sendable () -> Void) {
        onStatusChange = handler
    }

    // MARK: - lifecycle

    public func start() {
        launchedAt = clock.monotonicSeconds
        diagnostics.record(.appLaunched(DiagnosticEnvironment.current()))
        beginLaunchDiagnostics()
        startReportDelivery()
        notifications.registerCategories()
        installNativeMessagingHost()
        // A job killed mid-export leaves a partial track behind. Nothing ever
        // swept it, so it accumulated once per interrupted meeting.
        ProcessingScratch(root: ProcessingScratch.defaultRoot()).pruneIncomplete()
        permissionWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.recheckPermissions()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        powerObserver = PowerEventObserver(
            onWake: { [weak self] in
                Task { @MainActor in self?.captureEngine.noteSystemWake() }
            },
            onSleep: {}
        )
        // The recovery scan runs before detection, so a meeting that starts
        // during launch can never be scanned as an interrupted one and finalised
        // underneath itself. Resuming the processing of what it found runs
        // after, because that can take minutes and detection must be watching
        // before it does.
        Task { @MainActor in
            // The first touch of the Documents folder. On a build macOS has
            // not seen before, that raises the Documents consent prompt, and
            // the call blocks until it is answered. Off the main thread, so
            // the menu bar item and Setup appear while the prompt waits:
            // measured, the whole application sat invisible for two minutes
            // behind a prompt the person had not noticed.
            _ = await Task.detached { [repository] in repository.meetingDirectories() }.value
            onStatusChange?()
            // Read once now, in the background, so the first time the meetings
            // window opens it already has a list to draw.
            Task { @MainActor in _ = await self.meetingRows(priority: .utility) }
            await recover()
            detectionEngine.start()
            await ensureLocalUserIdentity()
            await backfillLocalUserOccurrences()
            await refreshLocalModelState()
            // Not during setup: picking an engine there is the consent for its
            // download, and a relaunch before it finishes must keep the pick.
            if settings.hasCompletedOnboarding {
                fallBackFromMissingTranscriptionModel()
                fallBackFromMissingLiveEngine()
            }
            Task {
                await installSpeakerSeparationAfterUpdate()
                await updateOutdatedModels()
            }
            // A compile the app quit during is started again, so the first
            // meeting does not wait on it.
            await models?.resumeNemotronPreparation()
            await consolidateVoiceTwins()
            await pruneVoiceMemory()
            // Before the rest is resumed: a trim that stopped part way has cut
            // audio under the old record until this finishes it.
            await pipeline.finishInterruptedTrims(backups: backupsDirectory)
            await pipeline.resumeInterrupted()
            reportMeetingsChanged()
            // After resume, so a meeting that was mid-pipeline is finished
            // before its storage is compacted. Runs through the pipeline's own
            // slot, so it pauses while anything records.
            await pipeline.compactPending()
            startRemovingDiagnosticFiles()
            // A meeting that reached complete and was still compacting when the
            // app quit never re-enters `process`, so this is the only pass that
            // gives its folder the title enrichment produced.
            await pipeline.settleFolderNames()
            // After the renames, so each part lands in the folder under its
            // final name. Also moves conversations linked before their parts
            // were kept inside them.
            if await pipeline.tidyConversationFolders() > 0 {
                await pipeline.rerenderConversations()
            }
            reportMeetingsChanged()
            // Last, because each rewrite is a request and the launch work above
            // is what the person is waiting on.
            await pipeline.payLaunchSummaryRewrites()
            reportMeetingsChanged()
        }
    }

    public func stop() {
        permissionWatch?.cancel()
        permissionWatch = nil
        sharingLoop?.cancel()
        sharingLoop = nil
        diagnosticFilesLoop?.cancel()
        diagnosticFilesLoop = nil
        networkMonitor?.stop()
        detectionEngine.stop()
        if status.hasActiveSession { stopRecording(reason: "app_quit") }
    }

    /// Writes this launch's record and classifies how the previous launch
    /// ended, off the main thread: it reads the crash reports folder, and the
    /// rescan for a late report waits two minutes.
    private func beginLaunchDiagnostics() {
        guard let layout = diagnostics.layout else { return }
        let launch = LaunchDiagnostics(layout: layout)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        let record = LaunchDiagnostics.record(launch: diagnostics.launch, version: version, now: Date())
        launchDiagnostics = launch
        // The relay holds the runtime weakly, so holding the relay for the two
        // minutes the rescan waits keeps nothing alive.
        Task.detached(priority: .utility) { [diagnostics, relay] in
            await launch.begin(
                record, diagnostics: diagnostics, now: { Date() },
                classified: { classification, previous in
                    await relay.runtimeForCallbacks?.handlePreviousExit(classification, previous: previous)
                }
            )
        }
    }

    /// Watches the network and starts the scheduler's looks. The first comes
    /// minutes after launch, so sending never competes with starting up.
    private func startReportDelivery() {
        guard let reports, let sharing else { return }
        networkMonitor?.start()
        Task.detached(priority: .utility) { await reports.removeStrays() }
        sharingLoop = sharing.run()
    }

    /// Follows the automatic sharing switch: on starts its clock, off removes
    /// the automatic reports still queued.
    private func automaticSharingDidChange(to isOn: Bool) {
        guard let sharing else { return }
        let previous = sharingChange
        sharingChange = Task.detached(priority: .utility) {
            await previous?.value
            if isOn {
                await sharing.enable()
            } else {
                await sharing.disable()
            }
        }
    }

    /// Records a clean exit, marks this launch's record clean, and writes out
    /// everything still queued. Called last, after the recording has been
    /// finalised, and bounded so a slow disk cannot hold up quitting.
    public func finishDiagnostics() {
        diagnostics.record(.appTerminated)
        launchDiagnostics?.finish(launch: diagnostics.launch)
        diagnostics.flush(timeout: 2)
    }

    /// Stops and waits for the recording to be finalised.
    ///
    /// `stop()` only enqueues the work, and at quit the main run loop stops
    /// before it runs, which leaves the last segment open and the meeting stuck
    /// in `recording` until the next launch recovers it. Quitting awaits this.
    public func stopAndWait() async {
        stop()
        await workChain?.value
    }

    /// Chains main-actor work so updates apply in the order they were produced.
    ///
    /// For short state updates only. Quitting waits on this chain, and a
    /// capture action queued behind a multi-minute processing job would mean the
    /// meeting that just started is never armed. Long work goes through
    /// `runProcessing`.
    func enqueue(_ body: @escaping @MainActor @Sendable () async -> Void) {
        let previous = workChain
        workChain = Task { @MainActor in
            await previous?.value
            await body()
        }
    }

    /// Runs pipeline work that can take minutes, off the ordered chain.
    ///
    /// The pipeline is an actor, so its own calls still serialise against each
    /// other; what this avoids is holding capture lifecycle actions and quit
    /// behind a job that is waiting out a live recording.
    func runProcessing(_ body: @escaping @MainActor @Sendable () async -> Void) {
        Task { @MainActor in await body() }
    }

    /// Adopts anything a crash left behind, before detection can see it.
    private func recover() async {
        // Folders written by an earlier build move to the raw/ layout first, so
        // recovery and processing only ever see one layout. Renames only.
        let migration = repository.migrateLayouts()
        if migration.migrated > 0 || migration.failed > 0 {
            Log.app.notice(
                "layout migration: \(migration.migrated) moved, \(migration.failed) failed"
            )
        }
        let scanner = RecoveryScanner(
            repository: repository, inspector: AudioFileInspector(), clock: clock
        )
        let report = scanner.scan()
        for recovered in report.recovered {
            // The identifier embeds the meeting title, so it stays private.
            Log.app.notice(
                "recovered an interrupted meeting: \(recovered.adoptedSegments) crash tails, \(Int(recovered.recoveredSeconds))s"
            )
        }
        reportMeetingsChanged()
    }

    private func installNativeMessagingHost() {
        guard let hostBinary = NativeMessagingInstaller.bundledHostURL() else {
            Log.app.notice("native messaging host binary not found in the bundle")
            return
        }
        let installer = NativeMessagingInstaller()
        do {
            _ = try installer.install(hostBinary: hostBinary)
        } catch {
            Log.app.error("host install failed: \(logSafeDescription(error), privacy: .public)")
        }
        if let chromeAddOn = NativeMessagingInstaller.bundledChromeAddOnURL() {
            installer.installChromeAddOn(from: chromeAddOn, onlyIfPresent: true)
        }
    }

    // MARK: - detection

    /// Reads Firefox's add-on list because the person asked, and keeps whether
    /// macOS allowed it so the read never runs unasked.
    @discardableResult
    public func checkFirefoxProfile() -> FirefoxProfile.Probe {
        let probe = FirefoxProfile.probe()
        var updated = settings
        updated.firefoxProfileAccess = FirefoxProfileAccess.recorded(from: probe)
        if updated.firefoxProfileAccess != settings.firefoxProfileAccess { update(settings: updated) }
        firefoxProfileRead = (clock.monotonicSeconds, probe)
        let inProfile = status.sensorConnection.isLoaded || probe == .installed
        if status.firefoxAddOnInProfile != inProfile {
            status.firefoxAddOnInProfile = inProfile
            // The menu bar's badge reads this. Detection notifies only on a
            // change, and by its next poll this one is no longer a change.
            onStatusChange?()
        }
        Log.app.info("firefox profile check: \(String(describing: probe), privacy: .public)")
        return probe
    }

    /// Firefox's add-on list, read again only once the last read is stale.
    private func firefoxProfileProbe() -> FirefoxProfile.Probe {
        let now = clock.monotonicSeconds
        if let read = firefoxProfileRead, now - read.at < Self.firefoxProfileReadInterval { return read.probe }
        let probe = FirefoxProfile.probe()
        firefoxProfileRead = (now, probe)
        return probe
    }

    func detectionDidUpdate(_ snapshot: DetectionSnapshot) {
        // Detection reports on every poll, and almost every report changes
        // nothing. The menu bar, the Dock and every open window redraw from
        // `onStatusChange` and from observing `status`, so both are touched
        // only when something did change.
        let before = status
        var next = status
        next.sensorConnection = snapshot.browserSensor
        next.browserSensors = snapshot.browserSensors
        next.browserHellos = snapshot.sensorHellos
        next.isFirefoxRunning = BrowserPresence.isRunning(.firefox)
        // A live connection is proof enough. The profile is read only when
        // nothing is talking and the person has allowed the read, which they
        // do once on the Firefox page. Reading it here unasked raised the
        // macOS "access data from other apps" prompt seconds after first
        // launch, before setup had said a word about Firefox.
        next.firefoxAddOnInProfile =
            snapshot.browserSensor.isLoaded
            || (settings.firefoxProfileAccess == .allowed && firefoxProfileProbe() == .installed)
        next.isAwaitingAddOnReconnect = RuntimeStatus.isAwaitingAddOnReconnect(
            hasConnected: settings.firefoxSensorHasConnected,
            isLoaded: snapshot.browserSensor.isLoaded,
            secondsSinceLaunch: launchedAt.map { clock.monotonicSeconds - $0 } ?? .infinity
        )
        if next != status { status = next }
        // The latch is written once, the first time the add-on ever reports.
        // From then on a silent sensor is a dropped add-on rather than one that
        // was never installed.
        if snapshot.browserSensor.isLoaded, !settings.firefoxSensorHasConnected {
            var updated = settings
            updated.firefoxSensorHasConnected = true
            update(settings: updated)
        }
        if snapshot.browserSensors[.safari]?.isLoaded == true, !settings.safariSensorHasConnected {
            var updated = settings
            updated.safariSensorHasConnected = true
            update(settings: updated)
        }
        // What the add-on said about itself is kept the same way, so the
        // launch after an app update knows whether the add-on is behind
        // before the add-on has called back.
        if let hello = snapshot.sensorHello {
            let reported = hello.protocolVersion ?? SensorProtocol.unnumbered
            if settings.firefoxAddOnProtocol != reported || settings.firefoxAddOnVersion != hello.extensionVersion {
                var updated = settings
                updated.firefoxAddOnProtocol = reported
                updated.firefoxAddOnVersion = hello.extensionVersion
                update(settings: updated)
            }
        }
        next = status
        next.firefoxSensorHasConnected = settings.firefoxSensorHasConnected
        next.safariSensorHasConnected = settings.safariSensorHasConnected
        next.firefoxAddOnProtocol = settings.firefoxAddOnProtocol
        next.firefoxAddOnVersion = settings.firefoxAddOnVersion
        next.slackState = snapshot.slackState
        if next != status { status = next }
        if let reading = snapshot.roster { recordSensorReading(reading) }

        // Unsupported calls arrive as ordinary evidence rather than a one-shot
        // event, so the session lifecycle governs them like any other provider.
        let actions = sessionController.update(
            evidence: snapshot.evidence, now: clock.monotonicSeconds, wallClock: clock.now
        )
        syncStatusFromSession(notify: false)
        if status != before { onStatusChange?() }
        guard !actions.isEmpty else { return }
        enqueue { [weak self] in await self?.perform(actions) }
    }

    func captureHealthDidUpdate(_ snapshot: CaptureHealthSnapshot) {
        // A stale snapshot must not overwrite the terminal one from stop().
        guard status.isRecording || snapshot.isWritingToDisk == false else { return }
        status.health = snapshot
        onStatusChange?()
    }

    func captureDidWarn(_ warning: CaptureWarning) {
        // Keyed by case. The engine already raises each of its own once, and
        // the preflight below goes through here as well.
        guard !sessionWarnings.contains(where: { $0.dedupKey == warning.dedupKey }) else { return }
        sessionWarnings.append(warning)
        diagnostics.record(.captureWarning(code: .word(warning.dedupKey)), session: diagnosticSession)
        status.lastWarning = warning
        if settings.showNotifications { notifications.captureProblem(warning) }
        onStatusChange?()
    }

    // MARK: - manual commands

    public func startManualRecording() {
        var titles = TitleCandidates(
            timestampFallback: MeetingRepository.timestampTitle(startedAt: clock.now, source: .manual)
        )
        titles.window = nil
        let actions = sessionController.startManual(
            source: .manual, scope: .anyApplication, titles: titles,
            now: clock.monotonicSeconds, wallClock: clock.now
        )
        syncStatusFromSession()
        enqueue { [weak self] in await self?.perform(actions) }
    }

    public func startInPersonRecording() {
        let titles = TitleCandidates(
            timestampFallback: MeetingRepository.timestampTitle(startedAt: clock.now, source: .inPerson)
        )
        let actions = sessionController.startManual(
            source: .inPerson, scope: .bundlePrefixes([]), titles: titles,
            now: clock.monotonicSeconds, wallClock: clock.now
        )
        syncStatusFromSession()
        enqueue { [weak self] in await self?.perform(actions) }
    }

    public func stopRecording(reason: String = "user_stopped") {
        let actions = sessionController.stop(reason: reason, now: clock.monotonicSeconds)
        syncStatusFromSession()
        enqueue { [weak self] in await self?.perform(actions) }
    }

    /// Starts the live transcript for a recording that just reached disk, when
    /// the setting is on.
    private func startLiveTranscript(meetingID: String, title: String) {
        live.begin(title: title, meetingID: meetingID)
        live.localUserName = settings.localUserName
        live.saveNote = { [weak self] text in self?.addNote(text) }
        guard settings.live.isEnabled else {
            live.setState(.off)
            return
        }
        let session = LiveTranscriptSession(
            meetingID: meetingID, engine: settings.live.engine,
            wording: settings.processing.localTranscriptWording, models: models,
            speakers: speakers, speakerSettings: settings.processing.speakers,
            scratch: ProcessingScratch.defaultRoot().appendingPathComponent(
                "live-" + MeetingArchiveLayout.slugify(meetingID, maxLength: 96), isDirectory: true
            ),
            model: live
        )
        liveSession = session
        captureEngine.setLiveAudioQueue(session.queue)
        Task { await session.start() }
        if settings.live.opensWithRecording { live.onOpenRequest?() }
    }

    /// Detaches the live transcript and lets it settle on its own. Not
    /// awaited: a live engine waiting behind another meeting's processing for
    /// the speech model must not hold up the end of this one.
    private func stopLiveTranscript() {
        captureEngine.setLiveAudioQueue(nil)
        guard let session = liveSession else { return }
        liveSession = nil
        Task { await session.stop() }
    }

    public func addNote(_ text: String) {
        captureEngine.addMarker(text)
        guard let meeting = currentMeeting else { return }
        do {
            try meeting.store.appendNote(text, at: clock.now)
        } catch {
            Log.app.error("note not saved: \(logSafeDescription(error), privacy: .public)")
        }
    }

    public func resolveProvisional(keep: Bool) {
        guard provisionalPrompt != nil else { return }
        provisionalPrompt = nil
        let actions = sessionController.resolveProvisional(
            keep: keep, reason: keep ? "kept" : "user_discarded", now: clock.monotonicSeconds
        )
        syncStatusFromSession()
        enqueue { [weak self] in await self?.perform(actions) }
    }

    public func alwaysRecord(applicationBundleID: String) {
        let application = MicrophoneIgnoreList.applicationIdentifier(for: applicationBundleID)
        var updated = settings
        if !updated.alwaysRecordApplications.contains(application) {
            updated.alwaysRecordApplications.append(application)
        }
        updated.neverRecordApplications.removeAll { $0 == application }
        update(settings: updated)
    }

    public func neverRecord(applicationBundleID: String) {
        // The prompt names the process that opened the microphone, which for an
        // Electron application is one of several helpers. The user answered about
        // the application, so that is what is stored.
        let application = MicrophoneIgnoreList.applicationIdentifier(for: applicationBundleID)
        var updated = settings
        if !updated.neverRecordApplications.contains(application) {
            updated.neverRecordApplications.append(application)
        }
        updated.alwaysRecordApplications.removeAll { $0 == application }
        update(settings: updated)
    }

    public func setDetectionPaused(_ paused: Bool) {
        var updated = settings
        updated.providers.detectionPaused = paused
        update(settings: updated)
    }

    public func update(settings newSettings: AppSettings) {
        var newSettings = newSettings
        // Speakers follow the words: settings carry one knob, and any stale
        // pairing a previous build stored normalizes on the next save.
        newSettings.coupleDiarization()
        let rootChanged = newSettings.storageRootPath != settings.storageRootPath
        let summaryModelChanged =
            newSettings.models.metadata != settings.models.metadata
            || newSettings.models.metadataProvider != settings.models.metadataProvider
        let sharingChanged = newSettings.sharesDiagnosticsAutomatically != settings.sharesDiagnosticsAutomatically
        settings = newSettings
        settingsSnapshot.withLock { $0 = newSettings }
        // The last list read belongs to the old folder, and a window opened
        // from it would choose a meeting that is not there.
        if rootChanged { lastMeetingRows = nil }
        live.localUserName = newSettings.localUserName
        // A model that refused a rewrite may accept it from another one.
        if summaryModelChanged, let pipeline { Task { await pipeline.clearGivenUpSummaryRewrites() } }
        if sharingChanged { automaticSharingDidChange(to: newSettings.sharesDiagnosticsAutomatically) }
        do {
            try settingsStore.save(newSettings)
        } catch {
            Log.app.error("settings not saved: \(logSafeDescription(error), privacy: .public)")
        }
        // A newly chosen root can be a restored archive in the old layout, and
        // only launch ran the migration until now. Without this, every read of
        // an unmigrated meeting's transcript or speaker map misses until the
        // next relaunch.
        if rootChanged {
            let migration = repository.migrateLayouts()
            if migration.migrated > 0 || migration.failed > 0 {
                Log.app.notice(
                    "layout migration on root change: \(migration.migrated) moved, \(migration.failed) failed"
                )
            }
        }
        sessionController.policies = newSettings.providers
        // Read on every poll, so a shorter wait chosen mid-call applies to the
        // call in progress.
        sessionController.configuration = newSettings.sessionConfiguration
        detectionEngine.updateGenericConfiguration(newSettings.genericDetectorConfiguration)
        detectionEngine.updateLocalUserName(newSettings.localUserName)
        status.detectionPaused = newSettings.providers.detectionPaused
        // A different model choice changes which units count as installed. On
        // the ordered chain rather than a bare task: two quick changes as
        // unordered tasks could land the older set last, leaving the manager
        // judging itself against an engine nobody chose. The Cloud tab's custom
        // model field is the one control that changes the required set and
        // starts no download, so this write is what keeps it right.
        if let models {
            let units = LocalModelUnit.required(for: newSettings)
            enqueue { await models.setRequired(units) }
        }
        onStatusChange?()
    }

    // MARK: - import

    /// Imports an existing recording. The original is copied in and left untouched.
    public func importRecording(from url: URL) async throws -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        // What the recorder said, before what the copy said. A file that
        // arrived by AirDrop, download or a drag off a phone has today's
        // creation date and last month's audio, and an archive sorted by date
        // is only useful if the date is the recording's.
        let recorded = RecordedDatePolicy.choose(
            metadata: await MediaCreationDateReader().creationDate(of: url),
            filename: RecordedDatePolicy.dateInFilename(url.lastPathComponent),
            fileCreated: attributes?[.creationDate] as? Date,
            now: clock.now
        )
        let started = recorded.date
        Log.app.info(
            "imported recording dated \(recorded.source.rawValue, privacy: .public)"
        )
        var titles = TitleCandidates(
            timestampFallback: MeetingRepository.timestampTitle(startedAt: started, source: .imported)
        )
        titles.filename = url.deletingPathExtension().lastPathComponent
        let created = try repository.createMeeting(
            source: .imported, provider: .unknown, startedAt: started,
            titles: titles, diagnosticFiles: diagnosticFilePlacement, now: clock.now
        )
        // Decoding, transcoding and copying the original are file-bound work, and
        // this runtime is on the main actor, so it runs off it.
        let importer = AudioImporter(segmentSeconds: settings.segmentSeconds, clock: clock)
        let store = created.store
        let meetingIdentifier = created.metadata.id
        let session = DiagnosticSessionID()
        diagnostics.record(
            .sessionStarted(source: .imported, trigger: .imported, segmentSeconds: settings.segmentSeconds),
            session: session
        )
        let result: AudioImporter.Result
        do {
            result = try await Task.detached(priority: .userInitiated) {
                try importer.import(source: url, into: store, meetingID: meetingIdentifier, session: session)
            }.value
            diagnostics.record(
                .sessionStopped(trigger: .auto, seconds: result.durationSeconds, segments: result.segmentCount),
                session: session
            )
        } catch {
            diagnostics.record(.sessionStopped(trigger: .error, seconds: 0, segments: 0), session: session)
            diagnostics.record(
                .processingStageFailed(
                    stage: .finalizing, attempt: 1, code: DiagnosticCode(describing: error), retryable: false
                ),
                session: session
            )
            // The directory stays. The copy of the original and the manifest
            // are the record of what happened. Marking it failed is what keeps
            // recovery off it, which would otherwise adopt a meeting still in
            // `recording` at the next launch and present a partial import as an
            // interrupted call.
            markImportFailed(metadata: created.metadata, store: created.store, error: error)
            throw error
        }

        var metadata = created.metadata
        metadata.durationSeconds = result.durationSeconds
        metadata.endedAt = started.addingTimeInterval(result.durationSeconds)
        metadata.importedOriginalFilename = result.originalFilename
        metadata.recordedDateSource = recorded.source
        metadata.runs = [
            RecordingRun(
                id: "run-001", startedAt: metadata.startedAt, endedAt: metadata.endedAt,
                durationSeconds: result.durationSeconds
            )
        ]
        metadata.processing.advance(to: .finalizing, at: clock.now)
        metadata.processing.advance(to: .audioSafe, at: clock.now)
        try created.store.writeMetadata(metadata)

        reportMeetingsChanged()
        let meetingID = metadata.id
        Task { await pipeline.process(meetingID: meetingID) }
        return meetingID
    }

    /// Records why an import stopped, on the meeting the import created.
    private func markImportFailed(
        metadata: MeetingMetadata, store: MeetingStore, error: any Error
    ) {
        var metadata = metadata
        let failure = ProcessingPipeline.processingError(from: error)
        metadata.processing.recordFailure(
            ProcessingFailure(
                stage: .finalizing,
                message: failure.userMessage,
                isRetryable: false,
                occurredAt: clock.now,
                code: DiagnosticCode(describing: error),
                // Neither is started again by the launch sweep: the file has
                // to be imported again.
                cause: .sameResultEachTime
            ),
            at: clock.now
        )
        do {
            try store.writeMetadata(metadata)
        } catch {
            Log.app.error(
                "failed import not marked: \(logSafeDescription(error), privacy: .public)"
            )
        }
        reportMeetingsChanged()
    }

    // MARK: - meeting actions

    /// Transport-level state of the browser sensor, including connections refused
    /// because the peer was not Pipit's own relay.
    public var sensorStatus: BrowserSensorServer.Status? {
        detectionEngine.sensorStatus
    }

    /// Tells the menu that something about the meetings changed.
    ///
    /// This used to list the archive into a `recentMeetings` property first,
    /// on the main actor, after every change. Nothing read that list, and at
    /// two thousand meetings each listing was a tenth of a second.
    public func reportMeetingsChanged() {
        onStatusChange?()
    }

    public func retryProcessing(meetingID: String) {
        runProcessing { [weak self] in
            guard let self else { return }
            do {
                try await pipeline.retry(meetingID: meetingID)
            } catch {
                recordRetryRefusal(meetingID: meetingID, error: error)
                onProcessingUpdate?(meetingID)
            }
            reportMeetingsChanged()
        }
    }

    /// Puts a refused retry where the user reads it, on the meeting's own
    /// failure line under the Retry button. The meeting stays failed.
    private func recordRetryRefusal(meetingID: String, error: any Error) {
        let failure = ProcessingPipeline.processingError(from: error)
        Log.app.error("retry refused: \(logSafeDescription(error), privacy: .public)")
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            return
        }
        var metadata = found.metadata
        metadata.processing.recordFailure(
            ProcessingFailure(
                stage: metadata.processing.failedStage ?? .finalizing,
                message: failure.userMessage,
                isRetryable: false,
                occurredAt: clock.now,
                code: DiagnosticCode(describing: error),
                // Neither is started again by the launch sweep: the file has
                // to be imported again.
                cause: .sameResultEachTime
            ),
            at: clock.now
        )
        do {
            try found.store.writeMetadata(metadata)
        } catch {
            Log.app.error(
                "refused retry not recorded: \(logSafeDescription(error), privacy: .public)"
            )
        }
    }

    /// Writes the summary, notes, description and title a finished meeting
    /// never got, for one recorded before a key was stored.
    public func generateEnrichment(
        meetingID: String, completion: @escaping @Sendable @MainActor () -> Void = {}
    ) {
        runProcessing { [weak self] in
            guard let self else { return completion() }
            do {
                try await pipeline.generateEnrichment(meetingID: meetingID)
            } catch {
                Log.app.error("enrichment failed: \(logSafeDescription(error), privacy: .public)")
            }
            reportMeetingsChanged()
            onProcessingUpdate?(meetingID)
            completion()
        }
    }

    /// Where the separate tracks and raw transcription of recent meetings are,
    /// one folder for each.
    public var diagnosticFilesDirectory: URL {
        applicationSupport.appendingPathComponent("Tracks", isDirectory: true)
    }

    private var diagnosticFilePlacement: DiagnosticFilePlacement {
        settings.diagnosticFileRetention == .always ? .inMeeting : .separately(under: diagnosticFilesDirectory)
    }

    /// Pipit runs for weeks at a time, so files due to go cannot wait for the
    /// next launch, which looks once itself.
    private func startRemovingDiagnosticFiles() {
        diagnosticFilesLoop?.cancel()
        diagnosticFilesLoop = Task { [weak self] in
            while !Task.isCancelled {
                self?.removeUnclaimedDiagnosticFiles()
                try? await Task.sleep(for: .seconds(12 * 3600))
                guard !Task.isCancelled, let pipeline = self?.pipeline else { return }
                await pipeline.compactPending()
            }
        }
    }

    private func removeUnclaimedDiagnosticFiles() {
        let repository = self.repository
        let folder = diagnosticFilesDirectory
        let now = clock.now
        Task.detached(priority: .utility) {
            let removed = repository.removeUnclaimedDiagnosticFiles(under: folder, now: now)
            if removed > 0 {
                Log.storage.info("removed the tracks of \(removed, privacy: .public) deleted meetings")
            }
        }
    }

    /// Where the files a redo replaces are copied first.
    public var backupsDirectory: URL {
        applicationSupport.appendingPathComponent("Backups", isDirectory: true)
    }

    /// Cleans the microphone of each recording again and transcribes it again,
    /// leaving the call audio, the names, the title, notes and summary as they are.
    ///
    /// Takes every recording of a conversation, because a call that dropped and
    /// was rejoined has an echo in each half. A recording that cannot be redone
    /// is skipped, and the first reason is handed to `completion` as a message
    /// for the pane; the rest still run.
    public func redoMicrophone(
        meetingIDs: [String],
        completion: @escaping @Sendable @MainActor (String?) -> Void = { _ in }
    ) {
        runProcessing { [weak self] in
            guard let self else { return completion(nil) }
            var refusal: String?
            for meetingID in meetingIDs {
                do {
                    try await pipeline.redoMicrophone(meetingID: meetingID, backups: backupsDirectory)
                } catch let error as MicrophoneRedoError {
                    refusal = refusal ?? error.message
                } catch {
                    Log.app.error(
                        "microphone redo failed: \(logSafeDescription(error), privacy: .public)"
                    )
                    refusal = refusal ?? "The microphone could not be redone. Nothing was changed."
                }
                onProcessingUpdate?(meetingID)
            }
            reportMeetingsChanged()
            completion(refusal)
        }
    }

    /// Asks the model to name the speakers this meeting never named.
    public func suggestSpeakers(
        meetingID: String, completion: @escaping @Sendable @MainActor () -> Void = {}
    ) {
        runProcessing { [weak self] in
            guard let self else { return completion() }
            do {
                try await pipeline.suggestSpeakers(meetingID: meetingID)
            } catch {
                Log.app.error(
                    "speaker suggestion failed: \(logSafeDescription(error), privacy: .public)"
                )
            }
            onProcessingUpdate?(meetingID)
            completion()
        }
    }

    /// Cuts a finished meeting to the range the person kept and deletes the
    /// rest. The person has confirmed it; nothing here can be undone.
    ///
    /// `completion` runs once the files are cut and the transcript rebuilt,
    /// while processing goes on to write the summary again, so the window is
    /// not held for a model call.
    public func trimMeeting(
        meetingID: String, to range: TrimRange,
        completion: @escaping @Sendable @MainActor (ProcessingPipeline.TrimOutcome) -> Void = { _ in }
    ) {
        runProcessing { [weak self] in
            guard let self else { return }
            _ = await pipeline.trim(meetingID: meetingID, to: range, backups: backupsDirectory) { outcome in
                await MainActor.run {
                    self.reportMeetingsChanged()
                    self.onProcessingUpdate?(meetingID)
                    completion(outcome)
                }
            }
            reportMeetingsChanged()
            onProcessingUpdate?(meetingID)
        }
    }

    /// Re-assembles the transcript from the raw chunks already on disk.
    public func rebuildTranscript(meetingID: String, completion: @escaping @Sendable @MainActor () -> Void = {}) {
        runProcessing { [weak self] in
            guard let self else { return }
            do {
                try await pipeline.rebuildTranscript(meetingID: meetingID)
            } catch {
                Log.app.error("transcript rebuild failed: \(logSafeDescription(error), privacy: .public)")
            }
            completion()
        }
    }

    /// Names a whole cluster.
    ///
    /// A confirmation, so it also enrols the cluster's own vector against that
    /// person once the audio clears the quality gates. That and the microphone
    /// track are the only two things that ever write a voice profile.
    public func assignSpeaker(
        name: String, key: String, meetingID: String, identityID: IdentityID? = nil
    ) {
        assignSpeaker(name: name, keys: [key], meetingID: meetingID, identityID: identityID)
    }

    /// Names every key one person's speech was split across.
    ///
    /// The identity the first key resolves to carries to the rest. Each key
    /// left to resolve on its own promotes its own anonymous voice, so one
    /// person ended up as several profiles holding the same name, and because
    /// their centroids are then near identical the margin gate meant that
    /// person was never recognised again.
    public func assignSpeaker(
        name: String, keys: [String], meetingID: String, identityID: IdentityID? = nil
    ) {
        guard !keys.isEmpty else { return }
        runProcessing { [weak self] in
            guard let self else { return }
            var resolved = identityID
            for key in keys {
                do {
                    let assigned = try await pipeline.applySpeakerName(
                        name, to: key, meetingID: meetingID, identityID: resolved
                    )
                    if resolved == nil { resolved = assigned }
                } catch {
                    Log.app.error("speaker not saved: \(logSafeDescription(error), privacy: .public)")
                }
            }
            onProcessingUpdate?(meetingID)
        }
    }

    /// A human title always wins over every other candidate.
    ///
    /// Returns the folder rename the new title starts, so a caller that draws
    /// the title can read the meeting again once the folder has stopped moving.
    /// A read that crossed the rename resolved the meeting to its old folder
    /// and then found nothing there, and the list went on showing the old title
    /// until the whole archive was read again.
    @discardableResult
    public func saveTitle(_ title: String, meetingID: String) -> Task<Void, Never> {
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            return Task {}
        }
        var rename: Task<Void, Never>?
        do {
            let updated = try found.store.updateMetadata {
                $0.titles.human = title.isEmpty ? nil : title
            }
            // The folder is named for the meeting, so renaming the meeting
            // renames it. Never while a job holds this folder's absolute paths,
            // which the pipeline is the one that knows: re-analysis runs for
            // minutes on a meeting that is already complete, and the panel that
            // starts it holds the title field too.
            if updated.processing.state == .complete || updated.processing.state == .failed,
                currentMeeting?.metadata.id != meetingID
            {
                let processing = pipeline!
                rename = Task {
                    await processing.settleFolderName(meetingID: meetingID)
                    await MainActor.run { self.reportMeetingsChanged() }
                }
            }
        } catch {
            Log.app.error("title not saved: \(logSafeDescription(error), privacy: .public)")
        }
        reportMeetingsChanged()
        return rename ?? Task {}
    }

    /// Takes the generated title as the user's own.
    ///
    /// Written to `titles.human` rather than left where it is, because that is
    /// what accepting means: it now outranks the huddle or calendar name it was
    /// offered against, and it survives a later re-run of enrichment. The folder
    /// follows, through the same path as any rename.
    @discardableResult
    public func acceptTitleSuggestion(meetingID: String) -> Task<Void, Never> {
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true),
            let suggestion = found.metadata.titleSuggestion
        else { return Task {} }
        return saveTitle(suggestion, meetingID: meetingID)
    }

    /// Turns the offer down for good, leaving the generated title on disk.
    public func declineTitleSuggestion(meetingID: String) {
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            return
        }
        do {
            _ = try found.store.updateMetadata { $0.generatedTitleDeclined = true }
        } catch {
            Log.app.error(
                "title suggestion not declined: \(logSafeDescription(error), privacy: .public)"
            )
        }
        reportMeetingsChanged()
    }

    public func saveNotes(_ notes: String, meetingID: String) {
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else { return }
        try? found.store.writeNotes(notes)
    }

    /// Takes a meeting out of the list, or puts it back. Nothing on disk moves.
    ///
    /// Written on the recording the conversation started with, because the list
    /// draws one row for a call that dropped and was rejoined. A flag on the
    /// folded half would hide nothing.
    public func setArchived(_ archived: Bool, meetingIDs: [String]) {
        let at: Date? = archived ? clock.now : nil
        for meetingID in meetingIDs {
            guard let logical = repository.logicalMeeting(id: meetingID) else { continue }
            do {
                _ = try logical.primary.store.updateMetadata { $0.archivedAt = at }
            } catch {
                Log.app.error(
                    "archive state not saved: \(logSafeDescription(error), privacy: .public)"
                )
            }
        }
        // Once, after all of them. The refresh reads a summary for every meeting
        // on disk, and archiving forty selected rows did forty of those reads on
        // the actor that also arms the next recording.
        reportMeetingsChanged()
    }

    /// What became of a meeting the user asked to be rid of, in the words the
    /// window needs to say it.
    public enum MeetingTrashOutcome: Sendable, Equatable {
        case trashed
        /// No meeting with that identifier. The row asking was already stale.
        case notFound
        /// The meeting is being recorded now, so its folder is open for
        /// writing.
        case refusedWhileRecording
        /// A folder would not move, and what is left of the meeting is still in
        /// the archive.
        case folderNotMoved
        /// The archive is on a volume with no Trash, so nothing moved. A
        /// network share and an exFAT disk are both ordinary places to keep it.
        case volumeHasNoTrash
    }

    /// Moves every folder the conversation was recorded in to the Trash,
    /// reading the archive back once at the end.
    ///
    /// The audio goes with them, and so does the way back: a meeting trashed by
    /// mistake is put back from the Finder. Both halves of a rejoined call go.
    /// The row stands for the conversation, and leaving the second half behind
    /// would put a recording in the archive that no row can reach.
    ///
    /// The meeting being recorded right now is refused. Its folder is open for
    /// writing, and moving it under the capture engine loses the audio already
    /// on disk without stopping the recording.
    public func trashMeetings(_ ids: [String]) async -> [String: MeetingTrashOutcome] {
        var outcomes: [String: MeetingTrashOutcome] = [:]
        for id in ids { outcomes[id] = await moveToTrash(id: id) }
        reportMeetingsChanged()
        return outcomes
    }

    private func moveToTrash(id: String) async -> MeetingTrashOutcome {
        guard let logical = repository.logicalMeeting(id: id) else { return .notFound }
        // Continuations first, the recording the conversation started with
        // last. A folder that will not move then leaves a row that can still
        // reach it. Taking the first half out first left the second half in the
        // archive with nothing in the list pointing at it, which is the outcome
        // this whole path exists to prevent.
        let ordered = logical.continuations + [logical.primary]
        let directories = ordered.map(\.store.layout.root)
        if let recording = currentMeeting,
            directories.contains(
                where: { $0.standardizedFileURL == recording.store.layout.root.standardizedFileURL }
            )
        {
            Log.app.notice("refused to trash the meeting being recorded")
            return .refusedWhileRecording
        }
        // Off the main actor. A long meeting is a few hundred megabytes across
        // several hundred files, and this actor is also the one arming the next
        // recording.
        let trash = self.trash
        // The wall clock, not this runtime's own, because it is compared
        // against a creation date the filesystem writes. Taken before the first
        // move, so anything written at that path afterwards is later than it.
        let movedAt = Date()
        let (removed, unsupported) = await Task.detached(priority: .userInitiated) {
            var removed = 0
            for directory in directories {
                do {
                    // A folder that cannot take its tracks along still goes; they
                    // are deleted later as belonging to no meeting.
                    do {
                        try MeetingLayout(root: directory).bringDiagnosticFilesInside()
                    } catch {
                        Log.storage.error(
                            "tracks not trashed with the meeting: \(logSafeDescription(error), privacy: .public)")
                    }
                    try trash(directory)
                } catch {
                    Log.storage.error(
                        "meeting folder not trashed: \(logSafeDescription(error), privacy: .public)"
                    )
                    // Something already moved it, which is the result asked
                    // for.
                    guard FileManager.default.fileExists(atPath: directory.path) else {
                        removed += 1
                        continue
                    }
                    // Stop before the recording the conversation started with.
                    // Its row is the only way back to the folders still here.
                    let error = error as NSError
                    return (
                        removed,
                        error.domain == NSCocoaErrorDomain
                            && error.code == NSFeatureUnsupportedError
                    )
                }
                removed += 1
            }
            return (removed, false)
        }.value
        // A rename can move a folder out from under the path captured above, and
        // a move that misses it reports the path as already gone. The archive is
        // asked again rather than believed.
        var settled = 0
        for recording in ordered.prefix(removed) {
            guard
                repository.findMeeting(
                    id: recording.metadata.id, includingMerged: true
                ) == nil
            else { break }
            settled += 1
        }
        for (index, recording) in ordered.enumerated() {
            let meetingID = recording.metadata.id
            // Still in the archive, so nothing about it is forgotten and its
            // job carries on.
            guard index < settled else { continue }
            // A job that was mid-stage writes its output through AtomicFile,
            // which creates the directories it needs, so a transcription
            // finishing a moment later would put the meeting back in the
            // archive as a row holding nothing. Told after the move rather than
            // before it, because a stage boundary in between then deleted the
            // meeting the user still had.
            let noticed = await pipeline.forget(meetingID: meetingID, movedAt: movedAt)
            if !noticed {
                // A job that ended in the moment between the move and the line
                // above left whatever it wrote, and there is nothing running to
                // notice it. Dated the same way the pipeline dates it, so a
                // folder somebody put back is left where it is.
                RecreatedFolder.discard(
                    at: recording.store.layout.root, writtenAfter: movedAt
                )
            }
            trashedMeetingIDs.insert(meetingID)
            // The voice memory counts meetings by the occurrences it holds, so
            // without this a trashed meeting kept counting towards "heard in 3
            // meetings" for everyone who spoke in it.
            await forgetOccurrences(ofMeeting: meetingID)
            // Nothing draws a progress row for a folder that has left the
            // archive, and the menu bar drew one until the app was relaunched.
            processing.removeValue(forKey: meetingID)
            stepClock.forget(meetingID)
        }
        Log.app.notice(
            "trashed a meeting: \(settled, privacy: .public) of \(ordered.count, privacy: .public) recordings"
        )
        if settled == ordered.count { return .trashed }
        // Only when nothing moved at all. On a rejoined call whose first folder
        // went and whose second did not, the volume plainly has a Trash.
        return unsupported && settled == 0 ? .volumeHasNoTrash : .folderNotMoved
    }

    public func revealInFinder(meetingID: String) {
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([found.store.layout.root])
    }

    // MARK: - action execution

    func perform(_ actions: [SessionAction]) async {
        if !actions.isEmpty {
            // Notice rather than info: these are the session's lifecycle
            // decisions, and they need to survive into `log show`.
            Log.session.notice(
                "actions: \(actions.map(\.logLabel).joined(separator: ", "), privacy: .public)"
            )
        }
        for action in actions {
            switch action {
            case .armCapture(let scope, let capturesRemote):
                // A new session. What the last one raised belongs to it and
                // was written into its meeting when it ended.
                sessionWarnings = []
                // Before anything is opened, because neither device can tell.
                // Without the microphone grant the input engine throws on
                // every build and the meeting is a folder of nothing. Without
                // the system audio grant the tap delivers digital zero and
                // reports healthy, and the call audio is lost with nothing said
                // until the silence detector gives up, minutes in when the
                // person is quiet.
                let microphone = await permissions.status(for: .microphone).state
                let systemAudio =
                    capturesRemote
                    ? await permissions.status(for: .screenRecording).state : .granted
                switch RecordingPreflight.decide(
                    capturesRemote: capturesRemote, microphone: microphone, systemAudio: systemAudio
                ) {
                case .refuse:
                    // Every grant that is missing, so the panel can offer
                    // the one or send the person through Setup for both.
                    var missing: [PermissionKind] = [.microphone]
                    if capturesRemote, systemAudio != .granted { missing.append(.screenRecording) }
                    Log.session.notice(
                        "preflight refused: \(missing.map(\.rawValue).joined(separator: ","), privacy: .public)"
                    )
                    if sessionController.snapshot.isManual {
                        // Given the grant from the panel, the recording the
                        // person asked for starts without a second press.
                        pendingStart = sessionController.snapshot.source
                        pendingStartNeeds = missing
                    }
                    var probed = [PermissionStatus(kind: .microphone, state: microphone)]
                    if capturesRemote {
                        probed.append(PermissionStatus(kind: .screenRecording, state: systemAudio))
                    }
                    permissionsDidChange(probed)
                    raisePermissionNotice(missing: missing)
                    // The rest of the batch would commit a meeting for this
                    // session. Nothing is armed, so nothing is committed.
                    _ = sessionController.stop(
                        reason: "microphone_permission_missing", now: clock.monotonicSeconds
                    )
                    syncStatusFromSession()
                    return
                case .proceed(let warnings):
                    var granted = [PermissionStatus(kind: .microphone, state: microphone)]
                    if capturesRemote {
                        granted.append(PermissionStatus(kind: .screenRecording, state: systemAudio))
                    }
                    permissionsDidChange(granted)
                    if !warnings.isEmpty {
                        Log.session.notice("preflight: system_audio_permission_missing")
                        raisePermissionNotice(missing: [.screenRecording])
                    }
                }
                let session = DiagnosticSessionID()
                diagnosticSession = session
                await captureEngine.arm(scope: scope, capturesRemote: capturesRemote, session: session)
            case .retargetCapture(let scope):
                await captureEngine.retarget(scope: scope)
            case .commitRecording(let request):
                // A commit that fails leaves nothing behind and cancels the rest
                // of the batch, so no "recording started" notice is delivered for
                // a meeting that does not exist.
                guard await commit(request) else { return }
            case .pauseCapture(let reason):
                lastPause = (clock.now, reason)
                await captureEngine.pause(reason: reason)
            case .beginRun(let reason):
                beginRun(reason: reason)
                await captureEngine.resume()
            case .updateEvidence(let evidence):
                applyEvidence(evidence)
            case .discardCapture(let reason):
                await discard(reason: reason)
            case .finishRecording(let reason):
                await finish(reason: reason)
            case .askToKeepProvisional(let bundleIdentifier, let title):
                askToKeep(bundleIdentifier: bundleIdentifier, title: title)
            case .notify(let notice):
                deliver(notice)
            }
        }
    }

    /// Raises the warnings, turns the menu bar icon red, and puts the notice
    /// on screen.
    ///
    /// The warnings are deduplicated per session by `captureDidWarn`.
    /// Whether the window goes up is `PermissionPromptPolicy`: every time
    /// for a manual start, once a minute for a detected call.
    private func raisePermissionNotice(missing: [PermissionKind]) {
        guard let notice = PermissionNotice(missing: missing) else { return }
        for warning in notice.warnings { captureDidWarn(warning) }
        let now = clock.now
        let isManual = sessionController.snapshot.isManual
        guard
            PermissionPromptPolicy.shouldPrompt(
                isManual: isManual, lastPromptedAt: permissionPromptedAt, now: now
            )
        else { return }
        permissionPromptedAt = now
        onPermissionRequired?(notice)
    }

    /// Folds a probe into the picture and redraws the icon from it. Red
    /// while any required grant is known to be missing, plain once every
    /// one is seen. Setup and the panel call this with every poll while they
    /// are open, and the runtime asks on its own every half minute.
    public func permissionsDidChange(_ statuses: [PermissionStatus]) {
        for probe in statuses {
            // Changes only. Setup polls every second while it is open.
            if permissionStates[probe.kind] != probe.state {
                diagnostics.record(
                    .permissionState(
                        permission: DiagnosticEvent.Permission(probe.kind),
                        state: DiagnosticEvent.PermissionGrant(probe.state)
                    ))
            }
            permissionStates[probe.kind] = probe.state
        }
        let ambient = PermissionNotice.missingRequired(in: permissionStates)
        if status.permissionNotice != ambient {
            status.permissionNotice = ambient
            if ambient == nil { permissionPromptedAt = nil }
            onStatusChange?()
        }
        guard let source = pendingStart,
            pendingStartNeeds.allSatisfy({ permissionStates[$0] == .granted })
        else { return }
        pendingStart = nil
        pendingStartNeeds = []
        Log.session.notice("starting the refused \(source.rawValue, privacy: .public) recording after the grant")
        switch source {
        case .inPerson: startInPersonRecording()
        default: startManualRecording()
        }
    }

    /// The person closed the panel without granting. The red icon stays;
    /// the recording is not started behind their back when the grant comes
    /// later.
    public func dismissPermissionNotice() {
        pendingStart = nil
        pendingStartNeeds = []
    }

    public func recheckPermissions() async {
        permissionsDidChange(await permissions.allStatuses())
    }

    @discardableResult
    private func commit(_ request: CommitRequest) async -> Bool {
        var createdDirectory: URL?
        do {
            let created = try repository.createMeeting(
                source: request.source, provider: request.provider,
                startedAt: request.startedAt, titles: request.titles,
                diagnosticFiles: diagnosticFilePlacement, now: clock.now
            )
            createdDirectory = created.store.layout.root
            var metadata = created.metadata
            metadata.providerMeetingID = request.providerMeetingID
            metadata.meetingURL = request.url
            metadata.browser = request.browser
            metadata.applicationBundleID = request.applicationBundleID
            metadata.provisionalDecision = request.isProvisional ? .pending : nil
            metadata.runs = [RecordingRun(id: "run-001", startedAt: request.startedAt)]
            try created.store.writeMetadata(metadata)

            try await captureEngine.commit(
                layout: created.store.layout, meetingID: metadata.id, source: request.source
            )
            currentMeeting = (metadata, created.store)
            // The last meeting may have ended while paused.
            lastPause = nil
            sensorRecorder = SensorRecorder(anchorMonotonic: clock.monotonicSeconds)
            startLiveTranscript(meetingID: metadata.id, title: metadata.displayTitle)
            diagnostics.record(
                .sessionStarted(
                    source: request.source, trigger: Self.startTrigger(for: request.source),
                    segmentSeconds: settings.segmentSeconds
                ),
                session: diagnosticSession
            )
            reportMeetingsChanged()
            return true
        } catch {
            Log.app.error("commit failed: \(logSafeDescription(error), privacy: .public)")
            await captureEngine.discardArmed()
            // A half-created meeting must not be left for recovery to adopt.
            if let createdDirectory {
                try? MeetingLayout(root: createdDirectory).removeDiagnosticFiles()
                try? FileManager.default.removeItem(at: createdDirectory)
            }
            currentMeeting = nil
            sensorRecorder = nil
            _ = sessionController.stop(reason: "commit_failed", now: clock.monotonicSeconds)
            syncStatusFromSession()
            reportMeetingsChanged()
            return false
        }
    }

    /// Folds one reading of the meeting client into this recording's timeline.
    ///
    /// Silently ignored when nothing is being recorded, which is most of the
    /// time. The sensor never decides that a meeting is happening; it only
    /// describes one that already is.
    private func recordSensorReading(_ reading: SensorReading) {
        // Only readings about the meeting being recorded. A room conversation
        // recorded in person while a colleague sits in a Meet call on the same
        // Mac would otherwise take the Meet roster as its own: the remote track's two
        // names on the room's voices, and the room re-clustered down to two.
        guard let meeting = currentMeeting, meeting.metadata.provider == reading.provider else {
            return
        }
        // Two browser tabs report the same provider, so the provider alone
        // cannot tell the call being recorded from one the user forgot to leave.
        // Where both sides know the call's own identifier, they have to agree.
        if let reported = reading.meetingID, let recorded = meeting.metadata.providerMeetingID,
            reported != recorded
        {
            return
        }
        sensorRecorder?.record(reading)
    }

    /// Writes what the meeting client said, once, at the end of the recording.
    ///
    /// Never throws into the caller. A sensor that produced nothing usable must
    /// not cost anyone their recording, which is the same rule the browser
    /// extension already follows.
    private func writeSensors(store: MeetingStore, timeline: RecordingTimeline) {
        guard var recorder = sensorRecorder else { return }
        sensorRecorder = nil
        guard let raw = recorder.finish(on: timeline) else { return }
        guard !raw.participants.isEmpty else { return }
        do {
            try store.writeRawSensors(raw)
            Log.app.info(
                """
                sensors written source=\(raw.source, privacy: .public) \
                people=\(raw.participants.count, privacy: .public) \
                turns=\(raw.turns.count, privacy: .public) \
                cutAtCallAudioGap=\(timeline.firstGapHostTime(track: .remote) != nil, privacy: .public)
                """
            )
        } catch {
            Log.app.error("sensor write failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    private func beginRun(reason: String) {
        guard let meeting = currentMeeting else { return }
        captureEngine.addMarker("run:\(reason)")
        diagnostics.record(
            .sessionStarted(
                source: meeting.metadata.source, trigger: .reconnect, segmentSeconds: settings.segmentSeconds
            ),
            session: diagnosticSession
        )
        // The run before this one is closed here and not at the pause. A meeting
        // that ends or is killed while paused has no next run, and its last run
        // ends with the meeting.
        let recordedSeconds = (try? meeting.store.readTimeline())?.duration ?? 0
        let pause = lastPause ?? (at: clock.now, reason: reason)
        lastPause = nil
        let updated = try? meeting.store.updateMetadata { metadata in
            metadata.closeLastRun(at: pause.at, recordedSeconds: recordedSeconds, reason: pause.reason)
            let index = metadata.runs.count + 1
            metadata.runs.append(
                RecordingRun(
                    id: String(format: "run-%03d", index), startedAt: self.clock.now
                ))
        }
        if let updated { currentMeeting = (updated, meeting.store) }
    }

    private func applyEvidence(_ evidence: ProviderEvidence) {
        guard let meeting = currentMeeting else { return }
        let updated = try? meeting.store.updateMetadata { metadata in
            metadata.titles.applyProvider(title: evidence.title, origin: evidence.titleOrigin)
            if let meetingID = evidence.meetingID { metadata.providerMeetingID = meetingID }
            if let url = evidence.url { metadata.meetingURL = url }
            if let tabs = evidence.otherAudibleTabs, tabs > 0 { metadata.hadOtherAudibleTabs = true }
        }
        if let updated { currentMeeting = (updated, meeting.store) }
    }

    private func discard(reason: String) async {
        sessionWarnings = []
        stopLiveTranscript()
        await captureEngine.discardArmed()
        if let meeting = currentMeeting {
            let snapshot = await captureEngine.stop(reason: reason)
            diagnostics.record(
                .sessionStopped(
                    trigger: Self.stopTrigger(for: reason),
                    seconds: max(snapshot.micSeconds, snapshot.remoteSeconds), segments: 0
                ),
                session: diagnosticSession
            )
            // A provisional recording the user declined leaves nothing behind.
            try? meeting.store.layout.removeDiagnosticFiles()
            try? FileManager.default.removeItem(at: meeting.store.layout.root)
            currentMeeting = nil
            sensorRecorder = nil
            reportMeetingsChanged()
        }
        provisionalPrompt = nil
    }

    private func finish(reason: String) async {
        let snapshot = await captureEngine.stop(reason: reason)
        stopLiveTranscript()
        provisionalPrompt = nil
        guard let meeting = currentMeeting else {
            sensorRecorder = nil
            return
        }
        currentMeeting = nil
        defer { sensorRecorder = nil }
        let session = diagnosticSession
        var stopRecorded = false

        do {
            let timeline = try meeting.store.readTimeline()
            stopRecorded = true
            diagnostics.record(
                .sessionStopped(
                    trigger: Self.stopTrigger(for: reason), seconds: timeline.duration,
                    segments: timeline.segments.count
                ),
                session: session
            )
            writeSensors(store: meeting.store, timeline: timeline)
            let updated = try meeting.store.updateMetadata { metadata in
                metadata.endedAt = self.clock.now
                metadata.durationSeconds = timeline.duration
                metadata.provisionalDecision =
                    metadata.provisionalDecision == .pending
                    ? .kept : metadata.provisionalDecision
                metadata.closeLastRun(
                    at: self.clock.now, recordedSeconds: timeline.duration, reason: reason
                )
                // Everything raised during the session, once each, so the
                // folder says what went wrong long after the notification is
                // gone. Until this the field was written from the terminal
                // snapshot alone, which `stop()` reports idle, so it was empty
                // on every recording ever made.
                var warnings = metadata.captureWarnings
                for warning in self.sessionWarnings where !warnings.contains(warning.dedupKey) {
                    warnings.append(warning.dedupKey)
                }
                if snapshot.overall.isLosingAudio {
                    warnings.append("capture ended in state \(snapshot.overall.rawValue)")
                }
                metadata.captureWarnings = warnings
                self.sessionWarnings = []
                metadata.processing.advance(to: .finalizing, at: self.clock.now)
                metadata.processing.advance(to: .audioSafe, at: self.clock.now)
            }
            // Returns the meeting that now owns this recording, which is a
            // different one when this was a reconnection.
            let owner = linkContinuation(of: updated, store: meeting.store)
            if settings.showNotifications {
                notifications.meetingSaved(
                    title: updated.displayTitle,
                    path: meeting.store.layout.root.path,
                    meetingID: updated.id
                )
            }
            reportMeetingsChanged()
            // This meeting's own identifier, whatever it was folded into: the
            // audio is in this recording's own folder. Routing to the
            // survivor instead handed the pipeline a meeting that has none of
            // the second half of the call, and it is usually already complete,
            // so nothing was transcribed at all.
            let meetingID = updated.id
            if owner != nil {
                Log.app.info("processing a folded meeting under its own identifier")
            }
            Task { await pipeline.process(meetingID: meetingID) }
        } catch {
            Log.app.error("finalise failed: \(logSafeDescription(error), privacy: .public)")
            if !stopRecorded {
                diagnostics.record(
                    .sessionStopped(
                        trigger: .error, seconds: max(snapshot.micSeconds, snapshot.remoteSeconds), segments: 0
                    ),
                    session: session
                )
            }
        }
    }

    /// What started a recording, for its `session.started` event.
    nonisolated static func startTrigger(for source: MeetingSource) -> DiagnosticEvent.StartTrigger {
        switch source {
        case .manual, .inPerson: .manual
        case .imported: .imported
        case .slackHuddle, .googleMeet, .zoom, .teams, .discord, .faceTime, .genericCall: .auto
        }
    }

    /// What ended one, from the reason the session controller gave.
    nonisolated static func stopTrigger(for reason: String) -> DiagnosticEvent.StopTrigger {
        switch reason {
        case "user_stopped", "user_discarded": .manual
        case "app_quit": .quit
        case "commit_failed", "microphone_permission_missing": .error
        default: .auto
        }
    }

    /// Associates a finished meeting with an earlier one it continues.
    ///
    /// Strong evidence merges on its own; anything weaker is recorded as a
    /// suggestion the meetings window offers. Neither path rewrites a source
    /// segment: combining is a link, not a copy.
    @discardableResult
    private func linkContinuation(
        of metadata: MeetingMetadata, store: MeetingStore
    ) -> String? {
        let matcher = ReconnectMatcher()
        let later = ReconnectMatcher.Candidate(
            meetingID: metadata.id, provider: metadata.provider,
            providerMeetingID: metadata.providerMeetingID, url: metadata.meetingURL,
            title: metadata.titles.provider ?? metadata.titles.meetingCode ?? metadata.titles.window,
            calendarEventID: metadata.calendar?.eventIdentifier,
            applicationBundleID: metadata.applicationBundleID,
            startedAt: metadata.startedAt, endedAt: metadata.endedAt
        )

        for summary in repository.listMeetings(limit: 6) where summary.id != metadata.id {
            guard let found = repository.findMeeting(id: summary.id) else { continue }
            let earlier = found.metadata
            guard earlier.mergedIntoMeetingID == nil else { continue }
            let candidate = ReconnectMatcher.Candidate(
                meetingID: earlier.id, provider: earlier.provider,
                providerMeetingID: earlier.providerMeetingID, url: earlier.meetingURL,
                title: earlier.titles.provider ?? earlier.titles.meetingCode ?? earlier.titles.window,
                calendarEventID: earlier.calendar?.eventIdentifier,
                applicationBundleID: earlier.applicationBundleID,
                startedAt: earlier.startedAt, endedAt: earlier.endedAt
            )
            switch matcher.compare(candidate, later) {
            case .unrelated:
                continue
            case .sameMeeting(_, let reason):
                combine(meetingID: metadata.id, into: earlier.id, reason: reason)
                return earlier.id
            case .possible(_, let reason):
                _ = try? store.updateMetadata { updated in
                    updated.possibleContinuationOf = earlier.id
                    updated.possibleContinuationReason = reason
                }
                // A suggestion only. This meeting stays its own.
                return nil
            }
        }
        return nil
    }

    /// Links one recording to the conversation an earlier one started.
    ///
    /// The link changes two files, which gain a pointer at each other. The
    /// second recording is the only copy of the second half of the call, so it
    /// keeps its own segments, manifest, raw transcription, raw diarization and
    /// speaker map, and stays reachable under its own identifier. Its folder
    /// then moves, whole, into the first recording's `Parts` folder once
    /// nothing is writing into it (`tidyConversationFolders`).
    ///
    /// The earlier recording's own duration and runs are not touched. Adding the
    /// later half into them made the combined figure a stored total, so undoing
    /// the link became a subtraction; a subtraction that goes wrong reports a
    /// duration no file on disk supports. The combined figure is derived when it
    /// is read.
    ///
    /// The conversation's summary is written again afterwards, from every
    /// recording, unless `rewritingSummary` is false. A caller that links
    /// several recordings in a row passes false and asks once at the end with
    /// `refreshConversationSummary`, so one merge is one request.
    @discardableResult
    public func combine(
        meetingID: String, into earlierID: String, reason: String, rewritingSummary: Bool = true
    ) -> Bool {
        guard let later = repository.findMeeting(id: meetingID),
            repository.findMeeting(id: earlierID) != nil
        else { return false }
        // A chain would make the earlier recording both a continuation and the
        // start of one, and `logicalMeeting` would resolve past it.
        guard let target = repository.logicalMeeting(id: earlierID),
            target.id != meetingID
        else { return false }
        // The later recording may still be processing, and its run ends by
        // moving its folder to a name that carries the title. A store resolved
        // before that move reads a folder that is no longer there, so each write
        // resolves the recording again, and the link is refused when it cannot land.
        //
        // Ordered so that a failure part-way shows a recording twice rather than
        // not at all: the earlier recording lists the later one first, and the
        // later recording stops being a row of its own last.
        let carried =
            repository.findMeeting(id: meetingID, includingMerged: true)?
            .metadata.absorbedMeetingIDs ?? later.metadata.absorbedMeetingIDs
        // A recording that already holds continuations of its own hands them to
        // the target, so no recording is ever linked through another one.
        guard
            updateLinked(
                target.id,
                { metadata in
                    for id in [meetingID] + carried where !metadata.absorbedMeetingIDs.contains(id) {
                        metadata.absorbedMeetingIDs.append(id)
                    }
                    // In the write that links, so a quit right after cannot lose
                    // the rewrite this link owes.
                    metadata.summaryNeedsRewrite = true
                    metadata.summaryCoversParts = nil
                })
        else { return false }
        for childID in carried {
            updateLinked(childID, { $0.mergedIntoMeetingID = target.id })
        }
        // From here the conversation lists the later recording, so its summary is
        // behind whether or not the pointer below lands, and the caller is told
        // so even when it does not.
        let pointed = updateLinked(
            meetingID,
            {
                $0.absorbedMeetingIDs = []
                $0.mergedIntoMeetingID = target.id
                $0.possibleContinuationOf = nil
                $0.possibleContinuationReason = nil
            })
        if pointed {
            Log.app.info("combined a meeting into an earlier one: \(reason, privacy: .public)")
        }
        tidyFolders(of: [target.id], rewriting: target.id)
        reportMeetingsChanged()
        onProcessingUpdate?(target.id)
        if rewritingSummary { refreshConversationSummary(meetingID: target.id) }
        return true
    }

    /// Moves the recordings of these conversations into or out of each
    /// other's folders, then writes their transcripts again: a conversation's
    /// first folder holds the whole conversation's transcript, and a recording
    /// separated from one holds its own again.
    ///
    /// Requests made in one turn share one pass, so merging several meetings
    /// at once moves them together and reports once. The window hears about
    /// it only when a folder moved; the link itself has already reported.
    /// `rewriting` is the conversation whose transcript changed. A separated
    /// recording's own transcript never held the others, so it is left alone.
    private func tidyFolders(of meetingIDs: [String], rewriting: String) {
        let scheduled = !pendingFolderTidy.isEmpty
        for id in meetingIDs where !pendingFolderTidy.contains(id) { pendingFolderTidy.append(id) }
        if !pendingTranscriptRewrites.contains(rewriting) { pendingTranscriptRewrites.append(rewriting) }
        guard !scheduled else { return }
        let previous = folderTidy
        folderTidy = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            let meetingIDs = pendingFolderTidy
            let rewrites = pendingTranscriptRewrites
            pendingFolderTidy = []
            pendingTranscriptRewrites = []
            let moved = await pipeline.tidyConversationFolders(around: meetingIDs)
            await pipeline.rerenderMeetings(rewrites)
            guard moved > 0 else { return }
            for id in meetingIDs { onProcessingUpdate?(id) }
            reportMeetingsChanged()
        }
    }

    /// Returns once the folder moves and transcript rewrites that linking or
    /// separating recordings started have landed.
    ///
    /// The archive reads wait on this. A read that ran while a separated
    /// recording's folder moved out of its conversation's `Parts` folder found
    /// it in neither place, so the window drew no row for it until the archive
    /// was read again, and the index kept the conversation's words from before
    /// its transcript was written again.
    public func folderChangesSettled() async {
        await folderTidy?.value
    }

    /// One notification for a burst of failed rewrites. Separating a part asks for
    /// two rewrites, and both fail the same way when the model is out of reach.
    ///
    /// A repeat of the same failure inside a minute is left out, whichever meeting
    /// it was for, and a different failure still posts. A failure of the rewrite
    /// the person just asked for always posts.
    func postSummaryProblem(_ error: ProcessingError, meetingID: String) {
        let now = clock.now
        recentSummaryProblems.removeAll { now.timeIntervalSince($0.at) >= 60 }
        if !summariesAskedByPerson.contains(meetingID),
            recentSummaryProblems.contains(where: { $0.error == error })
        {
            return
        }
        recentSummaryProblems.append((error, now))
        notifications.summaryProblem(error, meetingID: meetingID)
    }

    /// Updates one recording's metadata through a store resolved now, once more
    /// if the first write finds the folder gone.
    @discardableResult
    private func updateLinked(
        _ meetingID: String, _ body: @escaping (inout MeetingMetadata) -> Void
    ) -> Bool {
        for _ in 0..<2 {
            guard let found = repository.findMeeting(id: meetingID, includingMerged: true)
            else { continue }
            if (try? found.store.updateMetadata(body)) != nil { return true }
        }
        Log.app.error("link between recordings not written")
        return false
    }

    /// Writes a finished conversation's summary again from all of its
    /// recordings. While one of them is still processing the rewrite waits and
    /// is asked again when that recording finishes.
    public func refreshConversationSummary(
        meetingID: String, askedByPerson: Bool = false,
        completion: @escaping @Sendable @MainActor () -> Void = {}
    ) {
        if askedByPerson { summariesAskedByPerson.insert(meetingID) }
        runProcessing { [weak self] in
            guard let self else { return completion() }
            await pipeline.refreshConversationSummary(meetingID: meetingID, askedByPerson: askedByPerson)
            // After the failure callback, which was queued first.
            await Task.yield()
            summariesAskedByPerson.remove(meetingID)
            onProcessingUpdate?(meetingID)
            reportMeetingsChanged()
            completion()
        }
    }

    /// Separates a recording from the conversation it was linked to.
    ///
    /// The association is undone and the recording's folder goes back beside
    /// the one it was a part of: both recordings keep every file they had, and
    /// each is its own row again. Offered because the match that
    /// linked them is a heuristic over provider identifiers and timing, and being
    /// wrong about it must not be permanent.
    public func detachContinuation(meetingID: String) {
        guard let later = repository.findMeeting(id: meetingID, includingMerged: true),
            let parentID = later.metadata.mergedIntoMeetingID
        else { return }
        _ = try? later.store.updateMetadata { metadata in
            metadata.mergedIntoMeetingID = nil
        }
        if let parent = repository.findMeeting(id: parentID, includingMerged: true) {
            _ = try? parent.store.updateMetadata { metadata in
                metadata.absorbedMeetingIDs.removeAll { $0 == meetingID }
                metadata.summaryNeedsRewrite = true
                metadata.summaryCoversParts = nil
            }
        }
        Log.app.info("separated a continuation from the meeting it was linked to")
        tidyFolders(of: [parentID, meetingID], rewriting: parentID)
        reportMeetingsChanged()
        onProcessingUpdate?(parentID)
        // Both halves, since each now stands on its own: the conversation lost
        // a part, and the part never had a summary of its own while it was one.
        refreshConversationSummary(meetingID: parentID)
        refreshConversationSummary(meetingID: meetingID)
    }

    /// Declines a suggested continuation, so it is not offered again.
    public func keepSeparate(meetingID: String) {
        guard let found = repository.findMeeting(id: meetingID) else { return }
        _ = try? found.store.updateMetadata { metadata in
            metadata.possibleContinuationOf = nil
            metadata.possibleContinuationReason = nil
        }
        reportMeetingsChanged()
    }

    private func askToKeep(bundleIdentifier: String, title: String?) {
        let name = applicationName(for: bundleIdentifier)
        provisionalPrompt = ProvisionalPrompt(
            meetingID: currentMeeting?.metadata.id ?? bundleIdentifier,
            applicationBundleID: bundleIdentifier,
            applicationName: name,
            title: title
        )
        if settings.showNotifications {
            notifications.askToKeep(
                applicationName: name, meetingID: currentMeeting?.metadata.id ?? ""
            )
        }
        onStatusChange?()
    }

    private func deliver(_ notice: SessionNotice) {
        guard settings.showNotifications else { return }
        switch notice {
        case .startedRecording(let provider, let title):
            notifications.recordingStarted(provider: provider, title: title)
        case .finishedRecording:
            break  // the saved notification is posted once finalisation succeeds
        case .reconnecting:
            break  // a reconnect is not worth interrupting the user for
        case .otherBrowserTabAudible:
            notifications.post(
                title: "Another tab is playing audio",
                body: "Meeting audio may include sound from another browser tab.",
                category: .captureProblem
            )
        }
    }

    /// The name to show for a process that opened the microphone.
    ///
    /// Helpers are not registered with LaunchServices, so asking for the name of
    /// `com.hnc.Discord.helper.Renderer` gets that string back and the prompt
    /// read as an identifier rather than an application.
    private func applicationName(for bundleIdentifier: String) -> String {
        let application = MicrophoneIgnoreList.applicationIdentifier(for: bundleIdentifier)
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: application)
            .map { FileManager.default.displayName(atPath: $0.path) }
            ?? application
    }

    func apply(_ progress: ProcessingPipeline.Progress) {
        // A job reports once more from the stage it was inside when the user
        // trashed its meeting. That report arrives after the row was cleared
        // and put it straight back, and the job then stops without ever
        // reporting again, so the menu bar named a folder that had left the
        // archive until the app was relaunched.
        guard !trashedMeetingIDs.contains(progress.meetingID) else { return }
        let previous = processing[progress.meetingID]?.state
        if let durations = stepClock.observe(progress, at: clock.monotonicSeconds) {
            recordStepTimes(durations, meetingID: progress.meetingID)
        }
        if progress.state == .complete {
            processing.removeValue(forKey: progress.meetingID)
            // Not for a meeting folded into an earlier one. The notification
            // for the meeting it was folded into already covers it, and a
            // second one saying a meeting is ready would open the same pane.
            let isFolded =
                repository.findMeeting(
                    id: progress.meetingID, includingMerged: true
                )?.metadata.mergedIntoMeetingID != nil
            if settings.showNotifications, !isFolded {
                notifications.readyToReview(title: progress.title, meetingID: progress.meetingID)
            }
        } else {
            processing[progress.meetingID] = progress
        }
        // The archive scan reads and decodes every metadata.json on disk, and
        // it runs on the actor that also carries arming and committing a
        // recording. A local transcription reports about twice a second and the
        // diarizer hundreds of times in a few seconds, none of which changes
        // what the list holds: only a stage boundary does. Rescanning on every
        // tick queued that work ahead of the capture action for the meeting
        // that had just started, which is the one moment a job is running.
        // Both are gated on the stage boundary. The panel's own progress line
        // reads the observable dictionary above, so a fraction changing needs no
        // reload; what a reload picks up, the transcript and the speaker rows,
        // only changes when a stage finishes. Reloading per tick queued
        // hundreds of archive scans and transcript decodes on the actor that
        // also arms the next recording.
        guard previous != progress.state else { return }
        reportMeetingsChanged()
        onProcessingUpdate?(progress.meetingID)
    }

    /// Keeps a finished meeting's step times so later estimates fit this Mac.
    private func recordStepTimes(_ durations: [ProcessingStep: Double], meetingID: String) {
        guard let seconds = repository.findMeeting(id: meetingID, includingMerged: true)?.metadata.durationSeconds
        else { return }
        processingTimes.record(durations, meetingSeconds: seconds)
        do {
            try processingTimeStore.save(processingTimes)
        } catch {
            Log.processing.error("processing times not saved: \(logSafeDescription(error), privacy: .public)")
        }
    }

    func handleProcessingFailure(_ meetingID: String, _ failure: ProcessingFailure) {
        stepClock.forget(meetingID)
        processing.removeValue(forKey: meetingID)
        if settings.showNotifications {
            notifications.processingProblem(message: failure.message, meetingID: meetingID)
        }
        reportMeetingsChanged()
        onProcessingUpdate?(meetingID)
    }

    /// - Parameter notify: Whether to call `onStatusChange` whatever changed.
    ///   The detection path passes false and notifies only on a change.
    private func syncStatusFromSession(notify: Bool = true) {
        let snapshot = sessionController.snapshot
        var next = status
        next.sessionState = snapshot.state
        next.source = snapshot.source
        next.provider = snapshot.provider
        next.title = currentMeeting?.metadata.displayTitle ?? snapshot.title
        next.startedAt = snapshot.startedAt
        next.isProvisional = snapshot.isProvisional
        next.detectionPaused = settings.providers.detectionPaused
        // Converted once per deadline: converting on every poll would move the
        // date by a few microseconds each time and announce a change each poll.
        let deadline = sessionController.endDeadline
        if deadline != shownEndDeadline {
            shownEndDeadline = deadline
            next.endsAt = deadline.map { clock.now.addingTimeInterval($0 - clock.monotonicSeconds) }
        }
        if next != status { status = next }
        // Read by the processing gate from another executor, so a job started
        // before a meeting parks between stages instead of competing with the
        // capture that is running now.
        // Candidate carries when it started, so a prejoin left open all
        // afternoon stops holding processing after a couple of minutes: it is
        // real capture, but it is not a meeting.
        recordingSnapshot.withLock { existing in
            if status.hasActiveSession || status.sessionState == .ending {
                existing = .recording
            } else if status.sessionState == .candidate {
                if case .candidate = existing {} else { existing = .candidate(since: clock.now) }
            } else {
                existing = .idle
            }
        }
        if notify { onStatusChange?() }
    }
}

/// Bridges background callbacks onto the main actor.
final class RuntimeRelay: CaptureEngineDelegate, DetectionEngineDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private weak var runtime: PipitRuntime?

    func connect(runtime: PipitRuntime) {
        lock.lock()
        self.runtime = runtime
        lock.unlock()
    }

    private var target: PipitRuntime? {
        lock.lock()
        defer { lock.unlock() }
        return runtime
    }

    /// Reached from the pipeline callbacks, which already hop to the main actor.
    var runtimeForCallbacks: PipitRuntime? { target }

    func captureEngineDidUpdateHealth(_ snapshot: CaptureHealthSnapshot) {
        let runtime = target
        Task { @MainActor in runtime?.captureHealthDidUpdate(snapshot) }
    }

    func captureEngineDidRaiseWarning(_ warning: CaptureWarning) {
        let runtime = target
        Task { @MainActor in runtime?.captureDidWarn(warning) }
    }

    func detectionEngineDidUpdate(_ snapshot: DetectionSnapshot) {
        let runtime = target
        Task { @MainActor in runtime?.detectionDidUpdate(snapshot) }
    }
}

extension SessionAction {
    /// A short operational label. Carries no meeting content.
    var logLabel: String {
        switch self {
        case .armCapture: "arm"
        case .retargetCapture: "retarget"
        case .commitRecording(let request): "commit(\(request.source.rawValue))"
        case .pauseCapture(let reason): "pause(\(reason))"
        case .beginRun: "begin_run"
        case .updateEvidence: "evidence"
        case .discardCapture(let reason): "discard(\(reason))"
        case .finishRecording(let reason): "finish(\(reason))"
        case .askToKeepProvisional: "ask_keep"
        case .notify: "notify"
        }
    }
}
