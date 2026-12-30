import AppKit
import Foundation
import Observation
import PipitAudio
import PipitCore
import PipitDetection
import PipitIntegrations
import PipitServices
import PipitSpeakers
import SwiftUI

// SwiftUI's `@State` and `@Binding` are macros in the current SDK, and their
// plugin ships with Xcode rather than the Command Line Tools this project builds
// with. View state therefore lives in `@Observable` models that the window
// manager owns, and bindings are built explicitly. The observation macro is
// available, so views still update automatically.

@MainActor
@Observable
public final class SettingsModel {
    public var statuses: [PermissionStatus] = []
    /// Which page is showing. Held here rather than in the view so opening
    /// Settings from a menu item can choose the page it is about.
    var pane: SettingsPane = .general
    public var hostStatus: NativeMessagingInstaller.Status?
    public var sensorStatus: BrowserSensorServer.Status?
    /// Whether Safari has Pipit's extension switched on. Nil until Safari
    /// answers, and on a build with no extension.
    var safariExtensionEnabled: Bool?
    /// The Safari question in flight. Safari answers over XPC and nothing
    /// bounds how long that takes, so it runs on its own and is never awaited
    /// by `refresh` or the poll, and a new one starts only after it returns.
    @ObservationIgnored private var safariQuery: Task<Void, Never>?
    public var apiKey = ""
    public var hasStoredKey: Bool
    public var testState = TestState.idle
    /// What the selected provider offers to choose from. Empty until it has
    /// been asked.
    public var modelList: [LanguageModelOption] = []
    public var modelListState = ModelListState.idle
    /// What the model list's search field holds.
    public var modelSearch = ""
    public var showsFreeModelsOnly = false
    public var isChoosingModel = false
    /// Whether the model is typed rather than chosen from the list.
    public var typesModelName = false
    /// Nil until Ollama has been looked for.
    public var ollamaStatus: OllamaServer.Status?
    /// The most context the chosen Ollama model supports, when Ollama says.
    public var ollamaMaximumContext: Int?
    public var voiceStatistics: SpeakerStore.Statistics?
    /// What the archive costs on disk. Nil until the first walk finishes, which
    /// is what the Storage page draws "Calculating…" for.
    public var archiveUsage: ArchiveUsage?
    public var isMeasuringArchive = false
    /// Opens the people directory. Set by the window manager, which owns both
    /// this model and that window.
    @ObservationIgnored public var onOpenPeople: (() -> Void)?
    /// Asks the updater to check now. Set by the window manager; nil while
    /// there is no updater, which disables the button.
    @ObservationIgnored public var onCheckForUpdates: (() -> Void)?

    public enum TestState: Equatable {
        case idle
        case testing
        case success
        case failure(String)
    }

    public enum ModelListState: Equatable {
        case idle
        case loading
        case loaded
        case failed
    }

    @ObservationIgnored let runtime: PipitRuntime
    /// Whether a key is stored for a provider. Injected so a test never raises
    /// the login-keychain prompt this lookup can raise on a build the item does
    /// not trust.
    @ObservationIgnored private let storedKeyLookup: @Sendable (LanguageModelProvider) async -> Bool
    /// What the Agents page installs and removes.
    let agents = AgentsModel()

    public init(
        runtime: PipitRuntime,
        storedKeyLookup: @escaping @Sendable (LanguageModelProvider) async -> Bool = { provider in
            await Task.detached { KeychainAPIKeyStore(provider: provider).hasKey }.value
        }
    ) {
        self.runtime = runtime
        self.storedKeyLookup = storedKeyLookup
        // Deliberately not read here. A keychain lookup can block on an
        // authorisation prompt, and building a view is not the place to
        // discover that: the panel would hang with nothing on screen.
        self.hasStoredKey = false
    }

    public func refresh() async {
        statuses = await runtime.permissions.allStatuses()
        hostStatus = NativeMessagingInstaller().status()
        sensorStatus = runtime.sensorStatus
        askSafari()
        // Off the main actor: this call blocks until the person answers the
        // login-keychain prompt macOS raises when the item's ACL does not
        // trust the binary, which every unsigned rebuild produces. Run inline
        // it froze the whole window, and the panel behind the prompt was the
        // one that would have explained it.
        let asked = provider
        let stored = await keyPresence(for: asked)
        // The keychain can sit on a prompt for as long as a person takes to
        // answer it, and the page may have moved to another provider since.
        if provider == asked { hasStoredKey = stored }
    }

    /// Keeps the browser rows current while that page is open.
    ///
    /// Separate from `refresh`, which reads the keychain and every permission,
    /// and is far too heavy to run on a timer.
    public func pollSensor() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            sensorStatus = runtime.sensorStatus
            hostStatus = NativeMessagingInstaller().status()
            askSafari()
        }
    }

    private func askSafari() {
        guard safariQuery == nil else { return }
        safariQuery = Task { [weak self] in
            let enabled = await SafariAddOn.isEnabled()
            self?.safariExtensionEnabled = enabled
            self?.safariQuery = nil
        }
    }

    public func request(_ kind: PermissionKind) async {
        let status = await runtime.permissions.request(kind)
        statuses = await runtime.permissions.allStatuses()
        // Accessibility and Screen Recording are switched on in System Settings.
        // The request above is what adds Pipit to that list; opening the pane
        // straight after it puts the switch in front of the user.
        if !status.isUsable, kind == .accessibility || kind == .screenRecording {
            runtime.permissions.openSettings(for: kind)
        }
        Log.ui.info(
            "requested \(kind.rawValue, privacy: .public): now \(status.state.rawValue, privacy: .public)"
        )
    }

    // MARK: - AI Features

    var provider: LanguageModelProvider { runtime.settings.models.metadataProvider }
    var contextTokens: Int { runtime.settings.models.metadataContextTokens }

    /// Whether a key is stored for a provider, asked off the main actor for the
    /// reason `refresh` gives.
    private func keyPresence(for provider: LanguageModelProvider) async -> Bool {
        guard provider.acceptsKey else { return false }
        return await storedKeyLookup(provider)
    }

    public func selectProvider(_ chosen: LanguageModelProvider) {
        guard chosen != provider else { return }
        var settings = runtime.settings
        settings.models.metadataProvider = chosen
        runtime.update(settings: settings)
        apiKey = ""
        testState = .idle
        modelSearch = ""
        isChoosingModel = false
        typesModelName = false
        modelList = []
        modelListState = .idle
        hasStoredKey = false
        Task {
            let stored = await self.keyPresence(for: chosen)
            if self.provider == chosen { self.hasStoredKey = stored }
        }
    }

    public func saveKey() {
        let saved = apiKey
        let current = provider
        hasStoredKey = KeychainAPIKeyStore(provider: current).save(saved)
        // The runtime holds the key for the process, so a rotated one has to be
        // handed over rather than waiting for a relaunch.
        if hasStoredKey { runtime.languageModelKeys.store(for: current)?.adopt(saved) }
        apiKey = ""
        testState = .idle
    }

    public func removeKey() {
        let current = provider
        _ = KeychainAPIKeyStore(provider: current).delete()
        runtime.languageModelKeys.store(for: current)?.invalidateCachedKey()
        hasStoredKey = false
        testState = .idle
    }

    public func testConnection() async {
        testState = .testing
        if !apiKey.isEmpty { saveKey() }
        let current = provider
        let keyring = runtime.languageModelKeys
        do {
            if current == .openAI {
                try await OpenAIClient(keyProvider: runtime.apiKeys)
                    .verifyCredentials(model: runtime.settings.models.diarization)
            } else {
                let models = runtime.settings.models
                try await LanguageModelFactory.make(
                    models: models, openAI: OpenAIClient(keyProvider: runtime.apiKeys),
                    keys: { keyring.store(for: $0) }
                )
                .verifyCredentials(model: models.metadata)
                await refreshProvider()
            }
            if provider == current { testState = .success }
        } catch ProcessingError.languageModel(let name, let failure) {
            if provider == current { testState = .failure(failure.statement(provider: name)) }
        } catch let error as ProcessingError {
            if provider == current { testState = .failure(error.userMessage) }
        } catch {
            if provider == current { testState = .failure("Could not reach \(current.displayName)") }
        }
    }

    /// What to look up when the page opens or the provider changes.
    public func refreshProvider() async {
        // Ollama is looked for whichever provider is chosen, so the provider
        // list can say it is there.
        async let ollama: Void = probeOllama()
        switch provider {
        case .openAI, .ollama, .appleIntelligence: break
        case .openRouter, .custom: await loadModelList()
        }
        await ollama
    }

    /// The models the selected server lists. A server that does not list them
    /// leaves the field to be typed into.
    public func loadModelList() async {
        let asked = provider
        let address =
            asked == .openRouter
            ? URL(string: asked.defaultBaseURL) : EndpointAddress.normalized(runtime.settings.models.customEndpoint)
        guard asked == .openRouter || asked == .custom, let address else {
            modelList = []
            modelListState = .idle
            return
        }
        modelListState = .loading
        let catalogue = LanguageModelCatalogue(
            provider: asked, baseURL: address, keyProvider: runtime.languageModelKeys.store(for: asked)
        )
        do {
            let options = try await catalogue.fetch()
            guard provider == asked, !Task.isCancelled else { return }
            modelList = options
            modelListState = options.isEmpty ? .failed : .loaded
        } catch {
            guard provider == asked, !Task.isCancelled else { return }
            modelList = []
            modelListState = .failed
        }
    }

    /// The models that match the search box and the free switch.
    var visibleModels: [LanguageModelOption] {
        let query = modelSearch.trimmingCharacters(in: .whitespaces).lowercased()
        return modelList.filter { option in
            (!showsFreeModelsOnly || option.isFree)
                && (query.isEmpty || option.id.lowercased().contains(query)
                    || option.name.lowercased().contains(query))
        }
    }

    public func chooseModel(_ id: String, contextTokens: Int? = nil) {
        var settings = runtime.settings
        settings.models.metadata = id
        if let contextTokens { settings.models.metadataContextTokens = contextTokens }
        runtime.update(settings: settings)
        if provider == .ollama { Task { await self.readOllamaMaximumContext() } }
    }

    /// A hosted model sets the window itself: nothing is asked of the person
    /// for a figure the provider already published.
    func chooseOption(_ option: LanguageModelOption) {
        let published = min(
            option.contextTokens ?? ContextWindow.hostedDefaultTokens, ContextWindow.hostedDefaultTokens)
        chooseModel(
            option.id, contextTokens: provider.choosesContextWindow ? nil : ContextWindow.largestSize(atMost: published)
        )
    }

    public func setContext(_ tokens: Int) {
        var settings = runtime.settings
        settings.models.metadataContextTokens = tokens
        runtime.update(settings: settings)
    }

    /// The window sizes the slider offers for the selected model.
    var contextSizes: [Int] {
        provider == .ollama ? ContextWindow.sizes(upTo: ollamaMaximumContext) : ContextWindow.sizes
    }

    var ollamaIsRunning: Bool {
        if case .running = ollamaStatus { return true }
        return false
    }

    var ollamaModels: [OllamaModel] {
        if case .running(let models)? = ollamaStatus { return models }
        return []
    }

    public func probeOllama() async {
        ollamaStatus = await OllamaServer().status()
        await readOllamaMaximumContext()
    }

    func readOllamaMaximumContext() async {
        let chosen = runtime.settings.models.metadata
        guard provider == .ollama, ollamaIsRunning, !chosen.isEmpty else {
            ollamaMaximumContext = nil
            return
        }
        let maximum = await OllamaServer().maximumContext(of: chosen)
        guard provider == .ollama, runtime.settings.models.metadata == chosen else { return }
        ollamaMaximumContext = maximum
        // A window set for another model may be more than this one holds.
        if let largest = ContextWindow.sizes(upTo: maximum).last, contextTokens > largest {
            setContext(largest)
        }
    }

    var canOpenOllama: Bool { OllamaServer().applicationURL != nil }

    public func openOllama() {
        guard let url = OllamaServer().applicationURL else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        // It takes a moment to start listening.
        Task {
            try? await Task.sleep(for: .seconds(3))
            await self.probeOllama()
        }
    }

    public func installHost() {
        guard let binary = NativeMessagingInstaller.bundledHostURL() else { return }
        hostStatus = try? NativeMessagingInstaller().install(hostBinary: binary)
    }

    /// Registers Pipit with every Chromium browser on this Mac, puts the
    /// Chrome add-on where a browser can load it, and shows that folder for
    /// the browser's Load unpacked button.
    public func setUpChromeAddOn() {
        let installer = NativeMessagingInstaller()
        if let binary = NativeMessagingInstaller.bundledHostURL() {
            hostStatus = try? installer.install(hostBinary: binary, registerChromium: true)
        }
        guard let bundled = NativeMessagingInstaller.bundledChromeAddOnURL(),
            let folder = installer.installChromeAddOn(from: bundled)
        else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    public func chooseStorage() {
        guard let url = pickDirectory() else { return }
        var settings = runtime.settings
        settings.storageRootPath = url.path
        runtime.update(settings: settings)
        // The measurement belongs to the folder it was taken in, and the
        // Storage page draws it under whatever path is current.
        archiveUsage = nil
        Task { await refreshArchiveUsage() }
    }

    /// The counts the Storage page draws. Nothing about who you are, so a pane
    /// that only wants numbers cannot reach into the name field.
    public func refreshVoiceStatistics() async {
        voiceStatistics = await runtime.voiceMemoryStatistics()
    }

    public func openPeople() { onOpenPeople?() }

    public var canCheckForUpdates: Bool { onCheckForUpdates != nil }
    public func checkForUpdates() { onCheckForUpdates?() }

    /// Reads Firefox's add-on list because the person pressed the button.
    public func checkFirefox() {
        runtime.checkFirefoxProfile()
    }

    /// Measures the archive off the main actor.
    ///
    /// A walk of every file of every meeting ever recorded, so it is kept for
    /// the life of the window and only redone when asked. Opening Storage a
    /// second time shows the number it already has.
    public func refreshArchiveUsage(force: Bool = false) async {
        guard !isMeasuringArchive else { return }
        guard force || archiveUsage == nil else { return }
        isMeasuringArchive = true
        defer { isMeasuringArchive = false }
        let repository = runtime.repository
        archiveUsage = await Task.detached(priority: .utility) { repository.usage() }.value
    }

    /// What the installed speech models take, as the local model state reports
    /// it. Zero before that state has been read.
    public var installedModelBytes: Int64 {
        LocalModelUnit.allCases.reduce(Int64(0)) { total, unit in
            total + (runtime.localModelState.present.bytes(for: unit) ?? 0)
        }
    }

    /// Reads and writes one settings value in place.
    public func binding<Value>(_ keyPath: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(
            get: { self.runtime.settings[keyPath: keyPath] },
            set: { newValue in
                var settings = self.runtime.settings
                settings[keyPath: keyPath] = newValue
                self.runtime.update(settings: settings)
            }
        )
    }

    public func text(_ keyPath: ReferenceWritableKeyPath<SettingsModel, String>) -> Binding<String> {
        Binding(get: { self[keyPath: keyPath] }, set: { self[keyPath: keyPath] = $0 })
    }
}

/// A stretch of one track that is about to change speaker.
///
/// In the recording's own coordinates, not the conversation's, because that is
/// where a boundary is written and a continuation keeps its own timeline.
public struct SpeakerRangeTarget: Sendable, Equatable {
    public var recordingID: String
    public var track: CaptureTrack
    /// One window per line the reader was pointing at. Chunks overlap, so two
    /// lines of one turn routinely hold the same second and a single range over
    /// the track would reach the wrong one.
    public var parts: [SpeakerRangePart]

    public init(recordingID: String, track: CaptureTrack, parts: [SpeakerRangePart]) {
        self.recordingID = recordingID
        self.track = track
        self.parts = parts
    }
}

/// What the people picker is about to name.
///
/// Carries an identifier of its own so the popover on one chip can be told from
/// the popover on the next without comparing the payload behind it.
public struct SpeakerNamingTarget: Identifiable {
    public enum Subject {
        /// Every key the chip stands for. The diarizer splits one voice across
        /// several clusters and the chip is the person, so naming reaches all
        /// of them.
        case cluster(ids: [String], recordingID: String)
        case block(CombinedLineBlock)
        case range(SpeakerRangeTarget)
    }

    public let id: String
    public let subject: Subject

    public static func cluster(_ ids: [String], in recordingID: String) -> Self {
        Self(
            id: "cluster:\(recordingID):\(ids.first ?? "")",
            subject: .cluster(ids: ids, recordingID: recordingID)
        )
    }

    public static func block(_ block: CombinedLineBlock) -> Self {
        Self(id: "block:\(block.id)", subject: .block(block))
    }

    /// Anchored on the turn it was raised from. The right-click menu that
    /// raised it is an AppKit one and has already closed by the time the
    /// popover opens, so the block on screen is what it hangs off.
    public static func range(_ target: SpeakerRangeTarget, in blockID: String) -> Self {
        let part = target.parts.first
        return Self(
            id: "range:\(blockID):\(part?.utteranceID ?? ""):\(part?.startSeconds ?? 0)",
            subject: .range(target)
        )
    }
}

/// Loads and edits one meeting's files.
@MainActor
@Observable
public final class MeetingReviewModel {
    public var metadata: MeetingMetadata?
    public var transcript: CanonicalTranscript?
    public var notes = ""
    /// Notes from the later recordings, on the conversation's clock. Read-only:
    /// the Notes tab edits the first recording's file.
    public private(set) var continuationNotes: [MeetingNoteEntry] = []
    public var title = ""
    public var summary: String?
    /// What enrichment wrote as notes, kept apart from the user's own. Shown on
    /// the Notes tab beside them rather than on the Summary tab under a second
    /// heading.
    public var generatedNotes: String?
    /// The summary and notes as structure, when enrichment wrote them that
    /// way and nobody has edited `summary.md` since. Older meetings and edited
    /// files show `summary` and `generatedNotes` instead.
    public var generatedSummary: GeneratedSummary?
    public var isEnriching = false
    public var isSuggestingNames = false
    public var errorMessage: String?
    /// Detected speakers with how each was decided, refreshed alongside the
    /// transcript.
    public var speakerRows: [MeetingSpeakerRow] = []
    /// Whether the speakers have been looked up once. Until then an empty strip
    /// means "not read yet", not "nobody spoke", and saying the latter for the
    /// frame before the lookup lands made the strip flicker on every click.
    public private(set) var hasReadSpeakers = false
    /// Names the model heard for speakers nothing else could name. Never
    /// applied on its own: the strip draws them and the user decides.
    public var speakerSuggestions: [MeetingSuggestionRow] = []
    /// Everyone Pipit could put on a line, for the pickers.
    public var knownPeople: [SpeakerDirectoryEntry] = []
    public var expectedParticipants: [String] = []
    /// What the people picker is open on, if it is open.
    public var naming: SpeakerNamingTarget?
    /// Where the transcript is being walked: one speaker's turns, or a search.
    /// Nil when the reader is on their own.
    public var navigation: TranscriptNavigation?
    /// Whether the search field is up. Separate from `navigation`, which is
    /// nil until the field holds something to look for.
    public var isSearching = false
    /// Set by Command-F, cleared by the find field once it has the keys, so a
    /// press while the strip is already up still takes them back.
    public var findFieldWantsFocus = false
    /// What is typed into the picker and which row the arrow keys are on. Held
    /// here rather than in the popover, which is rebuilt on every assignment.
    @ObservationIgnored public let picker = PeoplePickerModel()
    /// The recording, and where in the transcript it is playing.
    @ObservationIgnored public let playback = MeetingPlaybackModel()
    public var reanalyzeCount = ""
    public var isReanalyzing = false
    public var isRedoingMicrophone = false
    public var isTrimming = false
    public var trimMessage: String?
    /// The stretch to keep while the player bar is in trim mode; nil otherwise.
    /// Held here rather than in the bar so the window's key monitor can move
    /// an edge with I and O while the sidebar's search field has focus.
    public var trimDraft: ClosedRange<Double>?
    /// Why the last attempt to redo the microphone did not start.
    public var microphoneRedoMessage: String?
    /// Corrections and splits on the user's own lines, across every recording
    /// of the conversation. They are removed when the microphone is redone.
    public private(set) var microphoneLineEdits = 0

    @ObservationIgnored let runtime: PipitRuntime
    @ObservationIgnored public let meetingID: String
    /// Called when a title or a note reached disk, so the list around this pane
    /// can read the row again.
    @ObservationIgnored public var onEditsSaved: (() -> Void)?
    /// What the last read put on screen, so an edit made since is recognisable.
    @ObservationIgnored private var lastLoadedTitle = ""
    @ObservationIgnored private var lastLoadedNotes = ""
    @ObservationIgnored private var pendingEditSave: Task<Void, Never>?

    public init(runtime: PipitRuntime, meetingID: String) {
        self.runtime = runtime
        self.meetingID = meetingID
        reload()
    }

    /// Where the meeting lives, resolved when the files were last read.
    ///
    /// Stored rather than computed. `findMeeting` walks the archive root, then
    /// every year and month directory, and decodes a metadata.json; the panel's
    /// body reads this alongside the processing fraction, so a computed property
    /// ran that walk on the main actor for every progress tick. Local
    /// diarization reports hundreds of times in a few seconds, and the actor
    /// doing the walking is the one arming the next recording.
    public private(set) var directory: URL?

    /// Every recording of this conversation, earliest first, and their lines in
    /// one sequence.
    ///
    /// A call that dropped and was rejoined is two recordings on disk. It was one
    /// meeting, so it reads as one: the panel opens on the recording it started
    /// with and shows both halves in order. Corrections still go to the recording
    /// the line came from, because each keeps its own diarization and speaker
    /// map.
    public private(set) var recordings: [MeetingMetadata] = []
    public private(set) var combinedLines: [CombinedLine] = [] {
        // Grouped once per read rather than by every reader. The transcript
        // view draws from it, and its body runs again on every move of the
        // playing line.
        didSet { blocks = CombinedLineBlock.blocks(from: combinedLines) }
    }
    /// `combinedLines` as the turns the transcript draws.
    public private(set) var blocks: [CombinedLineBlock] = []
    /// Line identifiers the user has set the speaker on, for the pencil marker.
    public private(set) var correctedLines: Set<String> = []

    public var isSplitRecording: Bool { recordings.count > 1 }

    // MARK: - walking the transcript

    /// Takes the reader to this speaker's first turn, or steps to the next
    /// one when already there.
    public func jump(to row: MeetingSpeakerRow) {
        isSearching = false
        if var walk = navigation, walk.kind == .speaker(name: row.displayName, recordingID: row.recordingID) {
            walk.next()
            navigation = walk
            return
        }
        navigation = .speaker(row.displayName, recordingID: row.recordingID, in: blocks)
    }

    /// Whether the chip's arrow is lit for this row.
    public func isWalking(_ row: MeetingSpeakerRow) -> Bool {
        navigation?.kind == .speaker(name: row.displayName, recordingID: row.recordingID)
    }

    /// Opens the find strip and gives it the keys. With no transcript yet
    /// there is nothing to search, and a strip opened then appeared only when
    /// the lines arrived, taking the keys from whatever was being typed.
    public func beginSearch() {
        guard !combinedLines.isEmpty else { return }
        isSearching = true
        findFieldWantsFocus = true
        if navigation?.isSearch != true { navigation = nil }
    }

    public func search(_ query: String) {
        navigation =
            query.trimmingCharacters(in: .whitespaces).isEmpty
            ? nil : .find(query, in: blocks)
    }

    public func stepNavigation(forward: Bool) {
        guard var walk = navigation else { return }
        if forward { walk.next() } else { walk.previous() }
        navigation = walk
    }

    public func endNavigation() {
        navigation = nil
        isSearching = false
    }

    /// Reloads the files and then the parts that need the identity store.
    ///
    /// The pane opens as soon as the audio is safe, which is before there is a
    /// transcript, so a one-shot load left the speaker strip empty for the life
    /// of the window and every line's menu offering nobody to pick.
    public func reloadAll() async {
        reload()
        await reloadSpeakers()
    }

    public func reload() {
        // Resolved through the whole conversation, so opening a continuation by
        // its own identifier lands on the recording the meeting started with
        // rather than on "no longer on disk". A notification posted before two
        // recordings were linked still carries that identifier.
        guard let logical = runtime.repository.logicalMeeting(id: meetingID) else {
            errorMessage = "This meeting is no longer on disk."
            return
        }
        // Cleared on a read that found it, so a meeting that came back, or one
        // opened after a folder went missing, does not keep the notice.
        errorMessage = nil
        let found = (metadata: logical.primary.metadata, store: logical.primary.store)
        recordings = logical.recordings.map(\.metadata)
        // The first recording's transcript is kept as it is read for the
        // lines, because the pane needs it whole as well, and decoding a long
        // meeting's transcript is most of what opening it costs.
        var primaryTranscript: CanonicalTranscript?
        combinedLines = logical.combinedTranscript { recording in
            let read = (try? recording.store.readCanonicalTranscript()) ?? nil
            if recording.metadata.id == logical.primary.metadata.id { primaryTranscript = read }
            return read
        }
        continuationNotes = logical.continuations.flatMap {
            MeetingNoteEntry.entries(in: $0.store.readNotes(), startedAt: logical.startedAt)
        }
        // The same walk over the new lines, kept on the same place where it
        // still exists. A correction renames a block, which is not a reason
        // to lose one's place in the search.
        navigation = navigation?.refreshed(in: blocks)
        correctedLines = Set(combinedLines.filter(\.isCorrected).map(\.id))
        playback.update(
            recordings: logical.recordings.map { recording in
                MeetingPlaybackModel.Recording(
                    id: recording.metadata.id,
                    audio: recording.store.layout.recordingAudio,
                    timelineOffset: recording.metadata.startedAt.timeIntervalSince(logical.startedAt)
                )
            },
            lines: combinedLines
        )
        microphoneLineEdits = logical.recordings.reduce(0) {
            $0 + (((try? $1.store.readSpeakerMap())?.microphoneLineEditCount) ?? 0)
        }
        metadata = found.metadata
        hasRawFiles = found.store.hasRawFiles(found.metadata)
        directory = found.store.layout.root
        continuationSuggestion = found.metadata.possibleContinuationOf
            .flatMap { runtime.repository.findMeeting(id: $0) }
            .flatMap { earlier in
                found.metadata.possibleContinuationReason
                    .map { (title: earlier.metadata.displayTitle, reason: $0) }
            }
        // Title and notes are only written to disk on save, so taking the
        // file's copy while the user is typing throws away what they typed.
        // Progress ticks and every speaker action come through here.
        let storedTitle = found.metadata.titles.human ?? found.metadata.displayTitle
        if title == lastLoadedTitle { title = storedTitle }
        lastLoadedTitle = storedTitle
        let storedNotes = found.store.readNotes()
        if notes == lastLoadedNotes { notes = storedNotes }
        lastLoadedNotes = storedNotes
        let document = found.store.readSummaryDocument()
        summary = document.summary
        generatedNotes = document.generatedNotes
        generatedSummary = found.store.readGeneratedSummary()
        transcript = primaryTranscript
        expectedParticipants = Self.expectedNames(found.metadata.participants)
    }

    /// The names the people picker puts first: those a person typed, the
    /// calendar invite's, and the meeting client's roster. A name the
    /// recognizer wrote is left out, because that voice is already on a chip.
    nonisolated static func expectedNames(_ participants: [Participant]) -> [String] {
        participants
            .filter { [.human, .calendar, .browser].contains($0.origin) }
            .map(\.displayName)
    }

    /// Who talked most first, for the chips and the lanes alike. A glance
    /// reads the people who carried the meeting, and a voice the diarizer
    /// split off for a few seconds falls to the end, where the chip row hides
    /// what does not fit. Equal times keep the order they first spoke in.
    static func byTalkTime(_ rows: [MeetingSpeakerRow]) -> [MeetingSpeakerRow] {
        rows.enumerated()
            .sorted { lhs, rhs in
                lhs.element.speechSeconds == rhs.element.speechSeconds
                    ? lhs.offset < rhs.offset
                    : lhs.element.speechSeconds > rhs.element.speechSeconds
            }
            .map(\.element)
    }

    /// The parts that need the identity store, which the file read does not.
    public func reloadSpeakers() async {
        speakerRows = Self.byTalkTime(
            await runtime.speakers(inMeeting: meetingID).filter(\.hasSpeechToShow))
        hasReadSpeakers = true
        playback.setLaneOrder(speakerRows.map(\.displayName))
        speakerSuggestions = runtime.speakerSuggestions(inMeeting: meetingID)
        unnamedSpeakerCount = runtime.unnamedSpeakerCount(inMeeting: meetingID)
        knownPeople = await runtime.speakerDirectory(kind: .person)
    }

    /// Names one cluster in the recording it was diarized in. Applies
    /// immediately, re-renders the transcript, and does not re-run
    /// transcription or diarization.
    ///
    /// The recording rather than the conversation. A call recorded in two
    /// halves keeps a speaker map per half, and both number their speakers from
    /// zero, so a name written against the conversation landed on a different
    /// person in the other half.
    ///
    /// Every key the chip stands for, because the diarizer splits one voice
    /// into several clusters and the chip is the person. Writing only the one
    /// the row is keyed on left the rest reading the old name, and the chip
    /// split back into several on the next read.
    public func assignCluster(
        _ clusterIDs: [String], in recordingID: String, to entry: SpeakerDirectoryEntry
    ) {
        notePicked(entry)
        runtime.assignSpeaker(
            name: entry.identity.resolvedName, keys: clusterIDs, meetingID: recordingID,
            identityID: entry.id
        )
    }

    public func assignCluster(
        _ clusterIDs: [String], in recordingID: String, toNewPerson name: String
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        runtime.assignSpeaker(name: trimmed, keys: clusterIDs, meetingID: recordingID)
    }

    public func clearCluster(_ clusterIDs: [String], in recordingID: String) {
        runtime.assignSpeaker(name: "", keys: clusterIDs, meetingID: recordingID)
    }

    /// Renames every line of one turn.
    ///
    /// The header stands for the whole block, and the lines under it no longer
    /// carry a menu of their own. Naming only the first would rename the first
    /// thirty seconds of a three-minute answer and tear the paragraph in two on
    /// the next reload.
    public func assignBlock(_ block: CombinedLineBlock, to entry: SpeakerDirectoryEntry) {
        notePicked(entry)
        assignBlock(block, name: entry.identity.resolvedName, identityID: entry.id)
    }

    public func assignBlock(_ block: CombinedLineBlock, toNewPerson name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        assignBlock(block, name: trimmed, identityID: nil)
    }

    /// Hands the block back to whatever its cluster says.
    public func clearBlock(_ block: CombinedLineBlock) {
        assignBlock(block, name: "", identityID: nil)
    }

    private func assignBlock(
        _ block: CombinedLineBlock, name: String, identityID: IdentityID?
    ) {
        runtime.assignUtteranceSpeakers(
            name: name, utteranceIDs: block.lines.map(\.utterance.id),
            meetingID: block.recordingID, identityID: identityID
        )
        // The same count the chips and the loaded lines use: this recording's
        // lines in timeline order, which is the order each speaker first talks.
        let numbers = SpeakerNumbers(
            lineKeys: combinedLines.lazy.filter { $0.recordingID == block.recordingID }
                .map(\.utterance.speakerKey))
        // Edited as a copy and put back once: every change to `combinedLines`
        // regroups the whole transcript into blocks.
        var lines = combinedLines
        defer { combinedLines = lines }
        for line in block.lines {
            if name.isEmpty {
                correctedLines.remove(line.id)
            } else {
                correctedLines.insert(line.id)
            }
            guard let index = lines.firstIndex(where: { $0.id == line.id }) else { continue }
            lines[index].speakerName =
                name.isEmpty
                ? SpeakerMap.fallbackName(
                    for: line.utterance.speakerKey, numbers: numbers,
                    recordingIndex: recordings.firstIndex { $0.id == block.recordingID } ?? 0,
                    recordingCount: recordings.count)
                : name
            // Written on the line as well as into `correctedLines`, because a
            // receipt counts the lines the cluster's entry still names. Updating
            // only the set meant naming the speaker right after correcting a
            // turn reported that turn's lines, which the entry no longer names.
            lines[index].isCorrected = !name.isEmpty
        }
    }

    /// Divides a turn and hands the stretch to someone.
    ///
    /// No optimistic update: a division changes where the lines are, so the
    /// panel shows it once the write lands and the reload that follows it
    /// rebuilds the blocks. Naming a whole line moves one name and can be shown
    /// straight away; this cannot without rebuilding the same thing twice.
    public func assignRange(_ target: SpeakerRangeTarget, to entry: SpeakerDirectoryEntry) {
        notePicked(entry)
        runtime.assignSpeakerRange(
            name: entry.identity.resolvedName, meetingID: target.recordingID,
            track: target.track, parts: target.parts, identityID: entry.id
        )
    }

    public func assignRange(_ target: SpeakerRangeTarget, toNewPerson name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        runtime.assignSpeakerRange(
            name: trimmed, meetingID: target.recordingID, track: target.track,
            parts: target.parts
        )
    }

    /// The people already in this meeting, in the order the picker offers them.
    ///
    /// For the AppKit submenu a right-click raises, which holds no search field
    /// and so carries only the short list that answers it nearly every time.
    public var peopleHere: [SpeakerDirectoryEntry] {
        PeoplePickerRanking.sections(knownPeople, context: pickerContext)
            .first { $0.title == PeoplePickerRanking.inThisMeetingTitle }?
            .rows.map(\.entry) ?? []
    }

    /// Marks a person as reached for just now, which is what the picker's
    /// "Recent" section is ordered by. Recognition already stamps this when it
    /// matches a voice; a name set by hand is at least as strong a signal.
    public func notePicked(_ entry: SpeakerDirectoryEntry) {
        runtime.notePersonUsed(entry.id)
    }

    /// Opens the picker on something that needs a speaker.
    public func beginNaming(_ target: SpeakerNamingTarget) {
        naming = target
        picker.reset()
    }

    /// Whether the picker is open on this particular control. The popover on
    /// one chip has to be told from the popover on the next.
    public func isNaming(_ id: String) -> Bool { naming?.id == id }

    /// The stretch the picker is open on inside this turn, if it is open on one.
    public func namingRange(inBlock blockID: String) -> SpeakerNamingTarget? {
        guard let naming, case .range = naming.subject,
            naming.id.hasPrefix("range:\(blockID):")
        else { return nil }
        return naming
    }

    public func cancelNaming() {
        naming = nil
        picker.reset()
    }

    /// Who the picker offers before the rest of the directory.
    ///
    /// A voice already named in this meeting outranks a name off the invite,
    /// so the chips are written second and win the key.
    public var pickerContext: [IdentityID: PeoplePickerContext] {
        var map: [IdentityID: PeoplePickerContext] = [:]
        for name in expectedParticipants {
            guard
                let entry = knownPeople.first(where: {
                    $0.identity.resolvedName.localizedCaseInsensitiveCompare(name) == .orderedSame
                })
            else { continue }
            map[entry.id] = .expected
        }
        for row in speakerRows {
            guard let identity = row.identity else { continue }
            map[identity.id] = .onAChip
        }
        return map
    }

    /// Separates a recording from the conversation it was linked to.
    public func detach(_ recordingID: String) {
        runtime.detachContinuation(meetingID: recordingID)
        reload()
    }

    /// Re-runs clustering, optionally at a speaker count the user chose. The
    /// words are untouched.
    /// The typed speaker count, if it is one a clusterer can use.
    ///
    /// Blank means decide automatically, which is the tuned configuration and
    /// beat the exact true count on word attribution. Anything else has to be a
    /// real count: zero or a negative went straight into the clusterer, and the
    /// result overwrote the good run with no undo in the panel.
    /// The typed count, or nil for "decide automatically".
    ///
    /// Whether the number is one a clusterer can act on is `hasValidReanalyzeCount`,
    /// which is what the Run button and `reanalyze()` are gated on.
    public var reanalyzeSpeakerCount: Int? {
        let trimmed = reanalyzeCount.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return Int(trimmed)
    }

    /// Re-analysis runs the on-device diarizer whatever the meeting was
    /// processed with, so it needs the models. Without this the Run button
    /// started a 650 MB download from a control that says nothing about one.
    public var localModelsReady: Bool { runtime.localModelState.isUsable }

    /// Fetches the on-device models re-analysis needs, on the person's click.
    public func downloadLocalModels() {
        Task { await runtime.installLocalModels() }
    }

    /// Whether the typed count is one a clusterer can act on. Empty is valid
    /// and means decide automatically.
    public var hasValidReanalyzeCount: Bool {
        let trimmed = reanalyzeCount.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return true }
        guard let count = Int(trimmed) else { return false }
        return (1...50).contains(count)
    }

    /// Whether the files a transcript is rebuilt and speakers are re-analysed
    /// from are still there. Settings says how long they are kept.
    public private(set) var hasRawFiles = true

    public var canReanalyze: Bool {
        hasRawFiles && !isReanalyzing && localModelsReady && hasValidReanalyzeCount
    }

    public func reanalyzeSpeakers() {
        guard canReanalyze else { return }
        isReanalyzing = true
        runtime.reanalyzeSpeakers(
            meetingID: meetingID,
            speakerCount: reanalyzeSpeakerCount
        ) { [weak self] in
            self?.isReanalyzing = false
        }
    }

    /// Whether the user's side of the call can be cleaned and transcribed again.
    /// A finished meeting with a microphone of its own, which is any call Pipit
    /// recorded and no in-person or imported recording.
    public var canRedoMicrophone: Bool {
        !isRedoingMicrophone && recordings.contains { $0.canRedoMicrophone }
    }

    /// Takes the call audio out of the microphone again and transcribes the
    /// microphone again, in every recording of the conversation that has one.
    public func redoMicrophone() {
        guard canRedoMicrophone else { return }
        isRedoingMicrophone = true
        microphoneRedoMessage = nil
        let ids = recordings.filter(\.canRedoMicrophone).map(\.id)
        runtime.redoMicrophone(meetingIDs: ids) { [weak self] refusal in
            guard let self else { return }
            isRedoingMicrophone = false
            microphoneRedoMessage = refusal
            reload()
        }
    }

    /// How many speakers the model would be asked about.
    ///
    /// Read from the runtime rather than counted off `speakerRows`, so it is
    /// the same question the stage asks. The strip calls the microphone track
    /// and a name the user cleared unnamed, and neither is ever sent.
    public var unnamedSpeakerCount = 0

    /// Whether a summary is missing and could actually be written.
    ///
    /// The setting is part of the question. With summaries switched off the
    /// request carries no summary field at all, so the button would spend a
    /// call, write nothing and still be there afterwards.
    public var canGenerateEnrichment: Bool {
        runtime.settings.enrichment.generateSummary
            && (summary?.isEmpty ?? true)
            // The notes share the file the summary is written to, and the write
            // replaces the whole document. A meeting that got notes and no
            // summary, which is what notes on with summaries off produces,
            // would otherwise offer a button that throws its notes away.
            && (generatedNotes?.isEmpty ?? true)
            && metadata?.processing.state == .complete
    }

    /// Writes the summary, notes, description and title this meeting never got.
    public func generateEnrichment() {
        guard !isEnriching else { return }
        isEnriching = true
        runtime.generateEnrichment(meetingID: meetingID) { [weak self] in
            self?.isEnriching = false
            self?.reload()
        }
    }

    /// Asks the model to name the speakers nothing else could name.
    public func suggestSpeakerNames() {
        guard !isSuggestingNames else { return }
        isSuggestingNames = true
        runtime.suggestSpeakers(meetingID: meetingID) { [weak self] in
            self?.isSuggestingNames = false
            guard let self else { return }
            Task { await self.reloadSpeakers() }
        }
    }

    /// Saved straight away, even while transcription is still running.
    ///
    /// Through the same write as the debounced save, so it reports what it
    /// wrote. Writing here directly told nobody, and Return in the title field
    /// left the row in the list showing the old title, which is the one moment
    /// the user is watching for it to change. Writing the notes unconditionally
    /// also threw away a note added from the menu bar while the pane was open.
    public func save() {
        saveEdits()
        reload()
    }

    /// Writes what has been typed a moment after typing stops.
    ///
    /// Notes reached disk only when the panel closed and the title only when
    /// Return was pressed, under a card that says editing is saved immediately.
    /// Quitting with the panel open lost both, and `onDisappear` does not run
    /// on termination, so closing the window was the only path that saved.
    private func scheduleEditSave() {
        pendingEditSave?.cancel()
        pendingEditSave = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.saveEdits()
        }
    }

    /// The folder rename a saved title started, if it started one.
    @ObservationIgnored private var pendingFolderRename: Task<Void, Never>?

    /// Returns once a saved title has finished renaming the meeting's folder.
    ///
    /// Reading the meeting again before that finishes can resolve it to the
    /// folder the rename is moving, which reads back nothing at all.
    public func settleSavedTitle() async {
        await pendingFolderRename?.value
    }

    /// Writes the title and notes, each only when the user changed it.
    ///
    /// Reports back when either reached disk, because the meetings list draws
    /// the title and searches the notes.
    public func saveEdits() {
        var wrote = false
        if title != lastLoadedTitle {
            pendingFolderRename = runtime.saveTitle(title, meetingID: meetingID)
            lastLoadedTitle = title
            wrote = true
        }
        if notes != lastLoadedNotes {
            saveNotes()
            wrote = true
        }
        if wrote { onEditsSaved?() }
    }

    /// Writes the notes only when the user changed them.
    ///
    /// Called when the panel closes, and it writes the whole file. A quick note
    /// added from the menu bar while the panel was open appends to that file
    /// directly, so an unconditional write on close threw it away: the panel had
    /// loaded the notes before the append and still held the older text.
    public func saveNotes() {
        guard notes != lastLoadedNotes else { return }
        runtime.saveNotes(notes, meetingID: meetingID)
        lastLoadedNotes = notes
    }

    /// The generated title to offer, or nil when there is nothing to ask about.
    public var titleSuggestion: String? { metadata?.titleSuggestion }

    /// Takes the suggestion. The field follows, so the pane does not keep
    /// showing the old title over a folder that has already been renamed.
    public func acceptTitleSuggestion() {
        guard let suggestion = titleSuggestion, let target = shownMeetingID else { return }
        // A debounced write of whatever was in the field is on its way, and it
        // would land after this one with the older text.
        pendingEditSave?.cancel()
        pendingFolderRename = runtime.acceptTitleSuggestion(meetingID: target)
        title = suggestion
        lastLoadedTitle = suggestion
        reload()
        onEditsSaved?()
    }

    public func declineTitleSuggestion() {
        guard let target = shownMeetingID else { return }
        runtime.declineTitleSuggestion(meetingID: target)
        reload()
    }

    /// The meeting the pane is showing, which is not always the one it was
    /// opened with.
    ///
    /// `reload` resolves through the whole conversation, so folding this
    /// recording into an earlier one leaves `meetingID` on the recording and
    /// everything drawn here on the meeting that now owns it. Writing to
    /// `meetingID` then marked a folder nothing reads.
    private var shownMeetingID: String? { metadata?.id }

    /// Retries one recording of the conversation. A rejoined part is processed
    /// on its own, so its failure is retried by its own identifier.
    public func retry(meetingID target: String) { runtime.retryProcessing(meetingID: target) }

    /// How far the current stage has got, when the backend reports it. A local
    /// transcription has no chunks to count, and a stage showing nothing for
    /// four minutes reads as hung.
    public var progress: ProcessingPipeline.Progress? { runtime.processing[meetingID] }

    public func text(_ keyPath: ReferenceWritableKeyPath<MeetingReviewModel, String>) -> Binding<String> {
        Binding(get: { self[keyPath: keyPath] }, set: { self[keyPath: keyPath] = $0 })
    }

    /// The earlier meeting this one may continue, and why.
    ///
    /// Resolved at reload for the same reason `directory` is: reading it needed
    /// a second archive walk, in the panel body, in exactly the case where a new
    /// recording is most likely to be starting.
    public private(set) var continuationSuggestion: (title: String, reason: String)?

    public func combineWithEarlier() {
        guard let earlierID = metadata?.possibleContinuationOf else { return }
        runtime.combine(meetingID: meetingID, into: earlierID, reason: "confirmed by the user")
        reload()
    }

    public func keepSeparate() {
        runtime.keepSeparate(meetingID: meetingID)
        reload()
    }
    public func reveal() { runtime.revealInFinder(meetingID: meetingID) }

    /// `transcript.md` as it stands on disk, both halves of a rejoined call in
    /// order.
    ///
    /// Read here rather than rendered from what the pane holds. A rename or a
    /// rebuild rewrites the file, and this is the file.
    public func transcriptMarkdown() -> String? {
        guard let logical = runtime.repository.logicalMeeting(id: meetingID) else { return nil }
        let parts = logical.recordings.compactMap { $0.store.readTranscriptMarkdown() }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "\n\n")
    }

    /// Puts the transcript on the clipboard. False where there is nothing to
    /// copy, so the caller can leave the confirmation alone.
    @discardableResult
    public func copyTranscript() -> Bool {
        guard let markdown = transcriptMarkdown() else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        return true
    }

    public func titleBinding() -> Binding<String> {
        Binding(
            get: { self.title },
            set: {
                self.title = $0
                self.scheduleEditSave()
            })
    }

    public func notesBinding() -> Binding<String> {
        Binding(
            get: { self.notes },
            set: {
                self.notes = $0
                self.scheduleEditSave()
            })
    }
}

@MainActor
func pickDirectory() -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.prompt = "Use Folder"
    NSApp.activate(ignoringOtherApps: true)
    guard panel.runModal() == .OK else { return nil }
    return panel.url
}
