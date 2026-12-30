import AVFoundation
import Foundation
import PipitAudio
import PipitCore
import PipitIntegrations
import PipitSpeakers

/// Runs a meeting through transcription, diarization, speaker resolution and
/// enrichment.
///
/// Every stage commits its state to disk before the next begins, and every stage
/// after `audio_safe` is retryable. While a stage still has to read the source
/// audio, nothing here deletes or rewrites it: a failure leaves the recording
/// exactly where it was and the job waiting. After `complete`, or at the next
/// launch after a failure at the summary alone, compaction replaces the PCM
/// segments with verified archive files; it never deletes the only copy.
public actor ProcessingPipeline {
    public struct Progress: Sendable, Equatable {
        public var meetingID: String
        public var state: ProcessingState
        public var completedChunks: Int
        public var totalChunks: Int
        public var title: String
        /// How far through the current stage, where the backend reports it.
        /// A local transcription has no chunks to count, and a stage showing
        /// 0 of 0 for four minutes reads as hung.
        public var fraction: Double?
        /// What is happening, for a stage whose name is not enough: waiting for
        /// a recording to finish, or downloading the models.
        public var detail: String?
        /// The step the person sees. Finer than the stage: removing echo runs
        /// inside `transcribing`, and only the pipeline knows which is running.
        public var step: ProcessingStep?
        /// Whether the job is waiting for something else rather than working.
        /// Time spent waiting is left out of this Mac's step timings.
        public var isWaiting: Bool

        public static let waitingForRecording = "Waiting until recording finishes"
        public static let waitingForOtherMeeting = "Waiting for another meeting to finish"
        /// The on-device speaker model can take a minute to load and reports
        /// nothing while it does.
        public static let loadingSpeakerModel = "Loading the speaker model"
        /// Shown while the on-device models load or, the first time, download.
        public static let preparingModels = "Preparing on-device models"

        public init(
            meetingID: String, state: ProcessingState, completedChunks: Int, totalChunks: Int,
            title: String, fraction: Double? = nil, detail: String? = nil,
            step: ProcessingStep? = nil, isWaiting: Bool = false
        ) {
            self.meetingID = meetingID
            self.state = state
            self.completedChunks = completedChunks
            self.totalChunks = totalChunks
            self.title = title
            self.fraction = fraction
            self.detail = detail
            self.step = step ?? ProcessingStep(state: state)
            self.isWaiting = isWaiting
        }
    }

    private let repository: MeetingRepository
    /// Folder guesses the enrichment response carried, held between that stage
    /// and the tail of the run, which is the only point where the meeting's
    /// directory may safely be moved.
    private var pendingFolderCandidates: [String: [ModelFolderCandidate]] = [:]
    /// Conversations, by the identifier of their first recording, whose summary
    /// has to be written again because recordings were linked, separated or
    /// finished since it was written.
    ///
    /// A debt rather than a request, because the conversation is often busy
    /// when it is incurred: a recording is still processing, or the summary
    /// being written was asked before the link was made. It is paid when
    /// nothing in the conversation is running, and every job that ends looks
    /// here for the conversation it belonged to.
    private var summaryRewritesOwed: Set<String> = []
    /// Conversations a rewrite is running for, so one loop pays the debt and a
    /// second caller only adds to it.
    private var summaryRewriting: Set<String> = []
    /// Conversations whose rewrite a person asked for with the summary's
    /// button, while that request is being paid.
    private var summariesAskedByPerson: Set<String> = []
    /// Debts the launch pass raised and nobody asked for, so a failure paying
    /// them is logged and not announced, however much later they are paid. A
    /// person's own ask removes the conversation from here.
    private var quietSummaryDebts: Set<String> = []
    /// Set when a launch rewrite found the key or the model refused.
    private var launchPassBlocked = false
    /// Bumped whenever a debt is recorded, so a request can tell whether one
    /// arrived while it was in flight.
    private var summaryDebtGeneration: [String: Int] = [:]
    /// The cloud client. Still the only thing that writes titles, summaries and
    /// textual speaker suggestions, and still optional in every configuration.
    private let backend: any AIBackend
    /// The model that reads a transcript and writes about it, chosen from the
    /// settings in force each time it is needed. It is `backend` unless the
    /// person picked another provider for titles, summaries and speaker names.
    private let languageModels: @Sendable (AppSettings) -> any LanguageModelBackend
    private let backends: ProcessingBackends
    private let gate: any ProcessingGate
    private let scratch: ProcessingScratch
    private let clock: any Clock
    private let settingsProvider: @Sendable () -> AppSettings
    private let onProgress: @Sendable (Progress) -> Void
    private let onFailure: @Sendable (String, ProcessingFailure) -> Void
    /// Called with a conversation's identifier whenever a rewrite changed what
    /// is on disk for it. A rewrite is paid after the job that ended, where no
    /// progress report follows, so a window that is open needs telling.
    private let onSummaryRewritten: @Sendable (String) -> Void
    /// A rewrite that failed, apart from `onFailure`: that one offers Retry,
    /// which on a finished meeting runs no rewrite and can file or rename its
    /// folder. The summary tab's own button is how a rewrite is tried again.
    private let onSummaryFailure: @Sendable (String, ProcessingError) -> Void
    /// A rewrite started (true) or ended (false), so a button can wait for it.
    private let onSummaryRewriting: @Sendable (String, Bool) -> Void
    /// Called with a meeting's identifier when its files changed without its
    /// processing stage changing, so a window open on it reads it again: the
    /// transcript and mixdown written before the summary, the folder moved or
    /// renamed after it, and the audio archived after `complete`, which Trim
    /// needs. It says nothing about which of those files exist.
    private let onAudioArchived: @Sendable (String) -> Void
    /// Where the summary a rewrite replaces is copied first.
    private let summaryBackups: URL?
    private let calendar: CalendarService?
    private let diagnostics: DiagnosticLog
    private let wait: @Sendable (TimeInterval) async -> Void
    /// Chunk sizing, injectable so tests can exercise multi-chunk behaviour
    /// without minutes of audio.
    private let chunking: ChunkPlanner.Configuration
    /// How the client's speaker record and the diarizer share the call audio.
    /// Always `current` in the application; `pipit-eval` varies it to compare.
    private let sensorMode: SensorAttributionMode

    private var running: Set<String> = []
    /// Meetings in `running` only because the launch sweep is compacting them,
    /// or waiting to, and the ones the person pressed Retry on meanwhile.
    private var compacting: Set<String> = []
    private var retriesOwed: Set<String> = []
    /// Meetings whose current attempt has already received a paid response. An
    /// unrecognised error after one repeats the same result, since trying again
    /// sends the request again and pays again.
    private var paidResponses: Set<String> = []
    /// Meetings whose folders left the archive while a job was running, and
    /// when they left.
    ///
    /// Every write here goes through `AtomicFile`, which creates the
    /// directories it needs, so a job that carried on after the move put the
    /// meeting back as a row holding no audio and no transcript.
    private var goneWhileRunning: [String: Date] = [:]

    /// How many jobs are writing into each meeting's folder right now.
    ///
    /// Renaming a folder moves it out from under the absolute paths a job
    /// holds, and `AtomicFile` recreates a missing directory rather than
    /// failing, so a write through the old path resurrects the folder and
    /// leaves two directories carrying one identifier. Both long jobs are
    /// exposed: `process` sleeps out a retry backoff with the state already
    /// persisted as failed, and re-analysis diarizes for minutes on a meeting
    /// that is already complete. Separate from `running` so that gating a
    /// rename does not change which jobs may start.
    ///
    /// A count rather than a set, because the two can overlap on one meeting
    /// and a set let whichever finished first clear the hold for the other.
    private var foldersHeld: [String: Int] = [:]

    private func holdFolder(_ meetingID: String) {
        foldersHeld[meetingID, default: 0] += 1
    }

    private func releaseFolder(_ meetingID: String) {
        guard let count = foldersHeld[meetingID] else { return }
        if count <= 1 {
            foldersHeld.removeValue(forKey: meetingID)
            // The last writer is out, so nothing is left to notice a move, and
            // a mark left behind would take the folder out from under a later
            // job on the same meeting.
            goneWhileRunning.removeValue(forKey: meetingID)
        } else {
            foldersHeld[meetingID] = count - 1
        }
    }

    /// Whether anything other than the caller is in this meeting's folder.
    private func heldByOthers(_ meetingID: String, besidesSelf: Bool) -> Bool {
        (foldersHeld[meetingID] ?? 0) > (besidesSelf ? 1 : 0)
    }

    /// The recordings whose folders move when this meeting's folder moves:
    /// the meeting itself and the parts of its conversation, which sit inside
    /// the folder of the recording it started with.
    private func movingTogether(_ meetingID: String) -> [String] {
        let ids = repository.logicalMeeting(id: meetingID)?.recordings.map(\.metadata.id) ?? []
        return ids.contains(meetingID) ? ids : [meetingID] + ids
    }

    /// Whether a job is in any folder that moves with this meeting's.
    private func conversationHeld(_ meetingID: String, besidesSelf: Bool) -> Bool {
        movingTogether(meetingID).contains { heldByOthers($0, besidesSelf: besidesSelf && $0 == meetingID) }
    }

    /// Moves linked recordings into the folder of the recording their
    /// conversation started with, and separated ones back out, skipping any
    /// recording a job is writing into. `around` limits the work to the
    /// conversations of those meetings; nil tidies the whole archive.
    @discardableResult
    public func tidyConversationFolders(around meetingIDs: [String]? = nil) -> Int {
        let isHeld: (String) -> Bool = { self.foldersHeld[$0] != nil || self.running.contains($0) }
        // An if/else rather than Optional.map: passing the actor-bound
        // closure through map's closure is a sending error under strict
        // concurrency.
        if let meetingIDs {
            return repository.tidyConversationFolders(around: meetingIDs, isHeld: isHeld).count
        }
        return repository.tidyConversationFolders(isHeld: isHeld).count
    }

    /// Moves meeting directories, refusing while a job is writing into one.
    ///
    /// The check and the move happen in one step on this actor, so no job can
    /// take a hold in between and find its folder gone. `MeetingRepository`
    /// refuses a meeting whose persisted state says it is recording or
    /// processing, which says nothing about re-analysis or compaction. Both run
    /// for minutes on a meeting that is already complete.
    ///
    /// Throws `MeetingFolderError.meetingIsBusy` for the first held meeting,
    /// and otherwise returns what `body` returned.
    public func performFolderChange<T>(
        involving meetingIDs: [String], _ body: @Sendable () throws -> sending T
    ) throws -> sending T {
        for meetingID in meetingIDs.flatMap(movingTogether) where foldersHeld[meetingID] != nil {
            throw MeetingFolderError.meetingIsBusy(meetingID)
        }
        return try body()
    }

    /// One heavy job at a time. Transcription is 92% of the work and the local
    /// models share one Neural Engine, so a second concurrent meeting takes
    /// time from the first rather than adding any. Internal rather than
    /// private so a test can see a job queue for it.
    let jobLock = ProcessingJobLock()
    /// Which of the step's tracks is running, so each track's progress fills
    /// its share of the step instead of starting the bar over.
    private var trackShare = TrackShare.whole

    /// How many times one stage is attempted before the meeting is left for the
    /// user, and the delays between those attempts.
    static let maxAttemptsPerStage = ProcessingStatus.maxAttemptsPerStage
    public static let timingModelDownloadFailure =
        "The timing model could not be downloaded, so word timings are missing. The words are saved."
    static let retryDelaysSeconds: [TimeInterval] = [20, 90]
    static let maxRetryDelaySeconds: TimeInterval = 300

    public init(
        repository: MeetingRepository,
        backend: any AIBackend,
        languageModels: (@Sendable (AppSettings) -> any LanguageModelBackend)? = nil,
        backends: ProcessingBackends? = nil,
        gate: any ProcessingGate = AlwaysAllowed(),
        scratch: ProcessingScratch = ProcessingScratch(root: ProcessingScratch.defaultRoot()),
        calendar: CalendarService? = nil,
        clock: any Clock = SystemClock(),
        diagnostics: DiagnosticLog = .disabled,
        settingsProvider: @escaping @Sendable () -> AppSettings,
        onProgress: @escaping @Sendable (Progress) -> Void = { _ in },
        onFailure: @escaping @Sendable (String, ProcessingFailure) -> Void = { _, _ in },
        onSummaryRewritten: @escaping @Sendable (String) -> Void = { _ in },
        onSummaryFailure: @escaping @Sendable (String, ProcessingError) -> Void = { _, _ in },
        onSummaryRewriting: @escaping @Sendable (String, Bool) -> Void = { _, _ in },
        onAudioArchived: @escaping @Sendable (String) -> Void = { _ in },
        summaryBackups: URL? = nil,
        wait: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        chunking: ChunkPlanner.Configuration = .openAIDiarization,
        sensorMode: SensorAttributionMode = .current
    ) {
        self.repository = repository
        self.backend = backend
        if let languageModels {
            self.languageModels = languageModels
        } else {
            // With no keys to offer, any provider but OpenAI reports itself not
            // configured, so a tool that loads the real settings never sends
            // another provider's model name to OpenAI.
            self.languageModels = { settings in
                LanguageModelFactory.make(models: settings.models, openAI: backend, keys: { _ in nil })
            }
        }
        self.backends = backends ?? .openAIOnly(backend)
        self.gate = gate
        self.scratch = scratch
        self.calendar = calendar
        self.clock = clock
        self.diagnostics = diagnostics
        self.settingsProvider = settingsProvider
        self.onProgress = onProgress
        self.onFailure = onFailure
        self.onSummaryRewritten = onSummaryRewritten
        self.onSummaryFailure = onSummaryFailure
        self.onSummaryRewriting = onSummaryRewriting
        self.onAudioArchived = onAudioArchived
        self.summaryBackups = summaryBackups
        self.wait = wait
        self.chunking = chunking
        self.sensorMode = sensorMode
    }

    /// Removes what a stage wrote into a folder that is no longer meant to
    /// exist, and says whether the job should stop.
    ///
    /// A stage already running when the meeting was trashed finishes and writes
    /// its output through `AtomicFile`, which creates the directories it needs.
    /// What it left is removed here rather than guarded at every write. Removed
    /// outright rather than trashed, because it is scrap written over the top
    /// of where the meeting used to be, and the meeting itself is whole in the
    /// Trash.
    ///
    /// A folder older than the move is not that scrap. It is the meeting
    /// itself, put back from the Trash while this ran, so it is left alone and
    /// the job carries on with it.
    /// The mark is read rather than taken. Two jobs can be in one folder at
    /// once, compaction and re-analysis among them, and whichever checked first
    /// used to take the mark with it. The other then wrote its output into a
    /// meeting that was already in the Trash and nothing was left to notice.
    /// `releaseFolder` drops it when the last of them leaves.
    private func discardIfGone(_ meetingID: String, store: MeetingStore) -> Bool {
        guard let movedAt = goneWhileRunning[meetingID] else { return false }
        switch RecreatedFolder.discard(at: store.layout.root, writtenAfter: movedAt) {
        case .predatesTheMove:
            Log.processing.notice("meeting was put back while it processed, so the job carries on")
            return false
        case .kept:
            // Left where it is, because this volume gives no date to tell what
            // a stage wrote apart from the meeting itself put back, or because
            // the removal would not go through.
            Log.processing.notice("meeting left the archive, job stopped, folder kept")
        case .absent, .removed:
            Log.processing.notice("meeting left the archive while it processed, so the job stopped")
        }
        scratch.discard(meetingID: meetingID)
        return true
    }

    /// Stops the job on a meeting whose folder has just left the archive.
    ///
    /// The window offers Move to Trash as soon as the recording is over, which
    /// is minutes before transcription finishes. The job notices at its next
    /// stage boundary, removes what it wrote in the meantime, and stops.
    ///
    /// Called once the folder has actually moved, and only for folders that
    /// did. Arming this before the move meant a stage boundary in between
    /// deleted the meeting the user still had.
    ///
    /// Returns whether anything is writing into the folder to notice. When
    /// nothing is, nothing here will ever clean up what a job wrote on its way
    /// out, and the caller does it instead.
    ///
    /// Asked of the writers rather than of `running`, because processing is not
    /// the only one. Compaction transcodes for minutes after a meeting is
    /// complete, and re-analysis diarizes for minutes on one that has been
    /// complete for months.
    @discardableResult
    public func forget(meetingID: String, movedAt: Date) -> Bool {
        guard foldersHeld[meetingID] != nil else { return false }
        goneWhileRunning[meetingID] = movedAt
        return true
    }

    /// Runs or resumes a meeting. Safe to call repeatedly; a meeting already in
    /// flight is left alone.
    public func process(meetingID: String) async {
        await runStages(meetingID: meetingID)
        // A recording linked while it was still processing could not move
        // then, and moves now that its run has let go of the folder. A window
        // open on the conversation holds the old paths.
        if tidyConversationFolders(around: [meetingID]) > 0 {
            onAudioArchived(meetingID)
            if let primary = repository.logicalMeeting(id: meetingID)?.id, primary != meetingID {
                onAudioArchived(primary)
            }
        }
        await payRewriteOwed(afterJobOn: meetingID)
    }

    /// After a job on one recording lets go of the job slot, which the rewrite
    /// needs, pays what its conversation owes. Asked of the conversation the
    /// recording belongs to, whichever recording it was, and by every kind of
    /// job that holds a recording in `running`.
    private func payRewriteOwed(afterJobOn meetingID: String) async {
        if let conversation = repository.logicalMeeting(id: meetingID),
            summaryRewritesOwed.contains(conversation.id)
        {
            await payOwedSummaryRewrite(of: conversation.id)
        }
    }

    /// Pays the rewrites the last run left owing, once the rest of the launch
    /// work is done, and marks every conversation of several recordings that has
    /// a summary and no record that the summary covers its parts: before
    /// summaries were rewritten, each was built from the first recording only.
    /// A rewrite, or an enrichment of the whole conversation, records that it
    /// covers them on the first recording, so a conversation is marked once.
    ///
    /// Reads the one listing the launch already makes. A failure here is only
    /// logged: nobody asked for these.
    public func payLaunchSummaryRewrites() async {
        var owing: [String] = []
        for summary in repository.listMeetings() {
            var owed = summary.summaryNeedsRewrite
            if !owed, summary.recordingCount > 1, !summary.summaryCoversParts,
                FileManager.default.fileExists(
                    atPath: MeetingLayout(root: summary.directory).summary.path)
            {
                let store = MeetingStore(layout: MeetingLayout(root: summary.directory))
                owed = (try? store.updateMetadata { $0.summaryNeedsRewrite = true }) != nil
            }
            // A rewrite that failed for good is left to the person.
            if owed, !summary.summaryRewriteGivenUp { owing.append(summary.id) }
        }
        launchPassBlocked = false
        for id in owing {
            await refreshConversationSummary(meetingID: id, announcingFailure: false)
            if launchPassBlocked { break }
        }
    }

    /// Lets launches ask again for the rewrites given up on, once the model they
    /// were refused by has been changed.
    public func clearGivenUpSummaryRewrites() {
        for summary in repository.listMeetings() where summary.summaryRewriteGivenUp {
            let store = MeetingStore(layout: MeetingLayout(root: summary.directory))
            _ = try? store.updateMetadata { $0.summaryRewriteGivenUp = nil }
        }
    }

    /// Records that a conversation's summary is behind its recordings, in memory
    /// for this run and on the first recording for the next one.
    private func markSummaryOwed(_ conversationID: String, clearingGivenUp: Bool = true) {
        summaryRewritesOwed.insert(conversationID)
        summaryDebtGeneration[conversationID, default: 0] += 1
        if let found = repository.findMeeting(id: conversationID, includingMerged: true) {
            _ = try? found.store.updateMetadata {
                $0.summaryNeedsRewrite = true
                $0.summaryCoversParts = nil
                if clearingGivenUp { $0.summaryRewriteGivenUp = nil }
            }
        }
    }

    /// Writes the summary, title and timeline of a conversation again from
    /// every recording in it that has words.
    ///
    /// Linking recordings changes the metadata and nothing else, so the summary
    /// written for the first recording stopped where that recording ended. This
    /// asks the model once, writes only the summary, title and description, and
    /// leaves the processing state and the calendar link alone, the way
    /// `generateEnrichment` does for a button. It does not file the meeting. A
    /// changed title renames the folder at the next launch, as any title does.
    /// A failed request is reported and leaves the meeting as it was.
    ///
    /// While a recording of the conversation is still processing nothing is
    /// asked: the conversation owes a rewrite, paid when that recording ends.
    public func refreshConversationSummary(
        meetingID: String, announcingFailure: Bool = true, askedByPerson: Bool = false
    ) async {
        guard let conversation = repository.logicalMeeting(id: meetingID) else { return }
        // Kept until the request is paid, which waits while a recording is busy.
        if askedByPerson { summariesAskedByPerson.insert(conversation.id) }
        if announcingFailure {
            quietSummaryDebts.remove(conversation.id)
        } else if !summaryRewritesOwed.contains(conversation.id) {
            quietSummaryDebts.insert(conversation.id)
        }
        markSummaryOwed(conversation.id, clearingGivenUp: announcingFailure)
        await payOwedSummaryRewrite(of: conversation.id)
    }

    /// Whether any recording of the conversation is being worked on, now or
    /// before it settles.
    private func isBusy(_ conversation: LogicalMeeting) -> Bool {
        conversation.recordings.contains {
            running.contains($0.metadata.id)
                || ($0.metadata.processing.state != .complete && $0.metadata.processing.state != .failed)
        }
    }

    private func payOwedSummaryRewrite(of conversationID: String) async {
        guard summaryRewriting.insert(conversationID).inserted else { return }
        defer { summaryRewriting.remove(conversationID) }
        while summaryRewritesOwed.contains(conversationID) {
            guard let conversation = repository.logicalMeeting(id: conversationID),
                conversation.id == conversationID
            else {
                // Linked under another conversation since, which owes its own.
                summaryRewritesOwed.remove(conversationID)
                summariesAskedByPerson.remove(conversationID)
                return
            }
            guard !isBusy(conversation) else { return }
            summaryRewritesOwed.remove(conversationID)
            let askedByPerson = summariesAskedByPerson.remove(conversationID) != nil
            if !askedByPerson {
                // A first recording whose summary stage used every attempt at a
                // failure that repeats waits for Retry: the rewrite writes to
                // the same place, and a rewrite nobody asked for would buy the
                // same failing request again, at every launch. A failure in
                // another stage or another recording does not stop it. The
                // summary's own button still asks.
                let first = conversation.primary.metadata.processing
                let summaryStageGaveUp = first.isOutOfAttempts && first.resumeStage == .enriching
                // Nor is an answer bought that could not be recorded: with the
                // metadata unwritable, the rewrite stays owed on disk only if
                // this write lands, and would otherwise be asked for again.
                let recordable =
                    (try? conversation.primary.store.updateMetadata { $0.summaryNeedsRewrite = true }) != nil
                if summaryStageGaveUp || !recordable {
                    quietSummaryDebts.remove(conversationID)
                    return
                }
            }
            let settings = settingsProvider()
            // Nothing to write without a model; checked before the slot is
            // taken, so a Mac with no key never queues behind a transcription.
            guard settings.enrichment.wantsAnything, !settings.models.metadata.isEmpty,
                await languageModels(settings).isConfigured()
            else {
                // Said on the meeting, the way a missing key is for any other
                // skipped stage, so the pane explains why nothing happened.
                var metadata = conversation.primary.metadata
                await recordMissingKey(&metadata, settings: settings)
                let missing = metadata.processing.skippedForMissingKey
                // Only a change is written and announced: a launch pays many.
                if missing != conversation.primary.metadata.processing.skippedForMissingKey {
                    _ = try? conversation.primary.store.updateMetadata {
                        $0.processing.skippedForMissingKey = missing
                    }
                    onSummaryRewritten(conversationID)
                }
                quietSummaryDebts.remove(conversationID)
                continue
            }
            await rewriteSummary(of: conversation, settings: settings, askedByPerson: askedByPerson)
        }
    }

    private func rewriteSummary(
        of conversation: LogicalMeeting, settings: AppSettings, askedByPerson: Bool = false
    ) async {
        let id = conversation.id
        onSummaryRewriting(id, true)
        defer { onSummaryRewriting(id, false) }
        let backups = summaryBackups
        holdFolder(id)
        defer { releaseFolder(id) }
        defer { if !summaryRewritesOwed.contains(id) { quietSummaryDebts.remove(id) } }
        await waitForSlot()
        defer { jobLock.release() }

        // Read again after the wait, which is as long as whatever held the slot,
        // and nothing was asked in the meantime. Something may have started.
        guard let current = repository.logicalMeeting(id: id), current.id == id, !isBusy(current)
        else {
            summaryRewritesOwed.insert(id)
            // Still the person's request when it is paid later.
            if askedByPerson { summariesAskedByPerson.insert(id) }
            return
        }
        // The store as it is now, not as it was before the model was checked: a
        // move to a folder in that time left the old path behind. The folder is
        // held from here on, so this one stays right.
        let store = current.primary.store
        defer { _ = discardIfGone(id, store: store) }
        if discardIfGone(id, store: store) { return }
        var metadata = (try? store.readMetadata()) ?? current.primary.metadata
        // A description is only ever written by this stage, so the one on file
        // is an earlier answer about the first recording and is replaced.
        metadata.descriptionText = nil
        let outcome: EnrichmentOutcome
        paidResponses.remove(id)
        do {
            outcome = try await runEnrichment(
                store: store, metadata: &metadata, settings: settings, asksForFolders: false,
                beforeWriting: { [clock] in
                    // A summary a person edited by hand is replaced; keep the
                    // copy where the other redo features keep theirs. A copy that
                    // cannot be made stops the rewrite, since the old text would
                    // be gone.
                    guard let backups else { return }
                    let folder = Reprocessing.backupDirectory(
                        under: backups, meetingID: id, at: clock.now)
                    try Reprocessing.backUp(
                        store: store, files: [store.layout.summary, store.layout.structuredSummary],
                        to: folder)
                })
        } catch {
            pendingFolderCandidates.removeValue(forKey: id)
            Log.processing.error(
                "summary rewrite failed: \(logSafeDescription(error), privacy: .public)"
            )
            failRewrite(id, store: store, error: error, afterPaidResponse: paidResponses.contains(id))
            return
        }
        // Filing is for a meeting being processed. The person merged or
        // separated recordings; they did not ask for the meeting to move.
        pendingFolderCandidates.removeValue(forKey: id)
        guard outcome != .skipped else { return }
        do {
            // Not `finish`: that looks up the calendar for a meeting that has
            // none and would rename an old meeting and add people to it. And not
            // `persist`, which writes back the processing state read before the
            // request: a retry started meanwhile must keep its newer one.
            let title = metadata.titles.ai
            let description = metadata.descriptionText
            // Read at the write, not before the request: a link made while the
            // model was answering is owed a rewrite of its own, and clearing the
            // flag here would lose it if the app quit before that one ran.
            let stillOwed = summaryRewritesOwed.contains(id)
            let wrote = outcome == .wrote
            let written = try store.updateMetadata { current in
                if wrote {
                    current.titles.ai = title
                    if let description { current.descriptionText = description }
                }
                if !stillOwed {
                    current.summaryNeedsRewrite = nil
                    current.summaryRewriteGivenUp = nil
                    // Nothing to summarize is also settled: the same answer every time.
                    if outcome != .skipped { current.summaryCoversParts = true }
                }
                if wrote { current.processing.skippedForMissingKey = false }
            }
            if wrote { try await writeTranscriptMarkdown(store: store, metadata: written) }
        } catch {
            Log.processing.error(
                "summary rewrite not saved: \(logSafeDescription(error), privacy: .public)"
            )
            failRewrite(id, store: store, error: error)
        }
        // No progress report: a report of a complete meeting is what posts the
        // "ready" notification, and nothing here was processed.
        onSummaryRewritten(id)
    }

    /// A rewrite that did not work: reported unless the debt is one nobody asked
    /// for, and given up on for later launches when asking again cannot help.
    private func failRewrite(_ id: String, store: MeetingStore, error: any Error, afterPaidResponse: Bool = false) {
        let failure = Self.processingError(from: error)
        // A paid answer that could not be saved would be bought again at every
        // launch, so the rewrite stops asking, as it does after a refusal. The
        // summary's button clears this and asks again.
        if failure.isRefusal || afterPaidResponse {
            _ = try? store.updateMetadata { $0.summaryRewriteGivenUp = true }
            onSummaryRewritten(id)
        }
        // A launch that finds the key or the model refused stops asking for the
        // rest, which would all fail the same way, and leaves them owed.
        if failure.isAccessProblem, quietSummaryDebts.contains(id) { launchPassBlocked = true }
        if !quietSummaryDebts.contains(id) { onSummaryFailure(id, failure) }
    }

    private func runStages(meetingID: String) async {
        guard !running.contains(meetingID) else { return }
        // includingMerged, because a reconnected meeting is folded into the
        // earlier one and hidden from the archive listing while its own segments
        // are the only copy of the second half of the call. Refusing it here
        // left that audio permanently untranscribed with nothing able to retry.
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            return
        }
        running.insert(meetingID)
        holdFolder(meetingID)
        // Said before the wait, since another meeting's whole run can come
        // first and the pane otherwise reads as working on this one.
        // Not for a finished or failed meeting, which a launch sweep or a retry
        // also passes through here: the report would read as its stage.
        if jobLock.isBusy, ProcessingStep(state: found.metadata.processing.state) != nil {
            report(found.metadata, chunks: nil, detail: Progress.waitingForOtherMeeting, isWaiting: true)
        }
        await jobLock.acquire()
        var holdsSlot = true
        defer {
            paidResponses.remove(meetingID)
            running.remove(meetingID)
            releaseFolder(meetingID)
            if holdsSlot { jobLock.release() }
        }

        var metadata = found.metadata
        let store = found.store
        let settings = settingsProvider()
        // A meeting that was redone or trimmed has long had its title and its
        // folder, and is not filed again by rules written since.
        let refilesFolder = metadata.microphoneRedoRequestedAt == nil && metadata.trimmedAt == nil
        // The recording's own session, from its manifest, so a failure here can
        // be read beside the capture events of the same call. Nil for a
        // meeting recorded before diagnostics existed.
        let session = (try? store.readTimeline())?.diagnosticSession
        guard Self.canProcess(store: store, metadata: metadata) else { return }
        metadata = Self.recordingWrongSampleRates(store: store, metadata: metadata)

        // Failed attempts at each stage in this run, which bound the retries
        // below. Kept apart from the stored count, which is the launch sweep's
        // cap and only grows for a failure that repeats: an outage must
        // neither use up that cap nor, by ending, reset it.
        var runAttempts: [ProcessingState: Int] = [:]

        while let stage = metadata.processing.resumeStage, stage != .complete {
            // A job identifier per attempt, so a retry's events are told from
            // the attempt that failed before it.
            let job = DiagnosticJobID()
            var stageStarted: Double?
            if discardIfGone(metadata.id, store: store) { return }
            // An import that failed at `finalizing` never wrote whole audio, and
            // the stage loop below treats `finalizing` as work already done. The
            // launch sweep hands every unfinished meeting to this method, so
            // without this it walked past the stage and finished the meeting on
            // the fraction that had been read. Reading the file again is the
            // only fix, and the user starts that. `retry` refuses the same
            // meeting with a message the user reads.
            if metadata.source == .imported, stage == .finalizing,
                metadata.processing.state == .failed
            {
                Log.processing.info(
                    "failed import left failed meeting=\(metadata.logIdentifier, privacy: .public)"
                )
                return
            }
            do {
                // Capture always wins. A job started before a meeting parks here
                // between stages rather than competing for the microphone, the
                // disk and the Neural Engine with a live recording.
                //
                // The slot is handed back while waiting: one heavy job at a time
                // should mean one job doing work, not one job holding the queue
                // shut for the length of somebody's call.
                // Looped, not two sequential checks. Acquiring the slot can wait
                // out another meeting's transcription, and a recording started
                // in that time made the gate reading stale: the job resumed and
                // ran a Whisper pass on the Neural Engine alongside a live call.
                // Re-check after every wait, both of which can be long.
                while true {
                    if gate.isBlocked {
                        report(
                            metadata, chunks: nil, detail: Progress.waitingForRecording, isWaiting: true)
                        if holdsSlot {
                            jobLock.release()
                            holdsSlot = false
                        }
                        await gate.waitUntilAllowed()
                    }
                    if !holdsSlot {
                        if jobLock.isBusy {
                            report(
                                metadata, chunks: nil, detail: Progress.waitingForOtherMeeting,
                                isWaiting: true)
                        }
                        await jobLock.acquire()
                        holdsSlot = true
                    }
                    if !gate.isBlocked { break }
                }
                // The wait above runs for the length of somebody else's call,
                // which is long enough for the user to trash this meeting.
                // Without this the job ran a whole transcription pass on it and
                // reported progress for a folder that was already gone.
                if discardIfGone(metadata.id, store: store) { return }
                // Counted when it fails, not here: a quit or a crash mid-stage
                // leaves no failure behind, and counting it would let a few
                // quits during one long transcription use up the attempts that
                // are meant for failures.
                let attempt = (runAttempts[stage] ?? 0) + 1
                paidResponses.remove(metadata.id)
                // A failed meeting the launch sweep starts again stops reading
                // as failed while it runs, so the pane shows progress and not
                // last time's "will try again next time it opens".
                if metadata.processing.state == .failed {
                    // A failure stored before causes were kept counted every
                    // kind, so a count left by an outage would make the first
                    // online attempt look like the last. Forgotten once here;
                    // a failure with a recorded cause only counts repeats.
                    if let failure = metadata.processing.lastFailure, failure.cause == nil,
                        !failure.effectiveCause.isCappedAtLaunch
                    {
                        metadata.processing.clearAttempts(for: stage)
                    }
                    metadata.processing.advance(to: stage, at: clock.now)
                }
                try persist(metadata, to: store)
                report(metadata, chunks: nil)
                stageStarted = clock.monotonicSeconds
                diagnostics.record(
                    .processingStageStarted(stage: stage, attempt: attempt),
                    session: session, job: job
                )

                switch stage {
                case .recording, .finalizing:
                    // Reaching here means finalization never completed; recovery
                    // owns that path, so nothing is done to the audio.
                    metadata.processing.advance(to: .audioSafe, at: clock.now)
                case .audioSafe:
                    metadata.processing.advance(to: .transcribing, at: clock.now)
                case .transcribing:
                    if metadata.microphoneRedoRequestedAt != nil {
                        try await runMicrophoneRedo(
                            store: store, metadata: &metadata, settings: settings
                        )
                        // The rest of the pipeline is not run: the call audio, its
                        // speakers and the summary are what they were. Straight
                        // to complete, in the write that clears the marker.
                        metadata.processing.advance(to: .complete, at: clock.now)
                        let finished = metadata.processing
                        metadata = try store.updateMetadata {
                            $0.microphoneRedoRequestedAt = nil
                            $0.processing = finished
                        }
                        scratch.discard(meetingID: metadata.id)
                        break
                    }
                    await cleanMicrophone(store: store, metadata: &metadata)
                    // Says the words have started: a local engine reports
                    // nothing until it finishes.
                    report(metadata, chunks: nil)
                    try await runTranscription(store: store, metadata: &metadata, settings: settings)
                    metadata.processing.advance(to: .diarizing, at: clock.now)
                case .diarizing:
                    try await runDiarization(store: store, metadata: &metadata, settings: settings)
                    metadata.processing.advance(to: .resolvingSpeakers, at: clock.now)
                case .resolvingSpeakers:
                    try await runSpeakerResolution(store: store, metadata: &metadata, settings: settings)
                    metadata.processing.advance(to: .enriching, at: clock.now)
                case .enriching:
                    // Recorded here rather than inside enrichment, which returns
                    // before it can say anything when every title and summary
                    // toggle is off. Whether a key is stored is a fact about the
                    // app, so the answer must not depend on which stage happened
                    // to ask, and it is re-read on every run so storing a key
                    // clears the notice.
                    await recordMissingKey(&metadata, settings: settings)
                    // Enrichment is the one part that needs the cloud, and it is
                    // not what makes a meeting readable. The archive (transcript.md,
                    // the calendar link and the mixdown the player reads) is
                    // written first, so a slow or failed summary request neither
                    // holds back playback and the markdown file nor leaves a
                    // lost connection at the end of a call with no transcript.md
                    // and no mixdown. The words are already on disk, and a
                    // failure of the request is still reported below.
                    try await finish(store: store, metadata: &metadata, settings: settings)
                    let renderedTitle = metadata.displayTitle
                    // The window reloads a meeting only when its stage changes,
                    // and the next change is after the request. `finish` saved
                    // what it wrote, so the player and the calendar title show
                    // while the summary is still being written.
                    onAudioArchived(metadata.id)
                    // A recording folded into an earlier one does not write a
                    // summary of its own: the conversation has one, written from
                    // all of its recordings. Read again from disk because the
                    // link can be made while this job runs.
                    let continuationOf = (try? store.readMetadata())?.mergedIntoMeetingID
                    var enrichmentFailure: (any Error)?
                    if continuationOf == nil {
                        let debts = summaryDebtGeneration[metadata.id, default: 0]
                        do {
                            let outcome = try await runEnrichment(
                                store: store, metadata: &metadata, settings: settings)
                            // The request read every recording the conversation had,
                            // so a debt recorded before it was sent is paid by it
                            // and a second request would repeat it.
                            if outcome == .wrote, summaryDebtGeneration[metadata.id, default: 0] == debts {
                                summaryRewritesOwed.remove(metadata.id)
                                quietSummaryDebts.remove(metadata.id)
                                // The person's request is answered too.
                                summariesAskedByPerson.remove(metadata.id)
                                _ = try? store.updateMetadata {
                                    $0.summaryNeedsRewrite = nil
                                    $0.summaryRewriteGivenUp = nil
                                    $0.summaryCoversParts = true
                                }
                            }
                        } catch {
                            enrichmentFailure = error
                        }
                    }
                    try await renderTranscriptAgain(
                        ifTitleChangedFrom: renderedTitle, store: store, metadata: &metadata)
                    if let enrichmentFailure { throw enrichmentFailure }
                    metadata.processing.advance(to: .complete, at: clock.now)
                    // Read once more, because a link made while the request was in
                    // flight also leaves this recording with no summary of its own.
                    if let parent = (try? store.readMetadata())?.mergedIntoMeetingID {
                        markSummaryOwed(repository.logicalMeeting(id: parent)?.id ?? parent)
                    }
                    // The decoded working copies are derived from audio that is
                    // never modified, so they are thrown away as soon as the
                    // meeting stops needing them.
                    scratch.discard(meetingID: metadata.id)
                case .complete, .failed:
                    break
                }
                // The stage worked, so the failures before it no longer count
                // against a later run of the same stage. Cleared only once that
                // is saved: a save that keeps failing after a paid request
                // would otherwise count as the first attempt every time, and
                // the request would be bought again without end.
                var finished = metadata
                finished.processing.clearAttempts(for: stage)
                try persist(finished, to: store)
                metadata = finished
                runAttempts[stage] = nil
                report(metadata, chunks: nil)
                diagnostics.record(
                    .processingStageFinished(
                        stage: stage, attempt: attempt,
                        seconds: clock.monotonicSeconds - (stageStarted ?? clock.monotonicSeconds)
                    ),
                    session: session, job: job
                )
            } catch {
                let failure = Self.processingError(
                    from: error, afterPaidResponse: paidResponses.contains(metadata.id))
                let attempts = (runAttempts[stage] ?? 0) + 1
                runAttempts[stage] = attempts
                // Only a failure that repeats counts toward the cap. Waiting
                // and Settings fixes are tried again whatever came before.
                let repeats = failure.cause.isCappedAtLaunch
                if repeats { metadata.processing.recordAttempt(for: stage) }
                let usedAllLaunches =
                    repeats && metadata.processing.attemptCount(for: stage) >= Self.maxAttemptsPerStage
                // Coded from the error as thrown. Categorising it first would
                // file every unrecognised failure under one local case.
                let code = DiagnosticCode(describing: error)
                diagnostics.record(
                    .processingStageFailed(
                        stage: stage, attempt: attempts,
                        code: code, retryable: failure.isRetryable
                    ),
                    session: session, job: job
                )
                // The code rides with the failure, so a diagnostic report
                // names the category without reading the message.
                //
                // `isRetryable` is whether this run tries the stage again, and
                // `cause` is what another attempt would change. Only a cause
                // that repeats the same result is capped: once its attempts
                // are used the message says Pipit stopped, because nothing
                // starts the stage again until the person presses Retry. Any
                // other cause is tried again at the next launch.
                let retriesNow =
                    failure.isRetryable && attempts < Self.maxAttemptsPerStage && !usedAllLaunches
                let outcome: FailureOutcome =
                    retriesNow ? .retryingNow : (usedAllLaunches ? .stopped : .retryAtLaunch)
                let recorded = ProcessingFailure(
                    stage: stage,
                    message: failure.message(outcome: outcome),
                    isRetryable: failure.isRetryable,
                    occurredAt: clock.now,
                    code: code,
                    cause: failure.cause
                )
                metadata.processing.recordFailure(recorded, at: clock.now)
                try? persist(metadata, to: store)
                Log.processing.error(
                    "stage \(stage.rawValue, privacy: .public) failed: \(failure.logSafeDescription, privacy: .public)"
                )
                report(metadata, chunks: nil)

                // A rate limit or a server error usually clears on its own, so the
                // stage is tried again here while attempts remain. Attempts are
                // bounded so a persistent outage stops asking.
                if retriesNow {
                    // The slot goes back first. A rate limit can ask for five
                    // minutes, and holding the one heavy-job slot through it
                    // kept a meeting that had just finished recording waiting
                    // on a job that was doing nothing at all.
                    if holdsSlot {
                        jobLock.release()
                        holdsSlot = false
                    }
                    await wait(retryDelay(after: failure, attempt: attempts))
                    metadata.processing.advance(to: stage, at: clock.now)
                    continue
                }
                onFailure(metadata.id, recorded)
                // Nothing else will read the decoded working copies now.
                scratch.discard(meetingID: metadata.id)
                _ = discardIfGone(metadata.id, store: store)
                return
            }
        }
        // The last stage advances to complete, which ends the loop without
        // coming back to the check at the top of it.
        if discardIfGone(metadata.id, store: store) { return }

        // Compaction runs strictly after `complete`: every model has read the
        // PCM at full fidelity by now. A failure leaves the segments as the
        // source and the startup sweep retries; it never fails the meeting.
        // The gate is re-checked the way every stage checks it: a recording
        // that started during enrichment must not share the disk with a
        // transcode and a bulk delete.
        if metadata.processing.state == .complete,
            hasStorageWork(store: store, metadata: metadata)
        {
            while gate.isBlocked {
                report(metadata, chunks: nil, detail: "Waiting until recording finishes")
                if holdsSlot {
                    jobLock.release()
                    holdsSlot = false
                }
                await gate.waitUntilAllowed()
                if !holdsSlot {
                    await jobLock.acquire()
                    holdsSlot = true
                }
            }
            // The gate wait above is as long as another call, so the move can
            // land before the transcode even starts.
            if discardIfGone(metadata.id, store: store) { return }
            await compactQuietly(meetingID: metadata.id, store: store)
            // Compaction is minutes of transcoding on a long meeting, and it
            // writes the archives through AtomicFile like everything else, so
            // a move landing inside it recreated the folder holding nothing but
            // audio.
            _ = discardIfGone(metadata.id, store: store)
        }

        // Last, because a rename moves the folder every path above writes into.
        // The title is final by now: enrichment has run, and the folder still
        // carries whatever was known when recording started. Skipped when
        // something else is in the folder too: a re-analysis queued on the job
        // slot captured this folder's paths before it started waiting.
        //
        // Not after redoing the microphone or after a trim, which are requests
        // to change a meeting that has long had its title and its folder.
        // Filing it now would apply rules written since to a meeting the user
        // never asked to move.
        if !conversationHeld(meetingID, besidesSelf: true), refilesFolder {
            // Before the rename: filing changes which directory the meeting is
            // in, and renaming works inside whichever that turns out to be.
            await placeInFolder(metadata: metadata, settings: settings)
            repository.settleFolderName(for: metadata)
            // The window holds the paths from before the move, and the player
            // may be playing from one of them.
            onAudioArchived(meetingID)
        }
    }

    // MARK: folders

    /// The folders as the model is shown them, or nothing when it is not being
    /// asked.
    ///
    /// A folder is described by its outside: what it is called, what it is for,
    /// what it files on its own, and the titles of a few meetings in it. The
    /// meetings themselves never leave the Mac for this.
    private func folderCatalogue(
        for metadata: MeetingMetadata, settings: AppSettings
    ) -> [EnrichmentFolder] {
        guard settings.enrichment.effectiveFolderReach.asksAModel else { return [] }
        guard metadata.acceptsFolderSuggestion else { return [] }
        let store = MeetingFolderStore(archive: repository.archive)
        return store.folders().map { folder in
            EnrichmentFolder(
                name: folder.name,
                about: folder.about,
                rule: folder.rule.isEmpty ? nil : FolderRuleSummary.text(folder.rule),
                recentTitles:
                    repository
                    .meetingMetadata(inFolder: folder.name, limit: 8)
                    .map(\.displayTitle)
            )
        }
    }

    /// Decides where a finished meeting belongs, records the answer, and files
    /// it when the answer is one that may file.
    ///
    /// The recurrence rungs run whatever the settings say, because they read
    /// metadata against metadata and cost nothing. Only the model rung is
    /// gated, and only it is barred from moving anything.
    private func placeInFolder(metadata: MeetingMetadata, settings: AppSettings) async {
        let candidates = pendingFolderCandidates.removeValue(forKey: metadata.id) ?? []
        guard metadata.acceptsFolderSuggestion else { return }
        let profiles = repository.folderProfiles()
        guard !profiles.isEmpty else { return }

        let facts = MeetingFacts(metadata: metadata)
        let suggestion =
            FolderMatcher.recurrence(of: facts, in: profiles, now: clock.now)
            ?? FolderMatcher.fromModel(
                candidates, meeting: facts, profiles: profiles,
                reach: settings.enrichment.effectiveFolderReach, now: clock.now
            )
        guard let suggestion else { return }

        // Written whether or not it files, because the pane shows it either way
        // and a filed meeting still says what put it there.
        if let found = repository.findMeeting(id: metadata.id) {
            try? found.store.writeFolderSuggestion(suggestion)
        }
        Log.storage.info(
            """
            folder suggestion meeting=\(metadata.logIdentifier, privacy: .public) \
            reason=\(suggestion.reason.rawValue, privacy: .public) \
            confidence=\(suggestion.confidence, privacy: .public)
            """
        )

        guard settings.enrichment.filesMatchingMeetings,
            FolderMatcher.mayFileWithoutAsking(suggestion, in: profiles)
        else { return }
        do {
            try repository.move(meetingID: metadata.id, toFolder: suggestion.folderName)
        } catch {
            // The meeting is readable where it is, so a folder that will not
            // take it is reported and the suggestion stays on the row.
            Log.storage.error(
                "filing failed: \(logSafeDescription(error), privacy: .public)"
            )
        }
    }

    /// Renames one meeting's folder to match its title, unless a job is in it.
    ///
    /// The entry every caller outside this actor uses. `process` settles its own
    /// meeting from its tail, where it still owns the folder.
    public func settleFolderName(meetingID: String) {
        guard !conversationHeld(meetingID, besidesSelf: false) else { return }
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            return
        }
        repository.settleFolderName(for: found.metadata)
    }

    /// Renames every finished meeting whose folder is out of date with its
    /// title, skipping any a job is writing into.
    public func settleFolderNames() {
        repository.settleFolderNames { self.conversationHeld($0, besidesSelf: false) }
    }

    /// Replaces a finished meeting's PCM segments with verified archives.
    /// Public entry for the startup sweep; `process` compacts inline.
    ///
    /// Counted as a job for as long as it runs, because it is one: minutes of
    /// transcoding that writes into the meeting's folder. Left out of `running`
    /// it was a writer nothing could stop, and a meeting trashed in the middle
    /// of the launch sweep came back holding audio and no metadata.
    public func compactAudio(meetingID: String) async {
        await compactJob(meetingID: meetingID)
        if retriesOwed.remove(meetingID) != nil {
            try? await retry(meetingID: meetingID)
        }
        // The job holds the recording in `running`, which a rewrite waits out,
        // and nothing else asks again when it ends.
        await payRewriteOwed(afterJobOn: meetingID)
    }

    private func compactJob(meetingID: String) async {
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else { return }
        guard hasStorageWork(store: found.store, metadata: found.metadata) else { return }
        guard !running.contains(meetingID) else { return }
        running.insert(meetingID)
        compacting.insert(meetingID)
        // Held as well as counted. It writes the archive files into the folder,
        // so a rename must not move the folder out from under it.
        holdFolder(meetingID)
        await waitForSlot()
        defer {
            running.remove(meetingID)
            compacting.remove(meetingID)
            releaseFolder(meetingID)
            jobLock.release()
        }
        // The wait for the slot is as long as a live recording, so the move can
        // land before the transcode starts. Checked the way every stage checks
        // it, rather than handing a folder that has gone to the compactor and
        // reading its failure out of the log.
        if discardIfGone(meetingID, store: found.store) { return }
        await compactQuietly(meetingID: meetingID, store: found.store)
        _ = discardIfGone(meetingID, store: found.store)
    }

    /// Compacts every meeting that still has PCM audio nothing will read, one
    /// at a time: finished ones, and ones that failed only at the summary.
    /// Those wait for this sweep rather than compacting as they fail, so Retry
    /// answers at once when the failure appears. Folded continuations are
    /// enumerated explicitly: the archive listing hides them, but their
    /// folders hold the only copy of the second half of a dropped call.
    public func compactPending() async {
        var candidates = repository.listMeetings()
            .filter { $0.processingState == .complete || $0.processingState == .failed }
            .map(\.id)
        candidates.append(contentsOf: repository.mergedMeetingIDs())
        for meetingID in candidates {
            await compactAudio(meetingID: meetingID)
        }
    }

    /// Whether the stages have this meeting's own tracks to work on.
    private static func canProcess(store: MeetingStore, metadata: MeetingMetadata) -> Bool {
        guard metadata.processing.state != .complete else { return true }
        if awaitsTracks(store: store, metadata: metadata) {
            Log.processing.notice("meeting not processed: its tracks are not on this Mac")
            return false
        }
        do {
            try store.layout.ownRawFiles()
            return true
        } catch {
            // Processing would write into the original's files.
            Log.processing.error("copied meeting not processed: \(logSafeDescription(error), privacy: .public)")
            return false
        }
    }

    /// Whether a meeting is still to be processed and its tracks are elsewhere:
    /// it was synced from another Mac before that Mac finished, or restored from
    /// a backup, which leaves them out. Every stage would find nothing to do and
    /// the meeting would be marked complete with no transcript.
    private static func awaitsTracks(store: MeetingStore, metadata: MeetingMetadata) -> Bool {
        metadata.processing.state != .complete && metadata.rawFilesRemovedAt == nil && !store.hasRawFiles(metadata)
    }

    /// Whether a finished meeting's files are still to be reduced to what it
    /// keeps.
    private func hasStorageWork(store: MeetingStore, metadata: MeetingMetadata) -> Bool {
        RawFileRemover.hasWork(
            store: store, metadata: metadata, retention: settingsProvider().rawFileRetention, now: clock.now)
            || AudioCompactor.hasWork(store: store, metadata: metadata)
    }

    /// Returns whether the files are gone. Detached for the reason the
    /// transcode is: checking the recording decodes all of the meeting's audio.
    private func removeRawFiles(store: MeetingStore) async -> Bool {
        let remover = RawFileRemover(clock: clock)
        let retention = settingsProvider().rawFileRetention
        do {
            let outcome = try await Task.detached(priority: .utility) {
                try remover.remove(store: store, retention: retention)
            }.value
            switch outcome {
            case .removed:
                Log.processing.info("raw files removed")
                return true
            case .kept(let reason):
                Log.processing.notice("raw files kept: \(reason.rawValue, privacy: .public)")
            case .nothingToDo: break
            }
        } catch {
            Log.processing.error(
                "raw files not removed: \(logSafeDescription(error), privacy: .public)"
            )
        }
        return false
    }

    /// The transcode is minutes of synchronous CPU work for a long meeting, so
    /// it runs detached rather than on this actor's executor: the job slot is
    /// already held, and the actor must stay free to answer a rename or a line
    /// correction from the panel while the encode runs.
    ///
    /// A meeting whose raw files are due to go loses them here. One whose
    /// recording could not be shown to hold everything keeps them, and is
    /// compacted like any other.
    private func compactQuietly(meetingID: String, store: MeetingStore) async {
        if await removeRawFiles(store: store) {
            onAudioArchived(meetingID)
            return
        }
        let compactor = AudioCompactor(clock: clock)
        do {
            let outcome = try await Task.detached(priority: .utility) {
                try compactor.compact(store: store)
            }.value
            if outcome == .compacted {
                Log.processing.info("audio compacted")
            }
            // Not only `.compacted`: an archive written with no segments left
            // to delete answers `.alreadyCompacted`, and it still changed the
            // metadata a window is holding.
            if outcome != .nothingToDo {
                onAudioArchived(meetingID)
            }
        } catch {
            Log.processing.error(
                "audio compaction failed: \(logSafeDescription(error), privacy: .public)"
            )
        }
    }

    /// How long to wait before attempting a stage again. The server's own
    /// `Retry-After` wins when it sent one.
    private func retryDelay(after failure: ProcessingError, attempt: Int) -> TimeInterval {
        if case .rateLimited(let retryAfter) = failure, let retryAfter {
            return min(max(retryAfter, 0), Self.maxRetryDelaySeconds)
        }
        if case .languageModel(_, .rateLimited(let retryAfter)) = failure, let retryAfter {
            return min(max(retryAfter, 0), Self.maxRetryDelaySeconds)
        }
        let index = min(max(attempt - 1, 0), Self.retryDelaysSeconds.count - 1)
        return Self.retryDelaysSeconds[index]
    }

    private func notePaidResponse(_ meetingID: String) {
        paidResponses.insert(meetingID)
    }

    /// Retries a failed meeting from the stage that failed.
    ///
    /// A meeting already in flight is left alone: rewriting its stage from here
    /// would be overwritten by the run that is mid-request anyway. One that is
    /// only being compacted is retried when that ends.
    public func retry(meetingID: String) async throws {
        guard !running.contains(meetingID) else {
            if compacting.contains(meetingID) { retriesOwed.insert(meetingID) }
            return
        }
        // Same reason as process: a meeting folded into an earlier one is hidden
        // from the archive, and refusing it here made the Retry button on its own
        // failure notification a silent no-op.
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            return
        }
        // Refused before the stage is changed, or it would read as running.
        if Self.awaitsTracks(store: found.store, metadata: found.metadata) {
            throw ProcessingError.localProcessingFailed(
                reason: "This meeting's audio is not on this Mac.", retryable: false, cause: .sameResultEachTime)
        }
        var metadata = found.metadata
        guard metadata.processing.state == .failed, let stage = metadata.processing.resumeStage else {
            await process(meetingID: meetingID)
            return
        }
        // An import that failed at `finalizing` never wrote whole audio. The
        // stage loop treats `finalizing` as done work, so retrying walked
        // straight past it and finished the meeting on the fraction that was
        // read. Reading the file again is the only fix, and the user has to
        // start it.
        if metadata.source == .imported, stage == .finalizing {
            throw ProcessingError.localProcessingFailed(
                reason: "The imported file could not be read to the end. Import it again.",
                retryable: false, cause: .sameResultEachTime
            )
        }
        // The person asked, so the stage gets its attempts again. Past the cap
        // it had one, and a failure that repeats stopped after a single try.
        metadata.processing.clearAttempts(for: stage)
        metadata.processing.advance(to: stage, at: clock.now)
        try? persist(metadata, to: found.store)
        await process(meetingID: meetingID)
    }

    /// Cleans a finished meeting's microphone again with the canceller this
    /// build ships, and transcribes only that track again.
    ///
    /// For a meeting recorded before the canceller improved, or cleaned under an
    /// older rule: the remote track's words can still sit under the local user's
    /// name, and the cleaning pass otherwise runs once per meeting.
    ///
    /// Kept: everything about the call audio. Its words, the diarization runs, the
    /// names on its speakers, the local user's name, titles, notes and the
    /// summary. Echo only reaches the microphone, so none of that can have
    /// changed. Redone: `cleaningOutcome` and the cleaned track, the
    /// microphone's raw transcription and alignments, `speech.json` (measured
    /// on whichever microphone the words are read from), the assembled
    /// transcript and its markdown, and the mixdown.
    ///
    /// Corrections and line cuts on microphone lines are removed. They are keyed
    /// to seconds and chunks of the old words and have nothing to attach to in
    /// the new ones.
    ///
    /// The files that are replaced are copied under `backups` first. This
    /// validates and backs up, then marks the meeting and hands it to `process`,
    /// which does the work as a resumable `transcribing` stage. A crash or a
    /// failure leaves the meeting waiting at that stage with the marker set. A
    /// quit is finished by the launch sweep. A failure is finished by the sweep
    /// while attempts remain and by Retry after that. Until the new microphone is
    /// transcribed the meeting reads the old transcript.
    public func redoMicrophone(meetingID: String, backups: URL) async throws {
        guard !hasUnfinishedTrim(meetingID) else { throw MicrophoneRedoError.busy }
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            throw StorageError.meetingNotFound(id: meetingID)
        }
        guard !running.contains(meetingID), foldersHeld[meetingID] == nil else {
            throw MicrophoneRedoError.busy
        }
        let store = found.store
        let metadata = (try? store.readMetadata()) ?? found.metadata
        guard metadata.source.micTrackIsLocalUser else { throw MicrophoneRedoError.oneTrack }
        guard store.hasRawFiles(metadata) else { throw MicrophoneRedoError.tracksNotKept }
        guard metadata.processing.state == .complete, metadata.microphoneRedoRequestedAt == nil
        else { throw MicrophoneRedoError.notFinished }
        let timeline = try store.readTimeline()
        // Both tracks as recorded, and call audio that carried sound. A meeting
        // whose call audio never reached its track has the whole call on the
        // microphone, which is diarized rather than cleaned, and redoing it
        // would only transcribe the same audio again.
        guard
            !store.rawTrackAudioLocation(track: .mic, metadata: metadata, timeline: timeline).isEmpty,
            !store.rawTrackAudioLocation(track: .remote, metadata: metadata, timeline: timeline).isEmpty,
            micHoldsLocalUserAlone(metadata, evidence: store.readSpeechEvidence())
        else { throw MicrophoneRedoError.noRemoteAudio }

        // Before anything is replaced, and a failure to copy stops here.
        try store.layout.ownRawFiles()
        let now = clock.now
        try Reprocessing.backUp(
            store: store, files: Reprocessing.microphoneDerivedFiles(store: store),
            to: Reprocessing.backupDirectory(under: backups, meetingID: metadata.id, at: now)
        )
        try store.updateMetadata {
            $0.microphoneRedoRequestedAt = now
            // Clearing the outcome is what lets the cleaner run. The cleaned
            // track itself is replaced or removed by the cleaner, so a reader
            // is never pointed at a file that is not there.
            $0.cleaningOutcome = nil
            $0.processing.advance(to: .transcribing, at: now)
            $0.processing.attempts[ProcessingState.transcribing.rawValue] = nil
        }
        Log.processing.info(
            "microphone redo started meeting=\(metadata.logIdentifier, privacy: .public)"
        )
        await process(meetingID: meetingID)
    }

    /// The transcribing stage of a microphone redo.
    ///
    /// Ordered so that every interruption leaves the meeting readable and the
    /// next run can carry on. The old microphone transcription is dropped
    /// before the cleaner runs, and only while the outcome is still unrecorded,
    /// so words from the new microphone are never dropped by a resumed run and
    /// words from the old one are never left standing beside it. Until the new
    /// transcript is assembled, `transcript.json` still holds the old lines.
    private func runMicrophoneRedo(
        store: MeetingStore, metadata: inout MeetingMetadata, settings: AppSettings
    ) async throws {
        if metadata.cleaningOutcome == nil {
            try dropMicrophoneTranscription(store: store)
            await cleanMicrophone(store: store, metadata: &metadata)
            report(metadata, chunks: nil)
        }
        try await runTranscription(
            store: store, metadata: &metadata, settings: settings, onlyTrack: .mic
        )
        try await reassembleAfterMicrophoneRedo(store: store, metadata: metadata)
    }

    /// Removes what the previous microphone produced: its raw chunks with their
    /// alignments and stored responses, and the speech evidence measured on it.
    ///
    /// The alignments go first. A chunk is aligned only when none is on disk,
    /// and a chunk identifier can come back the same, so a file left behind by
    /// a crash here would be read as the new chunk's timings.
    private func dropMicrophoneTranscription(store: MeetingStore) throws {
        let layout = store.layout
        let manager = FileManager.default
        var raw = try store.readRawTranscript()
        let micChunks = raw.chunks.filter { $0.track == .mic }
        for chunk in micChunks {
            try? manager.removeItem(at: layout.alignmentFile(chunkID: chunk.id))
            if let response = chunk.rawResponseFile {
                try? manager.removeItem(at: layout.rawFiles.appendingPathComponent(response))
            }
        }
        let prefix = "\(CaptureTrack.mic.rawValue)_"
        for name in (try? manager.contentsOfDirectory(atPath: layout.alignments.path)) ?? []
        where name.hasPrefix(prefix) {
            try? manager.removeItem(at: layout.alignments.appendingPathComponent(name))
        }
        if !micChunks.isEmpty {
            raw.chunks.removeAll { $0.track == .mic }
            try store.writeRawTranscript(raw)
        }
        try? manager.removeItem(at: layout.speechEvidence)
    }

    /// Puts the new microphone words into the transcript, the markdown and the
    /// mixdown, with the call audio exactly as it was.
    private func reassembleAfterMicrophoneRedo(
        store: MeetingStore, metadata: MeetingMetadata
    ) async throws {
        var speakers = try store.readSpeakerMap()
        let removed = speakers.removeMicrophoneLineEdits()
        if removed > 0 {
            try store.writeSpeakerMap(speakers)
            Log.processing.info(
                "microphone redo removed line edits count=\(removed, privacy: .public)"
            )
        }
        let evidence = store.readSpeechEvidence()
        let transcript = makeAssembler().assemble(
            raw: try store.readRawTranscriptForAssembly(),
            diarization: try store.readRawDiarization(),
            speech: evidence,
            sensors: await sensorRecord(store: store, metadata: metadata),
            micTrackIsLocalUser: micHoldsLocalUserAlone(metadata, evidence: evidence),
            generatedAt: clock.now
        )
        try store.writeCanonicalTranscript(transcript)
        await recordLocalUserOccurrence(
            meetingID: metadata.id, transcript: transcript, speakers: speakers
        )
        if micHoldsLocalUserAlone(metadata, evidence: evidence) {
            await checkMicrophoneVoices(store: store, metadata: metadata, settings: settingsProvider())
        }
        try await rerenderMarkdown(store: store, metadata: metadata)

        // The mixdown holds the microphone, so it holds the old one. Replaced
        // by the mixer only once the new file is whole, and a failure leaves
        // the old mixdown in place. Detached for the reason the cleaner is.
        let timeline = try store.readTimeline()
        let microphone = store.trackAudioLocation(track: .mic, metadata: metadata, timeline: timeline)
        let remote = store.trackAudioLocation(track: .remote, metadata: metadata, timeline: timeline)
        let destination = store.layout.recordingAudio
        let mixed = await Task.detached(priority: .utility) {
            do {
                try AudioMixer().mix(mic: microphone, remote: remote, to: destination)
                return true
            } catch {
                return false
            }
        }.value
        if !mixed { Log.processing.notice("mixdown not rebuilt after microphone redo") }
    }

    /// The titles this pipeline writes, laid over the ones on disk: a title a
    /// person typed meanwhile is kept.
    private static func mergeTitles(from metadata: MeetingMetadata, into current: inout MeetingMetadata) {
        current.titles.ai = metadata.titles.ai
        current.titles.calendar = metadata.titles.calendar ?? current.titles.calendar
    }

    /// Writes back only the fields this pipeline owns.
    ///
    /// The user can rename a meeting or edit its notes while a request is in
    /// flight. Writing the whole copy that was read before the request would
    /// silently discard that edit.
    private func persist(_ metadata: MeetingMetadata, to store: MeetingStore) throws {
        guard (try? store.readMetadata()) != nil else {
            // No metadata.json is either a job whose first write this is, or a
            // meeting somebody trashed underneath it. The folder tells the two
            // apart, and writing into a trashed meeting recreates it.
            guard FileManager.default.fileExists(atPath: store.layout.root.path) else { return }
            try store.writeMetadata(metadata)
            return
        }
        // Through updateMetadata so the read and the write are one operation: a
        // rename landing between them would otherwise be overwritten.
        try store.updateMetadata { current in
            current.processing = metadata.processing
            // Not the duration: it is read once at the start of the job, and
            // folding a reconnected meeting into this one rewrites it on disk
            // meanwhile. Writing the snapshot back reported twenty minutes for
            // a meeting the app had recorded forty-five of. finish() derives it
            // from the timeline at the end.

            Self.mergeTitles(from: metadata, into: &current)
            current.descriptionText = current.descriptionText ?? metadata.descriptionText
            current.calendar = current.calendar ?? metadata.calendar
            for participant in metadata.participants
            where !current.participants.contains(where: {
                ParticipantNames.samePerson($0.displayName, participant.displayName)
            }) {
                current.participants.append(participant)
            }
        }
    }

    /// Resumes everything interrupted, called at launch.
    public func resumeInterrupted() async {
        for summary in repository.listMeetings() {
            guard summary.processingState != .complete else { continue }
            guard summary.processingState != .recording else { continue }
            if isWaitingForRetry(meetingID: summary.id, includingMerged: false) { continue }
            await process(meetingID: summary.id)
        }
        // Meetings folded into an earlier one are hidden from the listing, and
        // their own folder is the only copy of the audio a reconnection
        // recorded: without this a quit or a crash part-way through left the
        // second half of a dropped call untranscribed with nothing to resume it.
        for meetingID in repository.mergedMeetingIDs() {
            if isWaitingForRetry(meetingID: meetingID, includingMerged: true) { continue }
            await process(meetingID: meetingID)
        }
    }

    /// Whether a failed meeting has used every attempt, so the launch sweep
    /// leaves it for the Retry button. Without this, each launch gave it one
    /// more attempt, without limit.
    private func isWaitingForRetry(meetingID: String, includingMerged: Bool) -> Bool {
        repository.findMeeting(id: meetingID, includingMerged: includingMerged)?
            .metadata.processing.isOutOfAttempts ?? false
    }

    // MARK: - stages

    /// Whether the microphone track holds the local user and nobody else.
    ///
    /// The source says whether it should. The recording says whether it did,
    /// and the two came apart on a Google Meet call whose process tap wrote
    /// thirty-one minutes of digital zero: the call audio never reached its own
    /// track, the room reached the microphone, and six people arrived on the
    /// track this app calls the local user by construction. Every stage that
    /// treats the microphone as one known person asks here first.
    ///
    /// Unmeasured means the source decides, which is what every meeting
    /// recorded before the measurement existed already does.
    private func micHoldsLocalUserAlone(
        _ metadata: MeetingMetadata, evidence: SpeechEvidence?
    ) -> Bool {
        guard metadata.source.micTrackIsLocalUser else { return false }
        guard let evidence else { return true }
        return evidence.remoteCarriesSignal
    }

    /// Which track holds people whose identity has to be worked out.
    ///
    /// On a remote call it is the meeting audio: the microphone holds the local
    /// user by construction, and taking them out of the diarization problem
    /// measured 97% attribution against 84% for diarizing a mixdown. An
    /// in-person or imported recording has one track holding everyone.
    ///
    /// A remote call whose remote track never reached the track is the third case,
    /// and it reads as the second: the microphone holds everybody, so it is the
    /// track with people to find. Diarizing the silent one instead returns no
    /// clusters, and the words then sit on a key that means the local user.
    private func diarizedTrack(
        _ metadata: MeetingMetadata, evidence: SpeechEvidence?
    ) -> CaptureTrack {
        micHoldsLocalUserAlone(metadata, evidence: evidence) ? .remote : .mic
    }

    /// Takes the call audio out of the microphone before anything reads it.
    ///
    /// A call on speakers puts the call audio back into the microphone through the
    /// air. On the Slack huddle this was measured on, the call audio was 81% of
    /// the words the microphone carried.
    ///
    /// Every stage from here on takes its audio through `trackAudioLocation`,
    /// and the cleaner switches that over. Transcription, the speech evidence,
    /// diarization, voice enrolment and the mixdown all read the cleaned track
    /// without knowing it exists.
    ///
    /// This never fails the meeting. A throw is recorded and the microphone is
    /// read as it was captured, which is what every meeting recorded before the
    /// cleaner existed already does.
    private func cleanMicrophone(store: MeetingStore, metadata: inout MeetingMetadata) async {
        // The outcome is the record that the question was answered, and it is
        // written whatever the answer, so it alone decides whether this runs.
        // `cleanedMic` is deliberately not asked as well. It is set only by a
        // run that reached `.cleaned`, and a crash between the file landing and
        // the outcome being written would leave a meeting reading a cleaned
        // track that nothing on disk accounts for. Re-entry is safe. `clean`
        // subtracts from the recording rather than from its own output, and it
        // clears the earlier record before anything on disk moves.
        guard metadata.cleaningOutcome == nil else { return }
        // The stage is named for transcription and this runs before any of it,
        // so without a line here the panel shows "Transcribing" and no motion
        // for the minutes a long meeting takes to decode, cancel and encode.
        // A recording with no call audio has no echo to remove, and the
        // cleaner settles that at once.
        if metadata.source.capturesRemoteAudio { report(metadata, chunks: nil) }
        // Detached for the reason the transcode is. `clean` decodes both
        // tracks, cancels every 10 ms block and encodes the whole microphone
        // with nothing to suspend on, which is minutes of CPU for a long
        // meeting. On this actor's executor those are minutes in which Move to
        // Trash, a speaker rename and a line correction all wait. Every input
        // is Sendable, and the meeting's own copy comes back with the outcome.
        let cleaner = MicrophoneCleaner(clock: clock)
        let snapshot = metadata
        // Read off the raw microphone before the canceller touches it. The
        // decision to keep the cleaned track is judged on the windows that
        // held the user's speech, and the cleaned track no longer holds the
        // speech that was over the call audio.
        let speech = await rawMicrophoneSpeech(store: store, metadata: metadata)
        // A stopped job has not answered the question. Recording the fallback
        // judgement would settle it for good, since the outcome below is what
        // keeps this from running again.
        if Task.isCancelled { return }
        let outcome: CleaningOutcome
        do {
            let pass = try await Task.detached(priority: .utility) {
                var carried = snapshot
                let outcome = try cleaner.clean(
                    store: store, metadata: &carried, timeline: try store.readTimeline(),
                    microphoneSpeech: speech
                )
                return (outcome, carried)
            }.value
            outcome = pass.0
            metadata = pass.1
        } catch {
            Log.processing.error(
                "microphone cleaning failed: \(logSafeDescription(error), privacy: .public)"
            )
            outcome = .failed
            // The copy the pass was carrying goes with the throw, and the write
            // below re-reads the meeting from disk anyway, where `clean` has
            // already cleared any record of a cleaned track.
        }
        // Two derived artefacts survive a run that stopped part-way, and
        // neither records which microphone it was made from. Both are dealt
        // with here, before anything reads them.
        //
        // The decoded working copies in Caches are keyed by meeting and track
        // alone and are handed back without being read, so one an earlier run
        // exported would be transcribed in place of the track this run wrote.
        // Discarded whatever the outcome, because the stale copy can be of
        // either microphone. A run that cleaned and then stopped leaves a
        // cleaned export behind for a run that goes on to decide against
        // cleaning. One re-export closes both directions.
        scratch.discard(meetingID: metadata.id)
        // The speech evidence goes only when the microphone actually changed.
        // `measureSpeech` returns early whenever `speech.json` is there, so
        // evidence measured on the recording would be read against words
        // transcribed from the cleaned track, and a high echo reading on a
        // window of genuine double talk is what drops a line the user spoke.
        // Kept on every other outcome, because rebuilding it costs a decode of
        // both tracks and a detector pass, and on a machine whose detector has
        // since been removed the rebuilt file carries no speech series at all.
        if outcome == .cleaned {
            try? FileManager.default.removeItem(at: store.layout.speechEvidence)
        }
        // Written through the store rather than into the copy above. `clean`
        // replaces that copy with what it read back from disk, so a field set
        // beforehand is dropped, and `persist` carries only the fields this
        // pipeline owns, which do not include this one.
        do {
            metadata = try store.updateMetadata { $0.cleaningOutcome = outcome }
        } catch {
            Log.processing.notice(
                "cleaning outcome not recorded: \(logSafeDescription(error), privacy: .public)"
            )
        }
    }

    /// The detector's reading of the microphone as it was recorded, for the
    /// cleaner's decision. Nil where the cleaner has nothing to subtract, where
    /// there is no detector, or where it failed, and the decision is then made
    /// on levels alone.
    private func rawMicrophoneSpeech(
        store: MeetingStore, metadata: MeetingMetadata
    ) async -> MicrophoneSpeech? {
        guard metadata.source.micTrackIsLocalUser, backends.voiceActivity != nil,
            let timeline = try? store.readTimeline()
        else { return nil }
        let microphone = store.rawTrackAudioLocation(
            track: .mic, metadata: metadata, timeline: timeline
        )
        let reference = store.rawTrackAudioLocation(
            track: .remote, metadata: metadata, timeline: timeline
        )
        // The cleaner returns before it judges anything on either of these.
        guard !microphone.isEmpty, !reference.isEmpty else { return nil }
        await prepareVoiceDetector()
        return try? await MicrophoneSpeech.measure(
            microphone: microphone, detector: backends.voiceActivity
        )
    }

    /// Installs the voice detector if it is missing. A failure is logged and
    /// leaves the caller to work without one.
    ///
    /// The detector by name, and 1.1 MB of it. The rule that voice memory
    /// may wait for an install but never start one is about not pulling
    /// gigabytes onto a machine that chose the cloud. This is a correctness
    /// guard on the transcript the user asked for, every configuration
    /// already requires it, and the catch-up exists for machines installed
    /// before the unit did.
    private func prepareVoiceDetector() async {
        guard let prepare = backends.prepareVoiceActivity else { return }
        do {
            try await prepare()
        } catch {
            Log.processing.notice(
                "voice detector unavailable: \(logSafeDescription(error), privacy: .public)"
            )
        }
    }

    /// Transcribes every track that needs words.
    ///
    /// The microphone track when it is the local user, and the diarized track
    /// whenever the diarization backend does not return words of its own. The
    /// cloud diarizer transcribes as it diarizes; the local one decides speakers
    /// only, so its track is transcribed here.
    ///
    /// `onlyTrack` limits it to one track, which is how the microphone is
    /// transcribed again with the remote track's words left as they are.
    private func runTranscription(
        store: MeetingStore, metadata: inout MeetingMetadata, settings: AppSettings,
        onlyTrack: CaptureTrack? = nil
    ) async throws {
        let transcriber = backends.transcription(settings, settings.models.transcription)
        let diarizer = backends.diarization(settings, settings.models.diarization)

        // Before the first question that depends on it. Which track holds the
        // unknown people is now measured rather than assumed, and transcription
        // is the first stage to ask; measuring inside diarization, where this
        // used to sit, would let the two stages answer differently on the same
        // recording. It writes once and returns early when the file is there,
        // so diarization's own call stays a no-op.
        await measureSpeech(store: store, metadata: metadata)
        let evidence = store.readSpeechEvidence()

        var tracks: [CaptureTrack] = []
        if metadata.source.micTrackIsLocalUser { tracks.append(.mic) }
        // The cloud diarizer transcribes as it diarizes, so its words serve when
        // it is also the transcription backend. They must not serve when the
        // user chose to transcribe on this Mac: taking them would mean the remote
        // track's audio is transcribed in the cloud regardless of that choice, and
        // an imported recording, whose only track is the diarized one, would not
        // be transcribed locally at all.
        if !diarizer.producesTranscript || transcriberOwnsWords(settings) {
            let track = diarizedTrack(metadata, evidence: evidence)
            if !tracks.contains(track) { tracks.append(track) }
        }
        if let onlyTrack { tracks.removeAll { $0 != onlyTrack } }
        guard !tracks.isEmpty else { return }

        if transcriber.isLocal { try await prepareLocalModels(metadata: metadata) }
        let timeline = try store.readTimeline()
        let existing = try store.readRawTranscript()
        // Reset before alignment too, which reports its own chunks.
        defer { trackShare = .whole }
        for (index, track) in tracks.enumerated() {
            trackShare = TrackShare(index: index, count: tracks.count)
            let location = store.trackAudioLocation(track: track, metadata: metadata, timeline: timeline)
            guard !location.isEmpty else { continue }
            // One track's words come from one backend. A failed cloud run that
            // the user retried after switching to Local resumed at this stage,
            // and the resume guards match on chunk identifier, which the two
            // paths namespace differently: both sets landed on the same track as
            // `.words` and the meeting was assembled twice, once in each
            // model's phrasing. Near-duplicate merging only catches pairs that
            // group turns the same way, which two different decoders do not.
            let foreign = existing.chunks(track: track, purpose: .words)
                .contains { $0.model != transcriber.identifier }
            if foreign {
                Log.processing.notice(
                    "track \(track.rawValue, privacy: .public) already transcribed by another backend, keeping those words"
                )
                continue
            }
            if transcriber.limits.requiresChunking {
                try await runChunks(
                    store: store, metadata: &metadata, track: track, location: location,
                    model: transcriber.identifier,
                    configuration: ChunkPlanner.Configuration.fitting(
                        transcriber.limits, timing: transcriber.timing
                    ),
                    // A local engine is one process on one Neural Engine, so
                    // its chunks go one at a time; the cloud takes three.
                    concurrency: transcriber.isLocal ? 1 : nil
                ) { [meetingID = metadata.id] url, _ in
                    let output = try await transcriber.transcribe(audio: url, progress: { _ in })
                    if !transcriber.isLocal { await self.notePaidResponse(meetingID) }
                    return output
                }
            } else {
                try await runWholeTrack(
                    store: store, metadata: &metadata, track: track,
                    location: location, timeline: timeline, backend: transcriber
                )
            }
        }

        trackShare = .whole
        // A text-only backend's words cannot reach the timeline until they
        // carry timings; recover them now, while this stage's retry semantics
        // still apply.
        try await alignTextChunks(store: store, metadata: &metadata)
    }

    /// Forces timings onto every chunk whose model returned text alone.
    ///
    /// Idempotent: a chunk with an alignment on disk is skipped, so a resumed
    /// run aligns only what the interruption left. A chunk the aligner refuses
    /// (no monotonic path) gets a coarse whole-chunk alignment written instead:
    /// the words still reach the timeline at chunk precision, and the refusal
    /// does not fail a meeting whose words are already safe on disk.
    private func alignTextChunks(
        store: MeetingStore, metadata: inout MeetingMetadata
    ) async throws {
        let raw = try store.readRawTranscript()
        let pending = raw.chunks.filter {
            $0.text != nil && $0.purpose == .words && !store.hasAlignment(chunkID: $0.id)
        }
        guard !pending.isEmpty else { return }
        guard let aligner = backends.aligner else {
            Log.processing.notice(
                "no aligner configured; \(pending.count, privacy: .public) text chunks keep chunk-level timing"
            )
            return
        }
        // The aligner specifically, not whatever the current settings need:
        // these chunks were written by whichever model was chosen at the time,
        // and a switch since then would install the wrong unit and leave the
        // stage throwing.
        do {
            try await backends.prepareAligner?()
        } catch {
            // A model that would not download is not a refusal. Swallowing it
            // completed the meeting with one five-minute utterance per chunk,
            // each attributed whole to a single speaker, and nothing revisits
            // a finished meeting: this stage is the only caller of alignment.
            // Failing keeps it retryable, which is the only recovery: the
            // meeting has no canonical transcript yet, so Rebuild Transcript
            // is unavailable to it.
            Log.processing.error(
                "aligner unavailable: \(logSafeDescription(error), privacy: .public)"
            )
            throw ProcessingError.localProcessingFailed(
                reason: Self.timingModelDownloadFailure,
                retryable: true, cause: .clearsByWaiting
            )
        }

        let timeline = try store.readTimeline()
        let exporter = ChunkExporter()
        let workingDirectory = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: store.layout.root,
            create: true
        )
        defer { try? FileManager.default.removeItem(at: workingDirectory) }
        // Resolved per track the same way transcription resolves it, so a
        // meeting whose segments have been compacted into per-track archives
        // aligns from the archive rather than from a directory that is gone.
        var locations: [CaptureTrack: TrackAudioLocation] = [:]

        for (index, chunk) in pending.enumerated() {
            report(
                metadata, chunks: (index + 1, pending.count),
                detail: "Aligning transcript timings"
            )
            guard let text = chunk.text else { continue }
            // The chunk's audio span, re-exported from the immutable segments
            // exactly as the transcription export cut it.
            let leadIn = timeline.leadIn(track: chunk.track)
            let plan = ChunkPlan(
                index: index + 1,
                start: chunk.timelineOffset - leadIn,
                end: chunk.timelineOffset - leadIn + chunk.durationSeconds,
                overlapEnd: 0
            )
            let location =
                try locations[chunk.track]
                ?? store.trackAudioLocation(
                    track: chunk.track, metadata: store.readMetadata(), timeline: timeline
                )
            locations[chunk.track] = location
            let audioURL = workingDirectory.appendingPathComponent("\(chunk.id).m4a")
            let frames = try exporter.export(
                plan: plan, segments: location.segments, segmentsDirectory: location.directory,
                to: audioURL
            )
            defer { try? FileManager.default.removeItem(at: audioURL) }
            guard frames > 0 else { continue }

            do {
                let segments = try await aligner.align(audio: audioURL, text: text)
                try store.writeAlignment(
                    ChunkAlignment(aligner: aligner.identifier, alignedAt: clock.now, segments: segments),
                    chunkID: chunk.id
                )
            } catch let refusal as TranscriptAlignmentRefused {
                // Recorded as a refusal rather than as timings, so a later
                // build with a better aligner can tell the difference and try
                // again. Assembly falls back to whole-chunk timing either way.
                Log.processing.notice(
                    "alignment refused for one chunk, keeping chunk-level timing: \(refusal.reason, privacy: .public)"
                )
                try store.writeAlignment(
                    ChunkAlignment(
                        aligner: aligner.identifier, alignedAt: clock.now,
                        segments: [], refused: true
                    ),
                    chunkID: chunk.id
                )
            } catch {
                // Something broke rather than refused: a missing model, an
                // unreadable export. Nothing is written, so the next run tries
                // again, and assembly meanwhile reads the chunk as untimed.
                Log.processing.notice(
                    "alignment failed for one chunk: \(logSafeDescription(error), privacy: .public)"
                )
            }
        }
    }

    /// Sends a whole track in one request.
    ///
    /// The local transcriber has no request limits and holds timestamps
    /// monotonic over a 65-minute file, so there is nothing to chunk and no
    /// boundary to de-duplicate. One raw chunk per track keeps the stored shape
    /// identical to the cloud path.
    private func runWholeTrack(
        store: MeetingStore,
        metadata: inout MeetingMetadata,
        track: CaptureTrack,
        location: TrackAudioLocation,
        timeline: RecordingTimeline,
        backend: any TranscriptionBackend
    ) async throws {
        var raw = try store.readRawTranscript()
        let chunkID = "\(track.rawValue)_full"
        guard !raw.chunks.contains(where: { $0.id == chunkID }) else { return }
        guard
            let audio = try scratch.trackAudio(
                meetingID: metadata.id, track: track, segments: location.segments,
                segmentsDirectory: location.directory
            )
        else { return }

        let meetingID = metadata.id
        let title = metadata.displayTitle
        let state = metadata.processing.state
        let progress = onProgress
        let share = trackShare
        let output = try await backend.transcribe(audio: audio) { fraction in
            progress(
                Progress(
                    meetingID: meetingID, state: state, completedChunks: 0, totalChunks: 0,
                    title: title, fraction: share.of(fraction), detail: nil
                ))
        }
        if !backend.isLocal { notePaidResponse(meetingID) }

        let textOnly = output.segments.isEmpty && !output.text.isEmpty
        try Self.requireTranscribedOrSilent(
            response: output, audio: audio, chunkID: chunkID, purpose: .words,
            microphoneIsMissing: Self.microphoneIsMissing(
                track: track, timeline: timeline
            )
        )
        let looping = try Self.dropIfLooping(
            response: output, chunkID: chunkID, purpose: .words,
            isLastAttempt: metadata.processing.attemptCount(for: .transcribing) + 1
                >= Self.maxAttemptsPerStage,
            scope: .wholeTrack
        )
        raw.chunks.append(
            RawTranscriptChunk(
                id: chunkID,
                track: track,
                timelineOffset: timeline.leadIn(track: track),
                durationSeconds: output.durationSeconds ?? location.seconds,
                model: backend.identifier,
                responseFormat: Self.localResponseFormat(for: backend.timing),
                segments: looping ? [] : output.segments,
                text: looping || !textOnly ? nil : output.text,
                rawResponseFile: nil
            ))
        try store.writeRawTranscript(raw)
    }

    /// Fails a chunk whose response carried neither segments nor text, unless
    /// the audio behind it holds no speech.
    ///
    /// A transcription backend can answer HTTP 200 with an empty transcript for
    /// ordinary conversation. Recording that as a finished chunk lost 47% of one
    /// meeting's words and still reported `complete`, so an empty answer for
    /// audible audio fails the stage instead: the stage retries, and a meeting
    /// that keeps coming back empty is left failed, for Retry. A muted
    /// microphone transcribes to nothing legitimately and must not fail forever,
    /// so the level of the audio that was sent decides between the two.
    ///
    /// A microphone that recorded next to nothing, or that the capture warned it
    /// could not recover, is the one track whose empty answer is accepted
    /// whatever its level: the call audio carries the meeting, and failing the
    /// stage would leave a whole recording with no transcript. See
    /// `MissingMicrophonePolicy`.
    public static func requireTranscribedOrSilent(
        response: TranscriptionOutput, audio: URL, chunkID: String, purpose: RawChunkPurpose,
        microphoneIsMissing: Bool = false,
        level measure: (URL) throws -> AudioLevel = MonoAudioDecoder.level
    ) throws {
        // A speakers chunk is asked for intervals, not words; an empty
        // transcript there is not a loss.
        guard purpose == .words else { return }
        if microphoneIsMissing, response.segments.isEmpty, response.text.isEmpty {
            Log.processing.notice("empty transcript accepted for a microphone that recorded almost nothing")
            return
        }
        // The level only decides between silence and a lost transcript, so a
        // chunk that came back with words is accepted before any decoding: at
        // the 1400 s chunk limit that read is 22M samples of AVAudioConverter
        // work per successful chunk, and a chunk whose audio has since become
        // unreadable would have failed a meeting whose words were already safe.
        guard response.segments.isEmpty, response.text.isEmpty else { return }
        let level: AudioLevel
        do {
            level = try measure(audio)
        } catch {
            // Empty transcript and unreadable audio together: nothing proves
            // the audio was silent, and treating it as silence restores exactly
            // the bug this guards. Fail as an empty transcript rather than as
            // audioUnreadable so the stage retries, because the usual cause is
            // a scratch file that has not settled rather than a corrupt one.
            Log.processing.error("empty transcript with unreadable audio for chunk \(chunkID, privacy: .public)")
            throw ProcessingError.emptyTranscript(chunk: chunkID)
        }
        let decision = EmptyTranscriptPolicy.decide(
            hasSegments: false, hasText: false, level: level
        )
        guard decision == .fail else { return }
        Log.processing.error(
            "empty transcript for audible audio: peak \(level.peakDBFS, format: .fixed(precision: 1)) dBFS"
        )
        throw ProcessingError.emptyTranscript(chunk: chunkID)
    }

    /// Adds a capture warning for each track the timeline found recorded at a rate
    /// other than its label, so the meeting says so in diagnostics. The warning
    /// is kept once however many times the meeting is processed.
    ///
    /// The meeting's stored length was taken when recording stopped, and a
    /// meeting recorded before the timeline measured rates took it at the
    /// label's rate: a call heard for nineteen minutes was listed at eight. A
    /// single-run meeting takes the measured length when the warning is first
    /// added. A meeting of several runs keeps its own, which spans the gaps
    /// between runs that the timeline does not.
    static func recordingWrongSampleRates(store: MeetingStore, metadata: MeetingMetadata) -> MeetingMetadata {
        guard let timeline = try? store.readTimeline() else { return metadata }
        let keys = timeline.tracksWithWrongSampleRate.map { CaptureWarning.wrongSampleRate(track: $0).dedupKey }
        let missing = keys.filter { !metadata.captureWarnings.contains($0) }
        guard !missing.isEmpty else { return metadata }
        Log.processing.notice(
            "recorded at a rate other than its label tracks=\(missing.count, privacy: .public)"
        )
        let measured = timeline.duration
        let updated = try? store.updateMetadata { metadata in
            metadata.captureWarnings.append(contentsOf: missing)
            guard metadata.runs.count <= 1, measured > 0 else { return }
            metadata.durationSeconds = measured
            for index in metadata.runs.indices { metadata.runs[index].durationSeconds = measured }
        }
        return updated ?? metadata
    }

    /// Whether `track` is a microphone whose empty transcript is not a lost one.
    static func microphoneIsMissing(
        track: CaptureTrack, timeline: RecordingTimeline?
    ) -> Bool {
        guard track == .mic, let timeline else { return false }
        return MissingMicrophonePolicy.isMissing(
            micSeconds: timeline.duration(track: .mic), remoteSeconds: timeline.duration(track: .remote)
        )
    }

    /// Whether a response covers one window of a track or the whole track.
    public enum LoopScope: Sendable, Equatable {
        /// One window of several. A hole in it costs that window.
        case chunk
        /// The track in one request. There is no other window to fall back on,
        /// so recording it as nothing empties the meeting.
        case wholeTrack
    }

    /// Fails a chunk whose response is one phrase repeated for the length of
    /// the window, and on a window's last attempt records it as nothing.
    ///
    /// A speech model given a window with little speech in it can loop, and the
    /// loop is billed, recorded and assembled like any other answer. Five of
    /// sixteen ES2003a chunks came back with the same fabricated paragraph:
    /// 438 invented words against a 386-word reference, 266 insertions and 193%
    /// DER, with the meeting reporting success. A sampled decoder loops on some
    /// passes and not others, so the count varies from run to run and the guard
    /// does not care what it is. Failing the chunk retries it,
    /// which is worth doing because a sampled decoder often comes back with
    /// speech the second time. A decoder that loops deterministically never
    /// will, so the last attempt drops the chunk instead: a hole in one window
    /// costs that window, and failing the stage would cost the whole meeting
    /// for audio nothing can transcribe.
    ///
    /// That trade holds only where a window is one of several. A whole track
    /// arrives as a single chunk, so dropping it records the meeting as
    /// nothing: enrichment returns early on an empty transcript and the meeting
    /// completes with an empty transcript.md, reported as success. A whole
    /// track therefore fails on every attempt and is left failed, with its
    /// audio untouched for a Retry or a different backend.
    ///
    /// - Returns: true when the chunk is to be recorded as nothing.
    public static func dropIfLooping(
        response: TranscriptionOutput, chunkID: String, purpose: RawChunkPurpose,
        isLastAttempt: Bool, scope: LoopScope
    ) throws -> Bool {
        guard purpose == .words else { return false }
        let text =
            response.text.isEmpty
            ? response.segments.map(\.text).joined(separator: " ")
            : response.text
        let share = DegenerateTranscriptPolicy.repeatedShare(of: text)
        guard DegenerateTranscriptPolicy.decide(text: text) == .fail else { return false }
        Log.processing.error(
            "looping transcript for chunk \(chunkID, privacy: .public), repeated phrase share \(share, format: .fixed(precision: 2))"
        )
        guard isLastAttempt, scope == .chunk else {
            throw ProcessingError.degenerateTranscript(chunk: chunkID)
        }
        return true
    }

    /// The recorded format string for a local backend's chunk, by what timing
    /// its output carried.
    static func localResponseFormat(for timing: TranscriptTiming) -> String {
        switch timing {
        case .words: return "local_words"
        case .segments: return "local_segments"
        case .text: return "local_text"
        }
    }

    /// Whether the transcription backend supplies the diarized track's words.
    ///
    /// When it does, a cloud diarizer's own words are a byproduct of asking who
    /// spoke and must not be assembled as a second copy of the transcript. The
    /// same condition decides, in `runTranscription`, whether that track is
    /// transcribed here at all, so the two cannot disagree.
    private func transcriberOwnsWords(_ settings: AppSettings) -> Bool {
        backends.transcription(settings, settings.models.transcription).isLocal
    }

    /// Works out who spoke when on the track that holds unknown people.
    private func runDiarization(
        store: MeetingStore, metadata: inout MeetingMetadata, settings: AppSettings
    ) async throws {
        let diarizer = backends.diarization(settings, settings.models.diarization)
        // Before the track is chosen, because the choice reads it, and because
        // enrolment happens inside the run and needs to know which turns are
        // the local user's. Measuring in the following stage meant the file did
        // not exist yet on a first pass, nobody was marked, and the local
        // user's turns reached the enrolment intervals: a profile built from a
        // track that holds everyone except them. It writes once and guards on
        // the file already being there, so transcription's earlier call leaves
        // this one a no-op and re-analysis still reaches it.
        await measureSpeech(store: store, metadata: metadata)

        let track = diarizedTrack(metadata, evidence: store.readSpeechEvidence())
        let timeline = try store.readTimeline()
        let location = store.trackAudioLocation(track: track, metadata: metadata, timeline: timeline)
        guard !location.isEmpty else { return }

        if diarizer.isLocal { try await prepareLocalModels(metadata: metadata) }

        if diarizer.limits.requiresChunking {
            try await runChunkedDiarization(
                store: store, metadata: &metadata, track: track,
                location: location, backend: diarizer, settings: settings
            )
        } else {
            try await runWholeTrackDiarization(
                store: store, metadata: &metadata, track: track, location: location,
                timeline: timeline, backend: diarizer
            )
        }
    }

    /// The cloud path: chunked requests that return words and speakers
    /// together, exactly as before local processing existed.
    ///
    /// The intervals are also recorded as a diarization run, with no vectors,
    /// so speaker memory has something to embed and resolve against whichever
    /// backend produced the labels.
    private func runChunkedDiarization(
        store: MeetingStore,
        metadata: inout MeetingMetadata,
        track: CaptureTrack,
        location: TrackAudioLocation,
        backend: any DiarizationBackend,
        settings: AppSettings
    ) async throws {
        // Decided from which backend owns the words, not from what is on disk.
        // Reading disk state made the answer change mid-stage: a cloud
        // diarization interrupted after some chunks had landed came back, saw
        // its own earlier chunks, and wrote the rest as labels only, so the
        // assembler dropped the whole call audio of the meeting after the
        // interruption and never recovered.
        // Whatever this diarizer already wrote for this track, so a run resumed
        // or retried after the transcription setting changed cannot leave half
        // the chunks holding words and half holding labels: the assembler takes
        // one kind, so the other half of the call audio would vanish permanently.
        // Only the first pass decides.
        let raw = try store.readRawTranscript()
        let existing = raw.chunks(track: track).first { $0.model == backend.identifier }
        // Another backend's words are already on this track, so it owns them
        // whatever the transcription setting says now, and this pass asks for
        // labels alone. Without it, switching to cloud transcription after a
        // local engine had already chunked the track made this pass claim the
        // same purpose and the same chunk names, so every plan was skipped as
        // done, nothing was diarized, and the call audio came back unattributed.
        // The mirror of the `foreign` guard `runTranscription` applies from
        // the other side.
        let foreignWords = raw.chunks(track: track, purpose: .words)
            .contains { $0.model != backend.identifier }
        let purpose =
            existing?.purpose
            ?? (transcriberOwnsWords(settings) || foreignWords ? .speakers : .words)

        try await runChunks(
            store: store, metadata: &metadata, track: track, location: location,
            model: backend.identifier, purpose: purpose
        ) { [meetingID = metadata.id] url, _ in
            let output = try await backend.diarize(audio: url, progress: { _ in })
            if !backend.isLocal { await self.notePaidResponse(meetingID) }
            return TranscriptionOutput(
                segments: output.segments, text: "", rawBody: output.rawBody
            )
        }

        // Re-read: the chunks this pass just wrote are not in the snapshot the
        // purpose was decided from.
        let written = try store.readRawTranscript()
        var intervals: [DiarizationInterval] = []
        var speech: [String: Double] = [:]
        for chunk in written.chunks(track: track, purpose: purpose) {
            for segment in chunk.segments {
                guard let speaker = segment.speaker else { continue }
                // Namespaced the same way the transcript's own keys are, so the
                // occurrence rows and the speaker map join without a lookup
                // table.
                let cluster = SpeakerLabel.namespaced(chunkID: chunk.id, rawLabel: speaker)
                intervals.append(
                    DiarizationInterval(
                        start: chunk.timelineOffset + segment.start,
                        end: chunk.timelineOffset + segment.end,
                        clusterID: cluster
                    ))
                speech[cluster, default: 0] += max(0, segment.end - segment.start)
            }
        }
        guard !intervals.isEmpty else { return }

        var diarization = try store.readRawDiarization()
        let run = DiarizationRun(
            id: diarization.nextRunID(track: track),
            track: track,
            backend: backend.identifier,
            producedAt: clock.now,
            timelineOffset: 0,
            configuration: ["backend": backend.identifier],
            clusters: speech.keys.sorted().map {
                DiarizationCluster(id: $0, speechSeconds: speech[$0] ?? 0)
            },
            intervals: intervals.sorted { $0.start < $1.start }
        )
        diarization.setActive(run)
        try store.writeRawDiarization(diarization)
    }

    /// The local path: one pass over the whole track, producing intervals and
    /// the vectors speaker memory needs.
    ///
    /// No empty-transcript guard here, unlike the transcription paths: this
    /// writes a diarization run and no `.words` chunk, and the backend returns
    /// intervals rather than words. A run with no intervals is written as an
    /// empty run, which the assembler reads as nobody having been separated.
    private func runWholeTrackDiarization(
        store: MeetingStore,
        metadata: inout MeetingMetadata,
        track: CaptureTrack,
        location: TrackAudioLocation,
        timeline: RecordingTimeline,
        backend: any DiarizationBackend
    ) async throws {
        var diarization = try store.readRawDiarization()
        guard diarization.activeRun(track: track) == nil else { return }
        guard
            let audio = try scratch.trackAudio(
                meetingID: metadata.id, track: track, segments: location.segments,
                segmentsDirectory: location.directory
            )
        else { return }

        let meetingID = metadata.id
        let title = metadata.displayTitle
        let state = metadata.processing.state
        let progress = onProgress
        // The first fraction from the model replaces this line.
        if backend.isLocal { report(metadata, chunks: nil, detail: Progress.loadingSpeakerModel) }
        let output = try await backend.diarize(audio: audio) { fraction in
            progress(
                Progress(
                    meetingID: meetingID, state: state, completedChunks: 0, totalChunks: 0,
                    title: title, fraction: fraction, detail: nil
                ))
        }
        if !backend.isLocal { notePaidResponse(meetingID) }

        let leadIn = timeline.leadIn(track: track)
        let runID = diarization.nextRunID(track: track)
        let run = DiarizationRun(
            id: runID,
            track: track,
            // What actually ran: the local diarizer chooses between two models.
            backend: output.configuration["backend"] ?? backend.identifier,
            producedAt: clock.now,
            timelineOffset: leadIn,
            configuration: output.configuration,
            clusters: output.clusters,
            intervals: output.intervals.map {
                DiarizationInterval(
                    start: $0.start + leadIn, end: $0.end + leadIn,
                    clusterID: $0.clusterID, quality: $0.quality
                )
            }
        )
        diarization.setActive(run)
        try store.writeRawDiarization(diarization)

        try await recordOccurrences(
            meetingID: metadata.id, run: run, chunkEmbeddings: output.chunkEmbeddings
        )
        await recordSensorOccurrences(
            store: store, meetingID: metadata.id, track: track,
            audio: audio, leadIn: leadIn, run: run
        )
    }

    /// Embeds each participant's sensor-owned speech and records the vector
    /// under their sensor key.
    ///
    /// The stretches come from `SensorAttribution.enrollmentIntervals`: the
    /// participant's turns cut to the solo speech of the clusters those turns
    /// dominate. The client attributed that audio to one person while it was
    /// recorded, so the vector is a known voice rather than a cluster's guess.
    ///
    /// Stored, not resolved. Nothing matches this vector against the profiles
    /// on its own, because a sensor key covers the same seconds as the cluster
    /// beside it and two claims on one voice is what mints an anonymous twin.
    /// It waits here so that confirming a name has a vector to enrol, and so
    /// that a handle bound to this account can carry a person's profile
    /// forward without re-deriving it from audio.
    ///
    /// Never throws into the caller. A voice that cannot be embedded is a voice
    /// learned later through a confirmation, exactly as before this existed.
    private func recordSensorOccurrences(
        store: MeetingStore, meetingID: String, track: CaptureTrack,
        audio: URL, leadIn: Double, run: DiarizationRun
    ) async {
        guard let service = backends.speakers, let extractor = backends.embeddings else { return }
        guard let sensors = store.readRawSensors() else { return }
        let marked = sensors.markingSelf(
            using: store.readSpeechEvidence(), localNames: await localUserNames()
        )
        // The extractor reads the submitted audio, whose zero is the track's
        // own first frame rather than the meeting timeline's.
        let intervals = SensorAttribution.enrollmentIntervals(
            sensors: marked, diarized: run.intervals
        ).map {
            DiarizationInterval(
                start: max(0, $0.start - leadIn), end: max(0, $0.end - leadIn),
                clusterID: $0.clusterID, quality: $0.quality
            )
        }
        guard !intervals.isEmpty else { return }
        do {
            let embeddings = try await extractor.embed(audio: audio, intervals: intervals)
            var vectors: [String: [[Float]]] = [:]
            for embedding in embeddings {
                vectors[embedding.clusterID, default: []].append(embedding.vector)
            }
            var seconds: [String: Double] = [:]
            for interval in intervals {
                seconds[interval.clusterID, default: 0] += interval.duration
            }
            let speakerStore = await service.speakerStore
            for (key, collected) in vectors {
                try await speakerStore.recordOccurrence(
                    meetingID: meetingID,
                    clusterID: key,
                    track: track,
                    speechSeconds: seconds[key] ?? 0,
                    embedding: VoiceVector.centroid(collected),
                    model: extractor.model,
                    resolution: nil,
                    identityID: nil,
                    source: .sensor,
                    humanVerified: false,
                    wasExpectedParticipant: false,
                    now: clock.now
                )
            }
            Log.processing.info(
                "sensor voices embedded people=\(vectors.count, privacy: .public)"
            )
        } catch {
            Log.processing.notice(
                "sensor voice embedding skipped: \(logSafeDescription(error), privacy: .public)"
            )
        }
    }

    /// Writes one row per cluster into the local identity store, with the vector
    /// it was decided from.
    ///
    /// The vector goes here and not into the meeting folder. A speaker embedding
    /// matches the same person across devices, rooms and years, and the meeting
    /// folder is what a user copies, syncs and shares.
    private func recordOccurrences(
        meetingID: String, run: DiarizationRun, chunkEmbeddings: [DiarizationChunkEmbedding]
    ) async throws {
        guard let speakers = backends.speakers else { return }
        var vectors: [String: [[Float]]] = [:]
        for chunk in chunkEmbeddings {
            let cluster = SpeakerLabel.namespaced(chunkID: run.id, rawLabel: chunk.clusterID)
            vectors[cluster, default: []].append(chunk.vector)
        }
        let store = await speakers.speakerStore
        for cluster in run.clusters {
            let key = SpeakerLabel.namespaced(chunkID: run.id, rawLabel: cluster.id)
            let centroid = vectors[key].map { VoiceVector.centroid($0) }
            try await store.recordOccurrence(
                meetingID: meetingID,
                clusterID: key,
                track: run.track,
                speechSeconds: cluster.speechSeconds,
                embedding: centroid,
                model: centroid == nil ? nil : .fluidAudioOffline,
                resolution: nil,
                identityID: nil,
                source: .ai,
                humanVerified: false,
                wasExpectedParticipant: false,
                now: clock.now
            )
        }
    }

    /// Records the microphone track as an appearance by whoever it belongs to.
    ///
    /// Every other speaker reaches `speaker_occurrence` through a diarization
    /// cluster. The microphone track has none, because its speaker is true by
    /// construction, so nothing wrote a row for it and every count over that
    /// table read the local user as having been in no meeting at all. The
    /// People list showed zero beside a voice profile built from those very
    /// recordings, and `refreshCachedNames` walks the same query, so renaming
    /// yourself re-rendered none of your own transcripts.
    ///
    /// No vector goes with it. The row exists to say the track was heard and
    /// who it was, and the profile this track feeds is written by
    /// `learnLocalUserVoice`, which has its own bleed check to pass first.
    @discardableResult
    private func recordLocalUserOccurrence(
        meetingID: String, transcript: CanonicalTranscript, speakers: SpeakerMap
    ) async -> Bool {
        guard let service = backends.speakers else { return false }
        let assignment = speakers.entries[SpeakerLabel.localUser]
        // "Leave unnamed" on this track is a person saying the meeting is not
        // theirs. The row is still written, with nobody behind it, because the
        // one it replaces says it was: skipping here left the meeting counting
        // towards a person who had just taken their name off it.
        let cleared = speakers.clearedKeys.contains(SpeakerLabel.localUser)
        guard assignment != nil || cleared else { return false }
        let seconds =
            transcript.speakers
            .first { $0.key == SpeakerLabel.localUser }?.speechSeconds ?? 0
        guard seconds > 0 else { return false }
        do {
            _ = try await service.speakerStore.recordOccurrence(
                meetingID: meetingID,
                clusterID: SpeakerLabel.localUser,
                track: .mic,
                speechSeconds: seconds,
                embedding: nil,
                model: nil,
                resolution: nil,
                identityID: assignment?.identityID,
                source: assignment?.origin ?? .human,
                humanVerified: cleared || (assignment?.provenance?.humanVerified ?? false),
                wasExpectedParticipant: false,
                now: clock.now
            )
            return true
        } catch {
            Log.processing.notice(
                "microphone occurrence skipped: \(logSafeDescription(error), privacy: .public)"
            )
            return false
        }
    }

    /// Writes the microphone track's row for meetings recorded before it had
    /// one, and reports how many it wrote.
    ///
    /// Runs once. Everything that counts a person's meetings reads
    /// `speaker_occurrence`, and until this existed the local user had no rows
    /// there at all, so their own history was invisible to the People list and
    /// to every rename that walks it. New meetings write the row as they are
    /// processed; this is the archive that was already on disk.
    public func backfillLocalUserOccurrences() async -> Int {
        guard backends.speakers != nil else { return 0 }
        let localUserID = settingsProvider().processing.localUserIdentityID
        var written = 0
        for summary in repository.listMeetings() {
            for store in repository.stores(ofConversation: summary) {
                guard let metadata = try? store.readMetadata(),
                    var speakers = try? store.readSpeakerMap(),
                    let transcript = try? store.readCanonicalTranscript()
                else { continue }
                // A meeting processed before Settings held an identity at all
                // names the microphone track and links it to nobody. The track
                // is the local user by construction, and the entry still says
                // the pipeline wrote it rather than a person, so the link is
                // the one this meeting would be given if it ran again.
                // The transcript here is whatever is on disk, which for a
                // meeting processed before the microphone was measured still
                // carries every word under the local user's key. Backfilling
                // from it would bank a room full of people against one person,
                // so the same question gates the row as gates the link.
                guard micHoldsLocalUserAlone(metadata, evidence: store.readSpeechEvidence())
                else { continue }
                if let localUserID,
                    speakers.entries[SpeakerLabel.localUser]?.identityID == nil,
                    speakers.entries[SpeakerLabel.localUser]?.origin == .deterministic
                {
                    speakers.linkIdentity(localUserID, to: SpeakerLabel.localUser, named: nil)
                    try? store.writeSpeakerMap(speakers)
                }
                guard speakers.entries[SpeakerLabel.localUser]?.identityID != nil else { continue }
                if await recordLocalUserOccurrence(
                    meetingID: metadata.id, transcript: transcript, speakers: speakers
                ) {
                    written += 1
                }
            }
        }
        return written
    }

    /// The sensor record with the local user marked, where a meeting has one.
    ///
    /// Only remote meetings: the record describes the remote track, and an
    /// in-person or imported recording has none by construction.
    private func sensorRecord(store: MeetingStore, metadata: MeetingMetadata) async -> RawSensors? {
        guard metadata.source.micTrackIsLocalUser else { return nil }
        guard let sensors = store.readRawSensors() else { return nil }
        return sensors.markingSelf(
            using: store.readSpeechEvidence(), localNames: await localUserNames()
        )
    }

    /// The names the local user answers to: the one in Settings, and the name
    /// and aliases the people list holds for them.
    ///
    /// What lets a participant rendering the user's own name be recognised as
    /// the user. The settings name is often a short form while the meeting
    /// client renders the account's full name, which reaches the people list
    /// as an alias once a voice match ties the two together.
    private func localUserNames() async -> [String] {
        let settings = settingsProvider()
        var names = [settings.localUserName]
        if let service = backends.speakers {
            let store = await service.speakerStore
            // `localUser()` reads the row alone, and the aliases are the point.
            let flagged = (try? await store.localUser())?.id
            let identity: Identity?
            if let id = flagged ?? settings.processing.localUserIdentityID {
                identity = try? await store.current(id)
            } else {
                identity = nil
            }
            if let identity {
                if let name = identity.displayName { names.append(name) }
                names.append(contentsOf: identity.aliases)
            }
        }
        return names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Names speakers from what the meeting client said, where it said enough.
    ///
    /// Two kinds of key. The sensor keys word attribution wrote get one entry
    /// per participant who held the floor, carrying the name the client
    /// rendered. Cluster keys cover the fallback stretches: a cluster one
    /// person's turns dominate names that person's uncovered words too.
    ///
    /// The decisions live in `SensorAttribution`, which is pure and tested on
    /// its own. Writing through `applySuggestion` is what keeps a person's own
    /// correction and the microphone track's deterministic name above this, and
    /// stops a later voice match from overwriting it.
    private func applySensorNames(
        store: MeetingStore, metadata: MeetingMetadata,
        diarization: RawDiarization, into speakers: inout SpeakerMap
    ) async {
        // Before the guard below, because a name this build refuses has to go
        // whether or not the record it came from still reads. Applying sensor
        // names only ever adds, so a stale one stays until it is taken out.
        let dropped = speakers.dropIconNamedSensorEntries()
        if dropped > 0 {
            Log.processing.info(
                "sensor names refused dropped=\(dropped, privacy: .public)"
            )
        }
        guard let marked = await sensorRecord(store: store, metadata: metadata) else { return }
        let people = SensorAttribution.speakerEntries(
            sensors: marked, mode: sensorMode, diarization: diarization)
        for entry in people {
            speakers.applySuggestion(entry.assignment, for: entry.key)
        }
        let clusters = SensorAttribution.assignments(
            diarization: diarization, sensors: marked, mode: sensorMode
        )
        for entry in clusters {
            speakers.applySuggestion(entry.assignment, for: entry.key)
        }
        Log.processing.info(
            """
            sensor naming source=\(marked.source, privacy: .public) \
            people=\(people.count, privacy: .public) \
            clusters=\(clusters.count, privacy: .public)
            """
        )
    }

    /// Names sensor speakers from the handles earlier confirmations bound.
    ///
    /// The strongest naming there is: the platform identifier survived from a
    /// meeting where a person confirmed who it belongs to, so the name and the
    /// identity arrive before a second of audio is scored. Written at the same
    /// `.sensor` origin as the roster name and applied after it, so the name
    /// the person chose beats the platform's rendering of it, and a human
    /// correction in this meeting still beats both.
    private func applySensorHandles(
        store: MeetingStore, metadata: MeetingMetadata, into speakers: inout SpeakerMap
    ) async {
        guard let service = backends.speakers else { return }
        guard let sensors = await sensorRecord(store: store, metadata: metadata),
            let provider = SensorAttribution.handleProvider(source: sensors.source)
        else { return }
        let selfIDs = Set(sensors.participants.filter(\.isSelf).map(\.id))
        let held = Set(sensors.turns.map(\.participantID)).subtracting(selfIDs)
        guard !held.isEmpty else { return }
        let speakerStore = await service.speakerStore
        var named = 0
        for participantID in held.sorted() {
            guard
                let identity = await speakerStore.identity(
                    handle: participantID, provider: provider
                ), identity.isNamed
            else { continue }
            // Every key this account holds, not only the key named after it.
            // The cluster keys carry the same `participantID`, so the pointer
            // reaches them too: they take the bank's name and its identity
            // together, which is what lets a later rename in People find them.
            named += speakers.applySuggestion(
                SpeakerAssignment(
                    displayName: identity.resolvedName,
                    origin: .sensor,
                    participantID: participantID,
                    identityID: identity.id,
                    provenance: SpeakerProvenance(
                        source: .sensor, identityID: identity.id, humanVerified: true
                    )
                ),
                toParticipant: participantID
            )
        }
        if named > 0 {
            Log.processing.info("sensor handles named=\(named, privacy: .public)")
        }
    }

    /// The people list as far as name comparison needs it.
    private func knownPeople() async -> [KnownPerson] {
        guard let service = backends.speakers else { return [] }
        let store = await service.speakerStore
        guard let people = try? await store.identities(kind: .person) else { return [] }
        return people.filter(\.isNamed).map {
            KnownPerson(id: $0.id, name: $0.resolvedName, aliases: $0.aliases)
        }
    }

    /// Names a speaker the meeting client labelled after the person whose name
    /// that is, where one person answers to it.
    ///
    /// Needs no audio: the platform string equals a name or an alias in the
    /// people list. It is what stops "Firstname Lastname" from sitting beside
    /// "Firstname L" as two people once the first has been recorded as an
    /// alias of the second.
    private func linkPlatformNames(into speakers: inout SpeakerMap) async {
        let people = await knownPeople()
        let linked = speakers.linkPlatformNames(to: people)
        if linked > 0 {
            Log.processing.info("platform names linked count=\(linked, privacy: .public)")
        }
    }

    /// Measures what the recorded audio holds, once, before the first assembly.
    ///
    /// Only here. Every later assembly reads the file, so a rebuild is free and
    /// gives the same answer: re-measuring would decode both tracks again on
    /// every re-analysis, and on a machine whose detector has since been
    /// deleted it would put the fabricated lines back.
    ///
    /// Only for a meeting whose microphone track is the local user, which is
    /// the only track the gate judges. Imported audio would otherwise pay a
    /// full decode and a detector pass to write a file nothing reads.
    ///
    /// Never throws. The words are already safe on disk as raw chunks, and a
    /// meeting that cannot be measured assembles the way it did before this
    /// existed: every segment kept. Failing the stage instead would turn an
    /// unmeasurable meeting into an unreadable one.
    private func measureSpeech(store: MeetingStore, metadata: MeetingMetadata) async {
        guard metadata.source.micTrackIsLocalUser else { return }
        guard store.readSpeechEvidence() == nil else { return }
        await prepareVoiceDetector()
        do {
            let evidence = try await SpeechEvidenceBuilder.build(
                store: store, metadata: metadata, timeline: try store.readTimeline(),
                detector: backends.voiceActivity
            )
            try store.writeSpeechEvidence(evidence)
        } catch {
            Log.processing.notice(
                "speech evidence skipped: \(logSafeDescription(error), privacy: .public)"
            )
        }
    }

    /// Waits for the on-device models, downloading them if this is the first
    /// local job. Recording is never blocked on this; a meeting queues instead.
    private func prepareLocalModels(metadata: MeetingMetadata) async throws {
        guard let prepare = backends.prepareLocalModels else { return }
        report(metadata, chunks: nil, detail: Progress.preparingModels)
        try await prepare()
    }

    /// For work voice memory wants rather than work the user chose. Returns
    /// false when the models are not installed, so the caller skips instead of
    /// starting a download nobody asked for.
    private func localModelsAvailable() async -> Bool {
        guard let require = backends.requireLocalModels else {
            return backends.prepareLocalModels == nil
        }
        do {
            try await require()
            return true
        } catch {
            Log.processing.notice("voice memory skipped: on-device models are not installed")
            return false
        }
    }

    /// Names one chunk, uniquely per producer rather than per track.
    ///
    /// Transcription and diarization can both chunk the same track: a local
    /// engine with a request limit transcribes the call audio while a cloud
    /// diarizer labels it. Sharing an identifier made the diarizer's plans
    /// match the transcriber's chunks, so every one was skipped as already
    /// done, no diarization was requested, no run was written, and the whole
    /// call audio rendered as a single unattributed speaker with the meeting
    /// reporting success. Words keep the original form, because every meeting
    /// on disk uses it; speaker chunks take a distinct one.
    static func chunkIdentifier(
        track: CaptureTrack, purpose: RawChunkPurpose, plan: ChunkPlan
    ) -> String {
        switch purpose {
        case .words: "\(track.rawValue)_\(plan.chunkID)"
        case .speakers: "\(track.rawValue)_spk_\(plan.chunkID)"
        }
    }

    /// Chunks a track, sends each chunk, and records results as they arrive so an
    /// interrupted run resumes at the chunk it stopped on.
    private func runChunks(
        store: MeetingStore,
        metadata: inout MeetingMetadata,
        track: CaptureTrack,
        location: TrackAudioLocation,
        model: String,
        purpose: RawChunkPurpose = .words,
        configuration: ChunkPlanner.Configuration? = nil,
        concurrency: Int? = nil,
        send: @Sendable @escaping (URL, String) async throws -> TranscriptionOutput
    ) async throws {
        let exporter = ChunkExporter()
        let stream = TrackAudioStream(
            segments: location.segments,
            segmentsDirectory: location.directory,
            format: exporter.readFormat
        )
        let duration = stream.durationSeconds
        guard duration > 0.5 else { return }

        // A pause-aware boundary needs an energy profile; skip the pass entirely
        // for recordings short enough to send in one request.
        let planner = ChunkPlanner(configuration: configuration ?? chunking)
        let energy: EnergyProfile =
            duration > planner.configuration.maxChunkSeconds
            ? ((try? EnergyProfile.compute(stream: stream)) ?? .empty)
            : .empty
        let plans = planner.plan(durationSeconds: duration, energy: energy)

        // A chunk's start is a position inside this track's own audio. The tracks
        // do not begin at the same instant, so the track's lead-in is added to put
        // the chunk on the meeting timeline the same way the mixdown does.
        let timeline = try? store.readTimeline()
        let leadIn = timeline?.leadIn(track: track) ?? 0
        let microphoneMissing = Self.microphoneIsMissing(track: track, timeline: timeline)

        var raw = try store.readRawTranscript()
        // A unique directory, not a predictable one: a same-user process could
        // otherwise pre-create the path and have meeting audio written through a
        // symlink it controls.
        let workingDirectory = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: store.layout.root,
            create: true
        )
        defer { try? FileManager.default.removeItem(at: workingDirectory) }

        // Export locally first; the exports are quick next to the requests.
        struct PreparedChunk: Sendable {
            let plan: ChunkPlan
            let chunkID: String
            let audioURL: URL
        }
        var pending: [PreparedChunk] = []
        for plan in plans {
            let chunkID = Self.chunkIdentifier(track: track, purpose: purpose, plan: plan)
            // The identifier an earlier build wrote for this plan, so an
            // interrupted cloud diarization resumes instead of paying for
            // every chunk again and counting its intervals twice.
            let legacyID = "\(track.rawValue)_\(plan.chunkID)"
            if raw.chunks.contains(
                where: { $0.id == chunkID || ($0.id == legacyID && $0.purpose == purpose) }
            ) {
                continue
            }

            let audioURL = workingDirectory.appendingPathComponent("\(chunkID).m4a")
            let frames = try exporter.export(
                plan: plan, segments: location.segments, segmentsDirectory: location.directory,
                to: audioURL
            )
            guard frames > 0 else { continue }
            pending.append(PreparedChunk(plan: plan, chunkID: chunkID, audioURL: audioURL))
        }

        // Chunks are independent requests and the endpoint processes long audio
        // near real time, so sending them one after another made a 25-minute
        // import take over ten minutes. Three at a time stays inside the API's
        // concurrency limits. Each result is committed to disk as it arrives, in
        // completion order; the assembler orders utterances by timeline offset,
        // and an interrupted run still resumes at the chunks that never landed.
        // A local engine overrides it to one: an actor releases itself at every
        // await, so three concurrent calls really do run three decodes against
        // one Neural Engine.
        let maxConcurrentUploads = concurrency ?? 3
        // Read before the group, because the attempt count belongs to the stage
        // and the group must not reach into the metadata being written here.
        let lastAttempt =
            metadata.processing.attemptCount(for: .transcribing) + 1
            >= Self.maxAttemptsPerStage
        try await withThrowingTaskGroup(of: (PreparedChunk, TranscriptionOutput).self) { group in
            var nextIndex = 0
            while nextIndex < min(maxConcurrentUploads, pending.count) {
                let chunk = pending[nextIndex]
                nextIndex += 1
                group.addTask { (chunk, try await send(chunk.audioURL, model)) }
            }
            while let (chunk, response) = try await group.next() {
                if let body = response.rawBody {
                    try? store.writeAPIResponse(body, named: "\(chunk.chunkID).json")
                }
                let textOnly = response.segments.isEmpty && !response.text.isEmpty
                try Self.requireTranscribedOrSilent(
                    response: response, audio: chunk.audioURL,
                    chunkID: chunk.chunkID, purpose: purpose,
                    microphoneIsMissing: microphoneMissing
                )
                let looping = try Self.dropIfLooping(
                    response: response, chunkID: chunk.chunkID, purpose: purpose,
                    isLastAttempt: lastAttempt, scope: .chunk
                )
                raw.chunks.append(
                    RawTranscriptChunk(
                        id: chunk.chunkID,
                        track: track,
                        timelineOffset: chunk.plan.start + leadIn,
                        durationSeconds: chunk.plan.duration,
                        model: model,
                        responseFormat: response.segments.contains { $0.speaker != nil }
                            ? "diarized_json" : (textOnly ? "json" : "verbose_json"),
                        segments: looping ? [] : response.segments,
                        text: looping || !textOnly ? nil : response.text,
                        rawResponseFile: response.rawBody == nil ? nil : "api/\(chunk.chunkID).json",
                        purpose: purpose
                    ))
                try store.writeRawTranscript(raw)
                report(metadata, chunks: (raw.chunks(track: track, purpose: purpose).count, plans.count))
                try? FileManager.default.removeItem(at: chunk.audioURL)
                if nextIndex < pending.count {
                    let next = pending[nextIndex]
                    nextIndex += 1
                    group.addTask { (next, try await send(next.audioURL, model)) }
                }
            }
        }
    }

    private func makeAssembler() -> TranscriptAssembler {
        TranscriptAssembler(configuration: .init(sensorMode: sensorMode))
    }

    private func runSpeakerResolution(
        store: MeetingStore, metadata: inout MeetingMetadata, settings: AppSettings
    ) async throws {
        let raw = try store.readRawTranscriptForAssembly()
        guard !raw.chunks.isEmpty else { return }
        let diarization = try store.readRawDiarization()
        await measureSpeech(store: store, metadata: metadata)
        let evidence = store.readSpeechEvidence()
        let micIsLocalUser = micHoldsLocalUserAlone(metadata, evidence: evidence)

        let sensors = await sensorRecord(store: store, metadata: metadata)
        // Before naming, so the people the call listed are offered as names and
        // reach the name matcher as hints.
        metadata.participants = ParticipantNames.adding(roster: sensors, to: metadata.participants)

        let assembler = makeAssembler()
        let transcript = assembler.assemble(
            raw: raw, diarization: diarization,
            speech: evidence,
            sensors: sensors,
            micTrackIsLocalUser: micIsLocalUser,
            generatedAt: clock.now
        )
        try store.writeCanonicalTranscript(transcript)

        var speakers = try store.readSpeakerMap()
        await applySensorNames(
            store: store, metadata: metadata, diarization: diarization, into: &speakers
        )
        await applySensorHandles(store: store, metadata: metadata, into: &speakers)
        await linkPlatformNames(into: &speakers)
        // Not where the user cleared it. The microphone track is the local user
        // by construction, but "Leave unnamed" is offered on that chip like any
        // other, and writing the name back on the next pass made the control do
        // nothing there.
        if micIsLocalUser,
            speakers.entries[SpeakerLabel.localUser] == nil,
            !speakers.clearedKeys.contains(SpeakerLabel.localUser)
        {
            speakers.entries[SpeakerLabel.localUser] = SpeakerAssignment(
                displayName: settings.localUserName,
                origin: .deterministic,
                identityID: settings.processing.localUserIdentityID,
                provenance: SpeakerProvenance(
                    source: .deterministic,
                    identityID: settings.processing.localUserIdentityID,
                    humanVerified: true
                )
            )
        }
        try store.writeSpeakerMap(speakers)
        await recordLocalUserOccurrence(
            meetingID: metadata.id, transcript: transcript, speakers: speakers
        )

        // Voice memory is a side effect of the meeting, not part of it. A
        // deleted model folder or an unreadable track must not take the whole
        // stage down and retry it three times, and must not stop the meeting
        // reaching the stage that writes the markdown and the mixdown.
        do {
            try await recognizeVoices(store: store, metadata: &metadata, settings: settings)
        } catch {
            Log.processing.notice(
                "voice recognition skipped: \(logSafeDescription(error), privacy: .public)"
            )
        }
        if micIsLocalUser {
            await checkMicrophoneVoices(store: store, metadata: metadata, settings: settings)
        }
        dropNamesOfVanishedClusters(store: store)
        do {
            try await learnLocalUserVoice(store: store, metadata: metadata, settings: settings)
        } catch {
            Log.processing.notice(
                "local voice profile skipped: \(logSafeDescription(error), privacy: .public)"
            )
        }
        do {
            try await suggestSpeakerNames(store: store, metadata: metadata, settings: settings)
        } catch ProcessingError.languageModel(_, let failure) {
            // A name is a suggestion. A model server that is closed, which is
            // the usual state of one running on this Mac, must not stop the
            // meeting reaching the stage that writes the markdown and the
            // mixdown. Enrichment, which comes after, still reports its own
            // failure and offers the retry.
            Log.processing.notice(
                "speaker suggestions skipped: \(failure.logSafeDescription, privacy: .public)"
            )
        }
    }

    /// The audio one cluster covers, on the meeting timeline.
    ///
    /// Read straight off the diarization run, which is immutable once written,
    /// so this answer is the same every time it is asked for as long as that run
    /// exists. It is what a vector derived from the cluster records, and what
    /// stays true after a re-analysis renumbers everything.
    private func clusterSpans(_ clusterID: String, in run: DiarizationRun) -> [AudioSpan] {
        AudioSpan.union(
            run.intervals
                .filter { $0.clusterID == clusterID }
                .map { AudioSpan(start: $0.start, end: $0.end) }
        )
    }

    /// The run and spans behind a namespaced cluster key.
    ///
    /// Every run is searched, not only the active one: a person can confirm a
    /// name against a cluster the previous analysis produced, and the audio it
    /// covered is still the audio it covered.
    private func clusterAudio(
        _ key: String, in diarization: RawDiarization
    ) -> (run: DiarizationRun, spans: [AudioSpan])? {
        for run in diarization.runs {
            for cluster in run.clusters
            where SpeakerLabel.namespaced(chunkID: run.id, rawLabel: cluster.id) == key {
                return (run, clusterSpans(cluster.id, in: run))
            }
        }
        return nil
    }

    /// The audio behind any speaker key: a cluster's intervals, or for a sensor
    /// key the participant's turns cut to the solo speech heard inside them.
    ///
    /// What a confirmation enrols and a retraction takes back, so both kinds of
    /// key move through those paths on the same terms.
    private func audioBehind(
        _ key: String, store: MeetingStore, metadata: MeetingMetadata
    ) async throws -> (run: DiarizationRun, spans: [AudioSpan])? {
        let diarization = try store.readRawDiarization()
        if let cluster = clusterAudio(key, in: diarization) { return cluster }
        return await sensorAudio(key, store: store, metadata: metadata, diarization: diarization)
    }

    private func sensorAudio(
        _ key: String, store: MeetingStore, metadata: MeetingMetadata,
        diarization: RawDiarization
    ) async -> (run: DiarizationRun, spans: [AudioSpan])? {
        guard SpeakerLabel.sensorParticipantID(from: key) != nil,
            let sensors = await sensorRecord(store: store, metadata: metadata)
        else { return nil }
        for run in diarization.activeRuns where run.track == .remote {
            let spans = SensorAttribution.enrollmentIntervals(
                sensors: sensors, diarized: run.intervals
            )
            .filter { $0.clusterID == key }
            .map { AudioSpan(start: $0.start, end: $0.end) }
            if !spans.isEmpty { return (run, AudioSpan.union(spans)) }
        }
        return nil
    }

    /// Matches every cluster against the local voice memory.
    ///
    /// A read, in every case. Nothing here writes a vector into a profile at any
    /// confidence: an automatic match that widens the profile it matched against
    /// is what turns one wrong answer into a permanent one.
    private func recognizeVoices(
        store: MeetingStore, metadata: inout MeetingMetadata, settings: AppSettings
    ) async throws {
        guard let service = backends.speakers else { return }
        let recognition = settings.processing.speakers
        guard recognition.recognizeKnownVoices || recognition.rememberRecurringVoices else { return }

        let diarization = try store.readRawDiarization()
        guard !diarization.activeRuns.isEmpty else { return }
        try await ensureOccurrenceVectors(
            store: store, metadata: metadata, diarization: diarization, settings: settings
        )

        let speakerStore = await service.speakerStore
        // What the meeting has already settled by something a person confirmed,
        // which the sensor handles wrote before this stage ran. A cluster
        // carrying one of these is not a question for the recognizer.
        let confirmed = try store.readSpeakerMap()
        var clusters: [SpeakerClusterInput] = []
        for run in diarization.activeRuns {
            for cluster in run.clusters {
                let key = SpeakerLabel.namespaced(chunkID: run.id, rawLabel: cluster.id)
                guard
                    let vector = try await speakerStore.occurrenceEmbedding(
                        meetingID: metadata.id, clusterID: key
                    )
                else { continue }
                let entry = confirmed.entries[key]
                clusters.append(
                    SpeakerClusterInput(
                        clusterID: key, track: run.track,
                        speechSeconds: cluster.speechSeconds, centroid: vector,
                        quality: cluster.quality,
                        spans: clusterSpans(cluster.id, in: run), analysisID: run.id,
                        knownIdentityID: entry?.provenance?.humanVerified == true
                            ? entry?.identityID : nil
                    ))
            }
        }
        // A sensor key gets its identity from a platform handle a person
        // confirmed, which `applySensorHandles` has already written into the
        // meeting's map. Nothing carried it to the store, so the audio those
        // keys hold was recorded as belonging to nobody.
        for (key, entry) in confirmed.entries
        where SpeakerLabel.sensorParticipantID(from: key) != nil
            && entry.provenance?.humanVerified == true
        {
            guard let identity = entry.identityID else { continue }
            do {
                try await speakerStore.attachOccurrenceIdentity(
                    meetingID: metadata.id, clusterID: key, identityID: identity, now: clock.now
                )
            } catch {
                // Says so rather than leaving the row exactly as it was before
                // any of this, which is the condition this is here to end.
                Log.processing.notice(
                    "sensor identity not attached: \(logSafeDescription(error), privacy: .public)"
                )
            }
        }

        // Sensor keys are deliberately not submitted. Their spans are a subset
        // of some cluster's spans, so resolution would see one voice claiming
        // the same seconds twice: the concurrency rule then refuses the second
        // claim its own identity and mints an anonymous twin of a known voice,
        // and the twin splits every future margin. Sensor keys get their
        // identities from handles and from a person confirming a name; their
        // occurrence rows exist so that confirmation has a vector to enrol.
        guard !clusters.isEmpty else { return }

        // Expected participants are a soft prior, and only a person or a
        // calendar may state one. A name the recognizer itself wrote back would
        // otherwise relax the margin on the next pass for the very identity it
        // guessed, which is the recognizer voting for itself.
        let expected = Set(
            metadata.participants
                .filter { $0.origin == .human || $0.origin == .calendar }
                .compactMap(\.identityID)
        )
        let resolved = try await service.resolve(
            meetingID: metadata.id, clusters: clusters, expectedParticipants: expected,
            settings: recognition, now: clock.now
        )

        var speakers = try store.readSpeakerMap()
        // Call audio that never reached its own track puts the room on the
        // microphone, and the microphone is then diarized like any other track.
        // The roster cannot name the local user there: their own tile is the
        // one marked self and is refused, and whichever other tile the meeting
        // client lit while they spoke names their cluster instead. On the
        // Google Meet of 4 September 2026 that put another participant's name
        // on the cluster the recognizer had matched to the local user at
        // 0.90. The recognizer's answer is the same fact the microphone track
        // states by construction on a call whose remote track was captured, so it
        // is written at that rank and outranks the roster.
        let micIsDiarized = !micHoldsLocalUserAlone(metadata, evidence: store.readSpeechEvidence())
        let localUser = settings.processing.localUserIdentityID
        var confidentVoices: [VoiceMatch] = []
        for result in resolved {
            guard let identity = result.identity, result.resolution.outcome.isAutomatic else { continue }
            let provenance = SpeakerProvenance(
                source: result.source,
                identityID: identity.id,
                score: result.resolution.best?.score,
                runnerUpScore: result.resolution.runnerUp?.score,
                margin: result.resolution.margin,
                speechSeconds: result.resolution.speechSeconds,
                band: result.resolution.band,
                embeddingModel: EmbeddingModelIdentifier.fluidAudioOffline.rawValue,
                wasExpectedParticipant: expected.contains(identity.id),
                humanVerified: false
            )
            speakers.applySuggestion(
                SpeakerAssignment(
                    displayName: identity.resolvedName,
                    origin: result.source,
                    confidence: result.resolution.best?.score,
                    identityID: identity.id,
                    provenance: provenance
                ),
                for: result.clusterID
            )
            // The name may have been declined because something outranks this,
            // which the meeting client's own account of the call does. The
            // identity is not a name and is linked either way, so a cluster
            // named from the roster still has a person behind it.
            speakers.linkIdentity(
                identity.id, to: result.clusterID,
                named: identity.isNamed ? identity.resolvedName : nil
            )
            if let match = Self.confidentVoice(of: result, provenance: provenance) {
                confidentVoices.append(match)
            }
            if micIsDiarized, result.track == .mic, let localUser, identity.id == localUser,
                result.resolution.band == .high
            {
                speakers.applySuggestion(
                    SpeakerAssignment(
                        displayName: settings.localUserName,
                        origin: .deterministic,
                        confidence: result.resolution.best?.score,
                        identityID: identity.id,
                        provenance: provenance
                    ),
                    for: result.clusterID
                )
            }
            if identity.isNamed,
                !metadata.participants.contains(where: {
                    ParticipantNames.samePerson($0.displayName, identity.resolvedName)
                })
            {
                metadata.participants.append(
                    Participant(
                        displayName: identity.resolvedName, origin: .ai
                    ))
            }
        }
        await reconcilePlatformNames(
            in: &speakers, with: confidentVoices, speakerStore: speakerStore
        )
        try store.writeSpeakerMap(speakers)
        Log.processing.info(
            "resolved \(resolved.count, privacy: .public) clusters, \(resolved.filter { $0.resolution.outcome.isAutomatic }.count, privacy: .public) named"
        )
    }

    /// A recognised voice at the high band, as the reconciliation needs it.
    ///
    /// A cluster the meeting already knew from a confirmation is not a voice
    /// judgement, and a medium score is a suggestion, so neither counts.
    private static func confidentVoice(
        of result: ResolvedCluster, provenance: SpeakerProvenance
    ) -> VoiceMatch? {
        guard let identity = result.identity, identity.isNamed,
            case .assign = result.resolution.outcome, result.resolution.band == .high,
            result.source == .voiceProfile
        else { return nil }
        return VoiceMatch(
            clusterKey: result.clusterID,
            person: KnownPerson(
                id: identity.id, name: identity.resolvedName, aliases: identity.aliases
            ),
            confidence: result.resolution.best?.score,
            speechSeconds: result.resolution.speechSeconds,
            provenance: provenance
        )
    }

    /// Settles the speaker map where the meeting client's names and the voice
    /// meet. The client's name stands unless a confident voice names somebody
    /// else, and where the two are spellings of one person the client's is
    /// kept as an alias.
    private func reconcilePlatformNames(
        in speakers: inout SpeakerMap, with voices: [VoiceMatch], speakerStore: SpeakerStore
    ) async {
        let people = await knownPeople()
        let before = speakers
        let aliases = speakers.reconcilePlatformNames(with: voices, among: people)
        for request in aliases {
            do {
                try await speakerStore.addAlias(request.alias, to: request.identityID)
            } catch {
                Log.processing.notice(
                    "platform name alias skipped: \(logSafeDescription(error), privacy: .public)"
                )
            }
        }
        // A name learned just now applies to the rest of this meeting as well:
        // the same person on a second device carries the same string, and has
        // no cluster of their own to be judged by.
        if !aliases.isEmpty {
            speakers.linkPlatformNames(to: await knownPeople())
        }
        if speakers != before {
            Log.processing.info(
                "platform names reconciled aliases=\(aliases.count, privacy: .public)"
            )
        }
    }

    /// Takes the names of clusters this meeting no longer has out of the
    /// speaker map, so a second pass with a different diarizer does not leave
    /// the first pass's recognised voices behind, counted as named speakers
    /// for keys no line uses.
    private func dropNamesOfVanishedClusters(store: MeetingStore) {
        do {
            let diarization = try store.readRawDiarization()
            guard !diarization.activeRuns.isEmpty else { return }
            var live = Set(
                diarization.activeRuns.flatMap { run in
                    run.clusters.map { SpeakerLabel.namespaced(chunkID: run.id, rawLabel: $0.id) }
                })
            for utterance in try store.readCanonicalTranscript()?.utterances ?? [] {
                live.insert(utterance.speakerKey)
            }
            var speakers = try store.readSpeakerMap()
            let dropped = speakers.dropEntriesForVanishedClusters(keeping: live)
            guard dropped > 0 else { return }
            try store.writeSpeakerMap(speakers)
            Log.processing.info(
                "speaker names dropped for vanished clusters count=\(dropped, privacy: .public)"
            )
        } catch {
            Log.processing.notice(
                "stale speaker names kept: \(logSafeDescription(error), privacy: .public)"
            )
        }
    }

    /// Makes sure every cluster has a vector to be matched against.
    ///
    /// The local diarizer produces them as it runs. A cloud diarizer returns
    /// labels and no vectors, so the intervals it reported are embedded here,
    /// on this Mac. That is what keeps voice memory working when diarization is
    /// not local.
    private func ensureOccurrenceVectors(
        store: MeetingStore, metadata: MeetingMetadata, diarization: RawDiarization,
        settings: AppSettings
    ) async throws {
        guard let service = backends.speakers, let extractor = backends.embeddings else { return }
        let speakerStore = await service.speakerStore
        let timeline = try store.readTimeline()

        for run in diarization.activeRuns {
            var missing: [DiarizationCluster] = []
            for cluster in run.clusters {
                let key = SpeakerLabel.namespaced(chunkID: run.id, rawLabel: cluster.id)
                if try await speakerStore.occurrenceEmbedding(
                    meetingID: metadata.id, clusterID: key
                ) == nil {
                    missing.append(cluster)
                }
            }
            guard !missing.isEmpty else { continue }

            let location = store.trackAudioLocation(
                track: run.track, metadata: metadata, timeline: timeline
            )
            guard !location.isEmpty else { continue }
            guard await localModelsAvailable() else { return }
            guard
                let audio = try scratch.trackAudio(
                    meetingID: metadata.id, track: run.track, segments: location.segments,
                    segmentsDirectory: location.directory
                )
            else { continue }

            let leadIn = timeline.leadIn(track: run.track)
            let wanted = Set(missing.map(\.id))
            // Solo speech only, computed over the whole run before narrowing
            // to the missing clusters: the voice talking across a cluster is
            // usually one that already has its vector.
            let intervals = DiarizationInterval.soloSpeech(run.intervals)
                .filter { wanted.contains($0.clusterID) }
                .map {
                    DiarizationInterval(
                        start: max(0, $0.start - leadIn), end: max(0, $0.end - leadIn),
                        clusterID: $0.clusterID, quality: $0.quality
                    )
                }
            let embeddings = try await extractor.embed(audio: audio, intervals: intervals)
            var vectors: [String: [[Float]]] = [:]
            for embedding in embeddings { vectors[embedding.clusterID, default: []].append(embedding.vector) }

            for cluster in missing {
                guard let collected = vectors[cluster.id], !collected.isEmpty else { continue }
                let key = SpeakerLabel.namespaced(chunkID: run.id, rawLabel: cluster.id)
                try await speakerStore.recordOccurrence(
                    meetingID: metadata.id, clusterID: key, track: run.track,
                    speechSeconds: cluster.speechSeconds,
                    embedding: VoiceVector.centroid(collected),
                    model: extractor.model, resolution: nil, identityID: nil,
                    source: .ai, humanVerified: false, wasExpectedParticipant: false,
                    now: clock.now
                )
            }
        }
    }

    /// Moves microphone lines that are not the local user's voice to the
    /// speaker who said them. `MicrophoneVoiceCheck` holds the rule and the
    /// measurements behind it.
    ///
    /// Runs after the remote voices are recognised, because those vectors are
    /// what a leaked line is matched against. Without a profile for the local
    /// user there is nothing to judge a line by, and every line stays theirs.
    ///
    /// Every path that assembles the transcript again calls this after it,
    /// because assembly files the whole microphone track under the local user
    /// and would put the moved lines back. A failure is logged and leaves the
    /// transcript as assembled: the check improves a meeting, and the meeting
    /// does not depend on it.
    private func checkMicrophoneVoices(
        store: MeetingStore, metadata: MeetingMetadata, settings: AppSettings
    ) async {
        do {
            try await moveMicrophoneLinesByVoice(store: store, metadata: metadata, settings: settings)
        } catch {
            Log.processing.notice(
                "microphone voice check skipped: \(logSafeDescription(error), privacy: .public)"
            )
        }
    }

    private func moveMicrophoneLinesByVoice(
        store: MeetingStore, metadata: MeetingMetadata, settings: AppSettings
    ) async throws {
        guard let service = backends.speakers, let extractor = backends.embeddings,
            let localUserID = settings.processing.localUserIdentityID
        else { return }
        let speakerStore = await service.speakerStore
        guard
            let own = try await speakerStore.searchableProfiles(model: extractor.model)
                .first(where: { $0.identity.id == localUserID })?.centroid
        else { return }
        var remote: [String: [Float]] = [:]
        for occurrence in try await speakerStore.occurrences(meetingID: metadata.id)
        where occurrence.track != .mic {
            if let vector = try await speakerStore.occurrenceEmbedding(
                meetingID: metadata.id, clusterID: occurrence.clusterID, model: extractor.model)
            {
                remote[occurrence.clusterID] = vector
            }
        }

        guard var transcript = try store.readCanonicalTranscript() else { return }
        let lines = transcript.utterances.filter {
            $0.speakerKey == SpeakerLabel.localUser
                && $0.end - $0.start >= MicrophoneVoiceCheck.minimumSeconds
        }
        guard !lines.isEmpty else { return }

        let timeline = try store.readTimeline()
        let location = store.trackAudioLocation(track: .mic, metadata: metadata, timeline: timeline)
        guard !location.isEmpty, await localModelsAvailable(),
            let audio = try scratch.trackAudio(
                meetingID: metadata.id, track: .mic, segments: location.segments,
                segmentsDirectory: location.directory
            )
        else { return }
        // Each line is its own interval group, so every vector says which line
        // it came from. The audio starts at the track's lead-in.
        let leadIn = timeline.leadIn(track: .mic)
        let intervals = lines.map {
            DiarizationInterval(
                start: max(0, $0.start - leadIn), end: max(0, $0.end - leadIn), clusterID: $0.id)
        }
        let levels = try Self.levelsDB(of: audio, intervals: intervals)
        var vectors: [String: [[Float]]] = [:]
        for embedding in try await extractor.embed(audio: audio, intervals: intervals) {
            vectors[embedding.clusterID, default: []].append(embedding.vector)
        }

        let measured = lines.compactMap { line -> MicrophoneVoiceCheck.Line? in
            guard let collected = vectors[line.id], !collected.isEmpty, let level = levels[line.id]
            else { return nil }
            let vector = VoiceVector.centroid(collected)
            return MicrophoneVoiceCheck.Line(
                id: line.id, levelDB: level, ownScore: VoiceVector.cosine(vector, own),
                remote: remote.mapValues { VoiceVector.cosine(vector, $0) })
        }
        let decisions = MicrophoneVoiceCheck.decide(measured)
        let moved = decisions.values.filter { $0 != .keep }.count
        guard moved > 0 else { return }
        transcript = MicrophoneVoiceCheck.apply(decisions, to: transcript)
        try store.writeCanonicalTranscript(transcript)
        Log.processing.info(
            "microphone voice check moved \(moved, privacy: .public) of \(lines.count, privacy: .public) lines"
        )
    }

    /// The loudness of each interval of a 16 kHz track, keyed by its cluster.
    private static func levelsDB(
        of audio: URL, intervals: [DiarizationInterval]
    ) throws -> [String: Double] {
        let samples = try MonoAudioDecoder.loadMono16k(audio)
        var levels: [String: Double] = [:]
        for interval in intervals {
            let first = max(0, Int(interval.start * 16_000))
            let last = min(samples.count, Int(interval.end * 16_000))
            guard last > first else { continue }
            levels[interval.clusterID] = MicrophoneVoiceCheck.levelDB(samples[first..<last])
        }
        return levels
    }

    /// Adds this meeting's microphone audio to the local user's own profile.
    ///
    /// The one enrolment that needs no confirmation, because on a remote call
    /// the microphone track is the local user by construction. That profile is
    /// what makes an in-person or imported recording recognizable: enrolling on
    /// call audio and testing on room audio cost 0.01 to 0.03 of similarity,
    /// with every cross-domain minimum far above the highest impostor score.
    private func learnLocalUserVoice(
        store: MeetingStore, metadata: MeetingMetadata, settings: AppSettings
    ) async throws {
        guard settings.processing.speakers.learnMyVoice,
            micHoldsLocalUserAlone(metadata, evidence: store.readSpeechEvidence()),
            let service = backends.speakers,
            let embed = backends.singleSpeakerEmbedding,
            let identityID = settings.processing.localUserIdentityID
        else { return }
        guard try await service.wantsLocalUserSample(identityID: identityID) else { return }

        let timeline = try store.readTimeline()
        // The cleaned microphone on a meeting that was cleaned, which is a
        // change to what this profile is built from. The excerpt used to be the
        // recording, and on a call taken on speakers the recording can be 81%
        // call audio. Folding that into a permanent centroid is a failure this
        // project has already had, and taking the call audio out is the larger
        // correction of the two available here.
        //
        // The smaller risk is left standing and is unmeasured. This profile is
        // matched in every other meeting against embeddings taken from raw
        // tracks, so enrolment now happens in one domain and matching in
        // another. The nearest figure there is comes from the comment above:
        // enrolling on call audio and testing on room audio cost 0.01 to 0.03
        // of similarity, well inside the margin over the highest impostor
        // score. `docs/VERIFICATION.md` names this as unverified.
        let location = store.trackAudioLocation(track: .mic, metadata: metadata, timeline: timeline)
        guard !location.isEmpty else { return }
        // The call audio has to be on its own track for "the microphone track is
        // the local user" to mean anything. Without one there is nothing to
        // check bleed against, and a call taken on a phone on speaker and
        // recorded manually would enrol whoever spoke most.
        //
        // The file existing is not that. A tap that produced nothing still
        // writes a full-length track, so this read passed on the recording that
        // needed it most: thirty-one minutes of six people, on the microphone,
        // one gesture away from a permanent centroid. The bleed net cannot
        // stand in for it either, because a silent call audio diarizes to no
        // clusters and leaves nothing to match against. `micHoldsLocalUserAlone`
        // above is the guard that means what this comment always claimed.
        guard
            !store.trackAudioLocation(
                track: .remote, metadata: metadata, timeline: timeline
            ).isEmpty
        else { return }
        guard await localModelsAvailable() else { return }
        guard
            let audio = try scratch.trackAudio(
                meetingID: metadata.id, track: .mic, segments: location.segments,
                segmentsDirectory: location.directory
            )
        else { return }

        guard let sample = try await embed(audio) else { return }
        // The sample's spans are relative to the audio submitted, which starts at
        // the track's lead-in. Everything stored is on the meeting timeline, so
        // that a span means the same thing whichever track recorded it.
        let leadIn = timeline.leadIn(track: .mic)
        let spans = sample.spans.map {
            AudioSpan(start: $0.start + leadIn, end: $0.end + leadIn)
        }
        // Declined when the microphone track's dominant voice is somebody else
        // on this call. Not a failure: the meeting is fine, the profile simply
        // learns nothing from it.
        guard
            let status = try await service.learnLocalUserVoice(
                meetingID: metadata.id, identityID: identityID, vector: sample.vector,
                speechSeconds: sample.speechSeconds, quality: sample.quality,
                spans: spans, now: clock.now
            )
        else { return }
        Log.processing.info(
            "local voice profile: \(status.recordingCount, privacy: .public) recordings, \(status.sampleCount, privacy: .public) samples"
        )
    }

    /// Adds a recording of somebody reading aloud to their voice profile.
    ///
    /// The one enrolment with no meeting behind it, and the only one a person
    /// starts on purpose. Everything else waits for a recording to exist: the
    /// microphone track of a remote call, or a name typed onto a cluster. A
    /// fresh install has neither, and a Mac used only for in-person or imported
    /// recordings never gets the first, so this is what makes the person at the
    /// keyboard recognisable before their first call.
    ///
    /// The audio has to hold one voice. `singleSpeakerEmbedding` refuses a
    /// recording where the dominant speaker holds less than three quarters of
    /// the speech, which is what stops somebody's kitchen radio, or a colleague
    /// answering a question mid-take, from joining their profile.
    public func enrolSpokenSample(
        audio: URL, identityID: IdentityID
    ) async throws(SpokenEnrollmentError) -> VoiceProfileStatus {
        guard let service = backends.speakers, let embed = backends.singleSpeakerEmbedding else {
            throw .modelsUnavailable
        }
        let sample: SingleSpeakerSample?
        do {
            sample = try await embed(audio)
        } catch {
            Log.processing.notice(
                "spoken enrolment could not be embedded: \(logSafeDescription(error), privacy: .public)"
            )
            throw .modelsUnavailable
        }
        guard let sample, !sample.spans.isEmpty else { throw .noSingleVoice }

        // The spans are inside this recording, which is the whole of it, so
        // there is no timeline to move them onto. The identifier names the file
        // rather than a meeting, and no meeting can be named that, so a
        // retraction that walks meetings never reaches these rows by accident.
        let recordingID = "enrollment-\(audio.deletingPathExtension().lastPathComponent)"
        let store = await service.speakerStore
        let result: Result<VoiceProfileStatus, VoiceEnrollmentRejection>
        do {
            result = try await store.enrol(
                VoiceEnrollmentCandidate(
                    identityID: identityID,
                    vector: sample.vector,
                    model: .fluidAudioOffline,
                    speechSeconds: sample.speechSeconds,
                    qualityScore: sample.quality,
                    source: .spokenEnrollment,
                    evidence: [
                        VoiceEvidence(
                            meetingID: recordingID, track: .mic, spans: sample.spans,
                            confirmation: .spokenEnrollment
                        )
                    ]
                ),
                now: clock.now
            )
        } catch {
            Log.processing.error(
                "spoken enrolment not stored: \(logSafeDescription(error), privacy: .public)"
            )
            throw .modelsUnavailable
        }
        switch result {
        case .success(let status):
            Log.processing.info(
                "spoken enrolment: \(status.sampleCount, privacy: .public) samples, \(Int(status.speechSeconds), privacy: .public)s"
            )
            return status
        case .failure(let rejection):
            throw .rejected(rejection)
        }
    }

    /// Asks the cloud model which of the still-unnamed speakers it heard a name
    /// for, and files the answers as suggestions.
    ///
    /// Runs last, after sensor names, the microphone track and voice matching
    /// have all had their say, so the model is asked only about what the
    /// meeting could not work out for itself. Nothing here writes to
    /// `speakers.map.json`: a suggestion becomes an assignment when a person
    /// accepts it, through the same path as choosing the name by hand.
    private func suggestSpeakerNames(
        store: MeetingStore, metadata: MeetingMetadata, settings: AppSettings
    ) async throws {
        guard settings.enrichment.suggestSpeakers else { return }
        // An empty identifier means the user is mid-edit in Settings.
        guard !settings.models.metadata.isEmpty else { return }
        // This setting defaults on, and both speech backends default to local,
        // so on a fresh install with no key this stage would throw a failure
        // that is not retryable and stop the meeting before the markdown and
        // the mixdown are written. Nothing here was asked for by a user who
        // never configured the cloud.
        let reasoner = languageModels(settings)
        guard await reasoner.isConfigured() else { return }
        guard let transcript = try store.readCanonicalTranscript() else { return }
        let speakers = try store.readSpeakerMap()
        let labels = transcript.speakerKeys.filter {
            $0 != SpeakerLabel.localUser
                && !$0.hasSuffix(SpeakerLabel.unattributed)
                && speakers.entries[$0] == nil
                // A person took this name off deliberately, so the model is not
                // asked to produce another one for them.
                && !speakers.clearedKeys.contains($0)
        }
        guard !labels.isEmpty else { return }

        // Everyone the meeting named keeps their name, and only the labels
        // being asked about stay labels. The pattern that identifies a speaker
        // is someone addressing them by name, and it cannot be read when the
        // person doing the addressing is also anonymous.
        let unnamed = Set(labels)
        let renderer = TranscriptRenderer()
        let numbers = SpeakerNumbers(transcript.utterances)
        let rendered = transcript.utterances.map { utterance -> String in
            let key = utterance.speakerKey
            let who = unnamed.contains(key) ? key : speakers.resolvedName(for: utterance, numbers: numbers)
            return "[\(renderer.timecode(utterance.start))] \(who): \(utterance.text)"
        }.joined(separator: "\n")

        // Both lists name people in this one meeting. Neither is a directory,
        // and the People directory is deliberately not sent.
        var hints = (metadata.calendar?.attendees ?? []).map(ParticipantNames.displayName(calendar:))
        hints.append(contentsOf: metadata.participants.map(\.displayName))

        let suggestions = try await reasoner.resolveSpeakers(
            SpeakerResolutionRequest(
                transcript: String(rendered.prefix(Self.transcriptLimit(settings, openAI: 60_000))),
                labels: labels,
                humanContext: store.readNotes(),
                nameHints: Array(Set(hints)).sorted(),
                localUserName: micHoldsLocalUserAlone(
                    metadata, evidence: store.readSpeechEvidence()
                ) ? settings.localUserName : nil
            ),
            model: settings.models.metadata
        )
        notePaidResponse(metadata.id)

        // Dismissals are the user's, so a re-run keeps them rather than
        // offering a name they have already turned down.
        var set = store.readSpeakerSuggestions()
        let offered = suggestions.map {
            SpeakerNameSuggestion(
                label: $0.label,
                name: $0.name,
                confidence: $0.confidence,
                quote: $0.quote,
                atSeconds: $0.atSeconds,
                expandedFromCalendar: $0.expandedFromCalendar
            )
        }
        // The model's own answer is checkable against the transcript it read,
        // and the ones that do not check out are the ones that were wrong.
        set.suggestions = SpeakerSuggestionEvidence.verified(offered, against: transcript)
        if set.suggestions.count < offered.count {
            Log.processing.info(
                "speaker suggestions dropped: \(offered.count - set.suggestions.count, privacy: .public) with no evidence behind them"
            )
        }
        set.generatedAt = clock.now
        try store.writeSpeakerSuggestions(set)
        Log.processing.info(
            "speaker suggestions: \(set.visible(forUnnamed: unnamed).count, privacy: .public) of \(labels.count, privacy: .public) unnamed"
        )
    }

    /// How much transcript one reasoning stage reads.
    ///
    /// OpenAI reads a bounded amount in a single request. The other providers
    /// split a long meeting into parts that fit the window the person set, so
    /// nothing needs cutting off before they see it.
    private static func transcriptLimit(_ settings: AppSettings, openAI: Int) -> Int {
        settings.models.metadataProvider == .openAI ? openAI : openAI * 5
    }

    /// Whether the cloud stages this meeting wanted were passed over for want
    /// of a key.
    ///
    /// Both optional cloud stages skip silently on purpose, so a user who runs
    /// everything on this Mac is never shown a failure for something they did
    /// not ask for. That left a stored key which goes missing looking exactly
    /// like one that was never set.
    private func recordMissingKey(
        _ metadata: inout MeetingMetadata, settings: AppSettings
    ) async {
        let wantsCloud = settings.enrichment.wantsAnything || settings.enrichment.suggestSpeakers
        guard wantsCloud else {
            metadata.processing.skippedForMissingKey = false
            return
        }
        // An empty model is a half-typed identifier for OpenAI. For any other
        // provider it means none was ever chosen, and the stages were passed
        // over for that, which the person is told rather than left to wonder.
        guard !settings.models.metadata.isEmpty else {
            metadata.processing.skippedForMissingKey = settings.models.metadataProvider != .openAI
            return
        }
        metadata.processing.skippedForMissingKey = await !languageModels(settings).isConfigured()
    }

    /// What enrichment asks about a meeting, or nil when it has no words yet.
    ///
    /// Shared with the developer tools, so a summary rewritten from the
    /// command line is asked for exactly as the app asks for it.
    public static func enrichmentRequest(
        store: MeetingStore, metadata: MeetingMetadata, settings: AppSettings, folders: [EnrichmentFolder]
    ) throws -> EnrichmentRequest? {
        guard let transcript = try store.readCanonicalTranscript(), !transcript.utterances.isEmpty else {
            return nil
        }
        let speakers = try store.readSpeakerMap()
        let text = TranscriptRenderer().plainText(transcript: transcript, speakers: speakers)
        return EnrichmentRequest(
            transcript: String(text.prefix(transcriptLimit(settings, openAI: 120_000))),
            humanNotes: store.readNotes(),
            participants: speakers.entries.values.map(\.displayName),
            provider: metadata.provider,
            durationSeconds: metadata.durationSeconds,
            wantsTitle: settings.enrichment.generateTitle,
            wantsDescription: settings.enrichment.generateDescription,
            wantsSummary: settings.enrichment.generateSummary,
            wantsNotes: settings.enrichment.generateNotes,
            folders: folders,
            startedAt: metadata.startedAt
        )
    }

    /// Joins the lines of a conversation, and when they are longer than the limit
    /// keeps the start and the end of each recording's lines, in proportion to
    /// how much it said, and drops the middle. A conversation is cut across
    /// every recording instead of losing the last ones whole, and each recording
    /// still shows how it opened and how it ended. A single cut at the limit
    /// would summarize only the first recordings.
    ///
    /// The chunked path in `ChunkedLanguageModel` reads everything and is used
    /// for the providers that have it. OpenAI reads one bounded request, which
    /// is the case this exists for, and the other providers still have the
    /// larger limit applied here.
    private static let omission = "[The rest of this recording is left out here.]"

    private static func evenlyCut(_ lines: [(recordingID: String, text: String)], limit: Int) -> String {
        let total = lines.reduce(0) { $0 + $1.text.count + 1 }
        guard total > limit else { return lines.map(\.text).joined(separator: "\n") }
        var indices: [String: [Int]] = [:]
        for (index, line) in lines.enumerated() { indices[line.recordingID, default: []].append(index) }
        var kept: [Int: String] = [:]
        for (_, own) in indices {
            let size = own.reduce(0) { $0 + lines[$1].text.count + 1 }
            let budget = limit * size / total
            if size <= budget {
                for index in own { kept[index] = lines[index].text }
                continue
            }
            var used = 0
            var head = 0
            while head < own.count, used + lines[own[head]].text.count + 1 <= budget / 2 {
                used += lines[own[head]].text.count + 1
                head += 1
            }
            var tail = own.count
            while tail > head, used + lines[own[tail - 1]].text.count + 1 <= budget {
                used += lines[own[tail - 1]].text.count + 1
                tail -= 1
            }
            for index in own[..<head] + own[tail...] { kept[index] = lines[index].text }
            // Said where the middle went, so a reader of the request does not
            // take the two ends for one unbroken stretch.
            if head < own.count, tail > head {
                if tail < own.count {
                    kept[own[tail]] = omission + "\n" + lines[own[tail]].text
                } else if head > 0 {
                    kept[own[head - 1]] = lines[own[head - 1]].text + "\n" + omission
                }
            }
            // A recording is never cut to nothing: its first line is kept as
            // far as its share reaches.
            if head == 0, tail == own.count, budget > 0 {
                kept[own[0]] = String(lines[own[0]].text.prefix(budget))
            }
        }
        return kept.keys.sorted().compactMap { kept[$0] }.joined(separator: "\n")
    }

    /// Every recording's notes, each stamped on the conversation's timeline like
    /// the transcript lines. A note carries the wall-clock time it was typed, so
    /// one written during a later recording lands at its place in the
    /// conversation. Nil when nobody wrote any.
    private static func conversationNotes(_ conversation: LogicalMeeting) -> String? {
        let renderer = TranscriptRenderer()
        var timed: [MeetingNoteEntry] = []
        var untimed: [String] = []
        for recording in conversation.recordings {
            for entry in MeetingNoteEntry.entries(
                in: recording.store.readNotes(), startedAt: conversation.startedAt)
            {
                if entry.at != nil { timed.append(entry) } else { untimed.append(entry.text) }
            }
        }
        timed.sort { ($0.at ?? 0) < ($1.at ?? 0) }
        let lines = untimed + timed.map { "[\(renderer.timecode($0.at ?? 0))] \($0.text)" }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// What enrichment asks about a conversation that was recorded more than
    /// once: every recording's words in the order the conversation happened.
    ///
    /// Each line is stamped on the conversation's timeline, the one the summary
    /// tab and the player seek on, so a moment the model returns lands on the
    /// recording that holds it. The duration is the length of that timeline,
    /// which includes the gaps between recordings, so a moment in a late
    /// recording is not discarded as past the end. Notes are every
    /// recording's, stamped on the same timeline.
    public static func enrichmentRequest(
        conversation: LogicalMeeting, metadata: MeetingMetadata, settings: AppSettings,
        folders: [EnrichmentFolder]
    ) throws -> EnrichmentRequest? {
        guard conversation.isSplit else {
            return try enrichmentRequest(
                store: conversation.primary.store, metadata: metadata, settings: settings,
                folders: folders)
        }
        let lines = conversation.combinedTranscript()
        guard !lines.isEmpty else { return nil }
        let renderer = TranscriptRenderer()
        let text = evenlyCut(
            lines.map { line in
                (
                    recordingID: line.recordingID,
                    text:
                        "[\(renderer.timecode(line.timelineStart))] \(line.speakerName): \(line.utterance.text)"
                )
            }, limit: transcriptLimit(settings, openAI: 120_000))
        var participants: [String] = []
        for recording in conversation.recordings {
            let speakers = (try? recording.store.readSpeakerMap()) ?? SpeakerMap()
            for name in speakers.entries.values.map(\.displayName) where !participants.contains(name) {
                participants.append(name)
            }
        }
        let timelineEnd = conversation.recordings.map {
            $0.metadata.startedAt.timeIntervalSince(conversation.startedAt) + $0.metadata.durationSeconds
        }.max()
        return EnrichmentRequest(
            transcript: text,
            humanNotes: conversationNotes(conversation),
            participants: participants,
            provider: metadata.provider,
            durationSeconds: max(conversation.durationSeconds, timelineEnd ?? 0),
            wantsTitle: settings.enrichment.generateTitle,
            wantsDescription: settings.enrichment.generateDescription,
            wantsSummary: settings.enrichment.generateSummary,
            wantsNotes: settings.enrichment.generateNotes,
            folders: folders,
            startedAt: metadata.startedAt
        )
    }

    private enum EnrichmentOutcome {
        /// The model answered and the answer was applied.
        case wrote
        /// There are no words to summarize, so nothing can ever be asked.
        case nothingToSummarize
        /// Not asked, or the answer was not applied: no key, a setting that is
        /// off, or the recording was linked under another one meanwhile.
        case skipped
    }

    @discardableResult
    private func runEnrichment(
        store: MeetingStore, metadata: inout MeetingMetadata, settings: AppSettings,
        asksForFolders: Bool = true, beforeWriting: (() throws -> Void)? = nil
    ) async throws -> EnrichmentOutcome {
        guard settings.enrichment.wantsAnything else { return .skipped }
        guard !settings.models.metadata.isEmpty else { return .skipped }
        // Same reason as the speaker suggestion above: titles and summaries are
        // the one part of Pipit that needs the cloud, and wanting them by
        // default must not fail a meeting for someone who runs everything here.
        let reasoner = languageModels(settings)
        guard await reasoner.isConfigured() else { return .skipped }
        let folders = asksForFolders ? folderCatalogue(for: metadata, settings: settings) : []
        // Read through the conversation, so a recording that has continuations
        // is summarized as one meeting rather than up to where it ended.
        let request: EnrichmentRequest?
        if let conversation = repository.logicalMeeting(id: metadata.id), conversation.id == metadata.id {
            request = try Self.enrichmentRequest(
                conversation: conversation, metadata: metadata, settings: settings, folders: folders)
        } else {
            request = try Self.enrichmentRequest(
                store: store, metadata: metadata, settings: settings, folders: folders)
        }
        guard let request else { return .nothingToSummarize }
        let enrichment = try await reasoner.enrich(request, model: settings.models.metadata)
        notePaidResponse(metadata.id)
        // Linked under another recording while the request was in flight: the
        // conversation writes the summary, from every recording, and this
        // answer covers only some of them.
        if (try? store.readMetadata())?.mergedIntoMeetingID != nil { return .skipped }
        pendingFolderCandidates[metadata.id] = enrichment.folderCandidates

        // A human title always wins; the AI title only fills an empty slot.
        if let title = enrichment.title, !title.isEmpty { metadata.titles.ai = title }
        if let description = enrichment.description, metadata.descriptionText == nil {
            metadata.descriptionText = description
        }

        // Composed by the type that parses it back, so the headings the reader
        // splits on and the headings the writer emits cannot drift apart.
        let document = SummaryDocument(
            summary: enrichment.summary, generatedNotes: enrichment.notes
        )
        if !document.isEmpty {
            // Written to summary.md, never to notes.md: the user's notes are theirs.
            try beforeWriting?()
            if let structure = enrichment.generatedSummary {
                try store.writeSummary(document.markdown, structure: structure)
            } else {
                try store.writeSummary(document.markdown)
            }
        }
        return .wrote
    }

    /// Renders `transcript.md` from what is on disk now.
    ///
    /// Split out of `finish` so a caller that only wants the document rewritten
    /// can have that without the calendar link and the mixdown beside it.
    private func writeTranscriptMarkdown(
        store: MeetingStore, metadata: MeetingMetadata
    ) async throws {
        guard let transcript = try store.readCanonicalTranscript() else { return }
        let speakers = try store.readSpeakerMap()
        let renderer = TranscriptRenderer()
        try store.writeTranscriptMarkdown(
            renderer.markdown(
                transcript: transcript,
                speakers: speakers,
                title: metadata.displayTitle,
                startedAt: metadata.startedAt,
                durationSeconds: metadata.durationSeconds,
                participants: await participants(in: speakers)
            ))
        try await writeConversationMarkdown(containing: metadata.id)
    }

    /// Writes the whole conversation into the `transcript.md` of the recording
    /// it started with, when it is made of several recordings.
    ///
    /// That folder is the one a person opens, and its parts sit inside it, so
    /// its transcript reads as the meeting rather than as its first few
    /// minutes. Each part keeps its own `transcript.md` in its own folder.
    func writeConversationMarkdown(containing meetingID: String) async throws {
        guard let conversation = repository.logicalMeeting(id: meetingID), conversation.isSplit
        else { return }
        var participants: [TranscriptParticipant] = []
        for recording in conversation.recordings {
            guard let speakers = try? recording.store.readSpeakerMap() else { continue }
            for participant in await self.participants(in: speakers)
            where !participants.contains(where: { $0.name == participant.name }) {
                participants.append(participant)
            }
        }
        let primary = conversation.primary
        try primary.store.writeTranscriptMarkdown(
            TranscriptRenderer().markdown(
                conversation: conversation.combinedTranscript(),
                parts: conversation.recordings.map { ($0.metadata.id, $0.metadata.startedAt) },
                title: primary.metadata.displayTitle,
                startedAt: conversation.startedAt,
                durationSeconds: conversation.durationSeconds,
                participants: participants.sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
            ))
    }

    /// The title is part of transcript.md and enrichment may have written one,
    /// so the document is rendered again when it did. Nothing else in the
    /// archive depends on the title.
    private func renderTranscriptAgain(
        ifTitleChangedFrom title: String, store: MeetingStore, metadata: inout MeetingMetadata
    ) async throws {
        // A rename made while the request ran is on disk. The merged titles go
        // back into the meeting's own copy, which the completion report and the
        // folder filing read next.
        if var current = try? store.readMetadata() {
            Self.mergeTitles(from: metadata, into: &current)
            metadata.titles = current.titles
        }
        guard metadata.displayTitle != title else { return }
        // Saved before rendering: a split meeting's combined document reads its
        // title from the metadata on disk.
        try persist(metadata, to: store)
        try await writeTranscriptMarkdown(store: store, metadata: metadata)
    }

    /// Renders the derived files and links the calendar event.
    private func finish(
        store: MeetingStore, metadata: inout MeetingMetadata, settings: AppSettings
    ) async throws {
        let timeline = try store.readTimeline()
        // Without the manifest the length on record is the only one.
        if store.hasRawFiles(metadata) { metadata.durationSeconds = timeline.duration }

        // The event is linked before the document is rendered, because a
        // calendar title is the one the document then carries.
        if metadata.calendar == nil, let calendar {
            if let match = await calendar.bestMatch(
                startedAt: metadata.startedAt,
                endedAt: metadata.endedAt,
                meetingURL: metadata.meetingURL,
                providerMeetingID: metadata.providerMeetingID
            ) {
                metadata.calendar = match.link
                metadata.titles.calendar = match.link.title
                metadata.participants = ParticipantNames.adding(
                    calendarAttendees: match.link.attendees, to: metadata.participants
                )
            }
        }

        // Saved before rendering: a split meeting's combined document reads its
        // title from the metadata on disk. Read back, so the document carries a
        // title a person typed meanwhile too.
        try persist(metadata, to: store)
        if let saved = try? store.readMetadata() { metadata.titles = saved.titles }
        try await writeTranscriptMarkdown(store: store, metadata: metadata)

        // recording.m4a is derivable and entirely optional; a failure here must
        // not fail the meeting.
        if !FileManager.default.fileExists(atPath: store.layout.recordingAudio.path) {
            do {
                try AudioMixer().mix(
                    mic: store.trackAudioLocation(track: .mic, metadata: metadata, timeline: timeline),
                    remote: store.trackAudioLocation(track: .remote, metadata: metadata, timeline: timeline),
                    to: store.layout.recordingAudio
                )
            } catch {
                Log.processing.notice("mixdown skipped: \(logSafeDescription(error), privacy: .public)")
            }
        }
    }

    private func report(
        _ metadata: MeetingMetadata, chunks: (Int, Int)?,
        fraction: Double? = nil, detail: String? = nil, step: ProcessingStep? = nil, isWaiting: Bool = false
    ) {
        // Chunks of one track are a share of the whole step when the step
        // runs over several tracks.
        let chunkFraction = chunks.flatMap { done, total in total > 0 ? Double(done) / Double(total) : nil }
        // The transcribing stage starts by removing echo from a call's
        // microphone. Naming it from the first report keeps the steps in order,
        // so the pane never ticks echo removal off and then goes back to it.
        let isCleaning =
            metadata.processing.state == .transcribing && metadata.cleaningOutcome == nil
            && metadata.source.capturesRemoteAudio
        onProgress(
            Progress(
                meetingID: metadata.id,
                state: metadata.processing.state,
                completedChunks: chunks?.0 ?? 0,
                totalChunks: chunks?.1 ?? 0,
                title: metadata.displayTitle,
                fraction: fraction ?? chunkFraction.map { trackShare.of($0) },
                detail: detail,
                step: step ?? (isCleaning ? .removeEcho : nil),
                isWaiting: isWaiting
            ))
    }

    /// Re-assembles the canonical transcript from the raw chunks on disk and
    /// re-renders the Markdown. Makes no API call. Used after an assembly
    /// improvement, so a meeting processed under the old rules picks them up.
    public func rebuildTranscript(meetingID: String) async throws {
        guard !hasUnfinishedTrim(meetingID) else { throw TrimError.inProgress }
        try await rebuildTranscriptAfterTrim(meetingID: meetingID)
    }

    /// The rebuild itself, without the refusal a trim in progress earns it:
    /// finishing the trim is what calls it.
    private func rebuildTranscriptAfterTrim(meetingID: String) async throws {
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            throw StorageError.meetingNotFound(id: meetingID)
        }
        let raw = try found.store.readRawTranscriptForAssembly()
        guard !raw.chunks.isEmpty else {
            // The raw transcription was deleted. A trim cut the assembled
            // transcript itself, and the document is written from that.
            if !found.store.hasRawFiles(found.metadata) {
                try await rerenderMarkdown(store: found.store, metadata: found.metadata)
            }
            return
        }
        // Here as well as in `applySensorNames`, because this is the cheap
        // button and the one a person reaches for. Re-analysing also sheds
        // these, but it re-clusters the whole recording for minutes to do it,
        // and a name read off the page needs neither the audio nor the
        // diarizer to be taken back.
        var speakers = try found.store.readSpeakerMap()
        if speakers.dropIconNamedSensorEntries() > 0 {
            try found.store.writeSpeakerMap(speakers)
        }
        // The diarization has to come with the words. Without it a locally
        // processed meeting re-assembles with every speaker collapsed into one
        // cluster, and every name in the speaker map stops matching.
        let diarization = try found.store.readRawDiarization()
        let assembler = makeAssembler()
        let transcript = assembler.assemble(
            raw: raw,
            diarization: diarization,
            speech: found.store.readSpeechEvidence(),
            sensors: await sensorRecord(store: found.store, metadata: found.metadata),
            micTrackIsLocalUser: micHoldsLocalUserAlone(
                found.metadata, evidence: found.store.readSpeechEvidence()
            ),
            generatedAt: clock.now
        )
        try found.store.writeCanonicalTranscript(transcript)
        if micHoldsLocalUserAlone(found.metadata, evidence: found.store.readSpeechEvidence()) {
            await checkMicrophoneVoices(
                store: found.store, metadata: found.metadata, settings: settingsProvider())
        }
        // Read back rather than rendered from what was just assembled, so the
        // boundaries a person put in the transcript are in the markdown too.
        try await rerenderMarkdown(store: found.store, metadata: found.metadata)
    }

    /// What came of a trim. The cut itself and what follows it are reported
    /// apart: once the files are swapped the meeting is trimmed, and a failure
    /// to rebuild its transcript does not undo that.
    public struct TrimOutcome: Sendable, Equatable {
        /// Why the meeting was not trimmed, or not fully: nil when the files
        /// are cut and the record is written.
        public var failure: TrimError?
        /// The meeting is trimmed, and the transcript could not be rebuilt
        /// from what is left.
        public var transcriptNotRebuilt: Bool

        public init(failure: TrimError? = nil, transcriptNotRebuilt: Bool = false) {
            self.failure = failure
            self.transcriptNotRebuilt = transcriptNotRebuilt
        }
    }

    /// Cuts a finished meeting down to the range the person kept, then writes
    /// its transcript, summary and mixdown again from what is left.
    ///
    /// Holds the job slot and the folder from the first file swapped to the end
    /// of the voice-memory step, so no stage and no queued job reads or writes
    /// a meeting halfway through being cut. `backups` is where redoing the
    /// microphone copies files to; what it holds of this meeting goes too.
    ///
    /// `reported` is called once with the outcome as soon as the person can be
    /// told it: when the files are cut and the transcript rebuilt, before
    /// processing writes the summary again, or with the reason when the trim
    /// stopped. Writing the summary is a model call that can take longer than
    /// the cut itself, and the meeting shows it as processing meanwhile.
    public func trim(
        meetingID: String, to range: TrimRange, backups: URL? = nil,
        reported: @Sendable (TrimOutcome) async -> Void = { _ in }
    ) async -> TrimOutcome {
        guard !running.contains(meetingID),
            let found = repository.findMeeting(id: meetingID, includingMerged: true)
        else { return await reporting(TrimOutcome(failure: .notFinished), to: reported) }
        if FileManager.default.fileExists(atPath: found.store.layout.trimJournal.path) {
            // An earlier trim stopped part way. It is finished here, and the
            // range chosen against the meeting as it was is not applied.
            var outcome = await finishInterruptedTrim(found, backups: backups)
            if outcome.failure == nil { outcome.failure = .interrupted }
            return await reporting(outcome, to: reported)
        }
        // Wall time, not `clock`, which tests stop: these are for the log.
        let started = Date()
        await beginTrimWork(meetingID)
        let waited = Date().timeIntervalSince(started)
        let result = Result { try MeetingTrimmer().trim(store: found.store, to: range, at: clock.now) }
        if case .failure(let error) = result {
            let failure = (error as? TrimError) ?? .filesNotWritten
            Log.processing.error("trim failed: \(failure.logSafeDescription, privacy: .public)")
            // A swap that stopped part way is finished now, not at the next
            // launch, so the meeting is not left half cut meanwhile.
            guard FileManager.default.fileExists(atPath: found.store.layout.trimJournal.path) else {
                endTrimWork(meetingID)
                return await reporting(TrimOutcome(failure: failure), to: reported)
            }
        } else {
            Log.processing.info(
                "trimmed meeting=\(found.metadata.logIdentifier, privacy: .public) kept=\(range.seconds, privacy: .public)s waited=\(waited, format: .fixed(precision: 1), privacy: .public)s cut=\(Date().timeIntervalSince(started) - waited, format: .fixed(precision: 1), privacy: .public)s"
            )
        }
        return await carryOutTrim(found, backups: backups, reported: reported, started: started)
    }

    private func reporting(_ outcome: TrimOutcome, to reported: @Sendable (TrimOutcome) async -> Void) async
        -> TrimOutcome
    {
        await reported(outcome)
        return outcome
    }

    /// Finishes every trim that was interrupted, at launch, removes what a trim
    /// that stopped earlier left beside the files, and makes the voice-memory
    /// adjustments a trim could not make when it ran. A meeting is either
    /// trimmed completely or not at all.
    public func finishInterruptedTrims(backups: URL? = nil) async {
        let ids = repository.listMeetings().map(\.id) + repository.mergedMeetingIDs()
        for id in ids {
            guard let found = repository.findMeeting(id: id, includingMerged: true) else { continue }
            // A stat each: the journal, the marker a trim leaves while staging,
            // and the parked voice adjustments.
            if FileManager.default.fileExists(atPath: found.store.layout.trimJournal.path) {
                _ = await finishInterruptedTrim(found, backups: backups)
            } else if FileManager.default.fileExists(atPath: found.store.layout.trimStaging.path) {
                MeetingTrimmer.removeLeftovers(layout: found.store.layout)
            }
            await applyPendingVoiceAdjustments(found.store, meetingID: id)
        }
    }

    /// Refuses an edit to a meeting's speakers while a trim is still changing
    /// its files or moving the voice memory, and while the memory owes it an
    /// adjustment that cannot be made. After that the files are where they
    /// will stay, and an edit is safe even though processing is not finished.
    ///
    /// Parked adjustments are tried first, so they do not refuse an edit
    /// that the memory, now reachable, can already take. With no voice memory
    /// at all there is no evidence to record against moved times, and nothing
    /// to wait for.
    private func requireNoTrimPending(_ meetingID: String) async throws {
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else { return }
        if found.store.trimIsChangingFiles { throw TrimError.inProgress }
        guard backends.speakers != nil else { return }
        if await !applyPendingVoiceAdjustments(found.store, meetingID: meetingID) {
            throw TrimError.voicePending
        }
        // Applying them is a wait, and a trim may have started in it.
        if found.store.trimIsChangingFiles { throw TrimError.inProgress }
    }

    /// Whether a trim of this meeting stopped part way and has not been
    /// finished, which every other change to its files waits out.
    private func hasUnfinishedTrim(_ meetingID: String) -> Bool {
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else { return false }
        return FileManager.default.fileExists(atPath: found.store.layout.trimJournal.path)
    }

    /// Takes the meeting, its folder and the job slot for the length of a
    /// trim's swap and voice step.
    private func beginTrimWork(_ meetingID: String) async {
        running.insert(meetingID)
        holdFolder(meetingID)
        // Like every job: not while a call is being recorded.
        await waitForSlot()
    }

    /// Called with a stage name as a trim passes it: "swapped" with the slot
    /// and folder still held, and "settling" after its marker is gone. A test
    /// waits in it to put another job beside the trim.
    private var trimCheckpoint: (@Sendable (String) async -> Void)?

    public func setTrimCheckpoint(_ body: (@Sendable (String) async -> Void)?) {
        trimCheckpoint = body
    }

    private func endTrimWork(_ meetingID: String) {
        running.remove(meetingID)
        releaseFolder(meetingID)
        jobLock.release()
    }

    private func finishInterruptedTrim(
        _ found: (metadata: MeetingMetadata, store: MeetingStore), backups: URL?
    ) async -> TrimOutcome {
        guard !running.contains(found.metadata.id) else { return TrimOutcome() }
        await beginTrimWork(found.metadata.id)
        return await carryOutTrim(found, backups: backups)
    }

    /// Carries a trim from wherever it stopped to the end: the swap, the voice
    /// memory, the backups, the transcript and processing. Each step is
    /// recorded as it completes, so a second interruption resumes after it.
    /// Expects the meeting taken with `beginTrimWork` and releases it itself.
    ///
    /// The slot and the folder are kept through the voice step. That step is
    /// recorded in the voice database as well, and a job queued behind the
    /// trim, a launch sweep or a second click on Trim must not meet it half
    /// done or record evidence the shift would then move again.
    ///
    /// `reported` is called once, with the outcome, before processing writes
    /// the summary again or when the swap could not be finished. `started` is
    /// when the trim was asked for, for the timings in the log.
    private func carryOutTrim(
        _ found: (metadata: MeetingMetadata, store: MeetingStore), backups: URL?,
        reported: @Sendable (TrimOutcome) async -> Void = { _ in }, started: Date = Date()
    ) async -> TrimOutcome {
        let store = found.store
        let meetingID = found.metadata.id
        var held = true
        func release() {
            guard held else { return }
            held = false
            endTrimWork(meetingID)
        }
        defer { release() }

        var finished: TrimJournal?
        do {
            finished = try MeetingTrimmer().finishInterrupted(store: store)
        } catch {
            Log.processing.error("trim not finished: \(logSafeDescription(error), privacy: .public)")
        }
        guard var journal = finished, journal.swapped else {
            return await reporting(TrimOutcome(failure: .filesNotWritten), to: reported)
        }

        // What was decoded from the old audio, and what redoing the
        // microphone copied from it, both hold the removed stretch.
        scratch.discard(meetingID: meetingID)
        if let backups {
            try? FileManager.default.removeItem(at: backups.appendingPathComponent(meetingID, isDirectory: true))
        }
        if !journal.voiceMemoryAdjusted {
            let adjustment = TrimVoiceAdjustment(
                trimID: journal.id, start: journal.start, end: journal.end,
                clusterSeconds: journal.clusterSeconds)
            if await adjustVoiceMemory(adjustment, meetingID: meetingID, store: store) {
                journal.voiceMemoryAdjusted = true
                try? store.writeTrimJournal(journal)
            }
        }
        await trimCheckpoint?("swapped")
        release()

        var outcome = TrimOutcome()
        do {
            try await rebuildTranscriptAfterTrim(meetingID: meetingID)
        } catch {
            outcome.transcriptNotRebuilt = true
            Log.processing.error("transcript not rebuilt after trim: \(logSafeDescription(error), privacy: .public)")
        }
        let cutAt = Date()
        Log.processing.info(
            "trim reported after \(cutAt.timeIntervalSince(started), format: .fixed(precision: 1), privacy: .public)s"
        )
        await reported(outcome)
        await process(meetingID: meetingID)
        Log.processing.info(
            "trim processing finished after \(Date().timeIntervalSince(cutAt), format: .fixed(precision: 1), privacy: .public)s"
        )
        // Looked up again: the path in hand is the one before any move. The
        // marker stays until the voice memory has been dealt with, and goes
        // before the rename, which moves the folder it is in.
        guard journal.voiceMemoryAdjusted,
            let current = repository.findMeeting(id: meetingID, includingMerged: true)
        else { return outcome }
        current.store.removeTrimJournal()
        await trimCheckpoint?("settling")
        // The folder is named for the meeting's start, which has moved. Once,
        // here, unless a job is in or waiting for the folder: renaming under
        // it would have it recreate the old path. The launch sweep then does
        // it.
        if !heldByOthers(meetingID, besidesSelf: false) { repository.settleFolderName(for: current.metadata) }
        return outcome
    }

    /// Moves the voice memory with a trim, or parks the adjustment in the
    /// meeting folder when the memory cannot be reached, to be made at the
    /// next launch with the database open. Parked rather than left in the
    /// journal, which would lock the meeting until then. Earlier parked
    /// adjustments go first, and a new one that cannot be made parks behind
    /// them, so they are always made in the order the trims were. Returns
    /// whether it was done or parked.
    private func adjustVoiceMemory(
        _ adjustment: TrimVoiceAdjustment, meetingID: String, store: MeetingStore
    ) async -> Bool {
        if await applyPendingVoiceAdjustments(store, meetingID: meetingID), let service = backends.speakers {
            do {
                try await service.speakerStore.trimEvidence(
                    meetingID: meetingID, trimID: adjustment.trimID, keepingFrom: adjustment.start,
                    to: adjustment.end, clusterSeconds: adjustment.clusterSeconds, now: clock.now)
                return true
            } catch {
                Log.processing.error("voice memory not trimmed: \(logSafeDescription(error), privacy: .public)")
            }
        }
        var pending = store.readPendingVoiceAdjustments()
        if !pending.contains(where: { $0.trimID == adjustment.trimID }) { pending.append(adjustment) }
        return (try? store.writePendingVoiceAdjustments(pending)) != nil
    }

    /// Makes the adjustments parked by trims that ran while the voice memory
    /// was out of reach, oldest first, each at most once. Returns whether none
    /// is left.
    @discardableResult
    private func applyPendingVoiceAdjustments(_ store: MeetingStore, meetingID: String) async -> Bool {
        guard FileManager.default.fileExists(atPath: store.layout.trimVoicePending.path) else { return true }
        let pending = store.readPendingVoiceAdjustments()
        guard !pending.isEmpty else { return true }
        guard let service = backends.speakers else { return false }
        var remaining = pending
        for adjustment in pending {
            do {
                try await service.speakerStore.trimEvidence(
                    meetingID: meetingID, trimID: adjustment.trimID, keepingFrom: adjustment.start,
                    to: adjustment.end, clusterSeconds: adjustment.clusterSeconds, now: clock.now)
                remaining.removeFirst()
            } catch {
                break
            }
        }
        try? store.writePendingVoiceAdjustments(remaining)
        return remaining.isEmpty
    }

    /// Re-renders the transcript after a human speaker correction.
    ///
    /// Changing a name is a side-file edit: raw diarization is untouched and no
    /// API call happens. Isolated to the actor so it cannot race the speaker map
    /// written by a resolution stage in flight.
    ///
    /// A confirmation is also identity truth, so when it names an identity with
    /// enough clean speech behind it, the cluster's own vector joins that
    /// person's profile. This and the microphone track are the only two things
    /// that ever write one.
    @discardableResult
    public func applySpeakerName(
        _ name: String, to key: String, meetingID: String, identityID: IdentityID? = nil
    ) async throws -> IdentityID? {
        // The folder is held for the whole edit: an edit writes into it, and the
        // rename at the end of a trim must not move it out from under one.
        holdFolder(meetingID)
        defer { releaseFolder(meetingID) }
        try await requireNoTrimPending(meetingID)
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            throw StorageError.meetingNotFound(id: meetingID)
        }
        let settings = settingsProvider()
        // A cluster with no identity passed in may still have made or matched an
        // unnamed one on an earlier pass. Promoting that identity is what keeps
        // the person's history: creating a fresh one instead left two profiles
        // holding the same voice, and because their centroids are then
        // identical, every future meeting scored them equally and the margin
        // gate meant that person was never recognised again.
        // Only an unnamed voice. A cluster the automatic pass already named
        // carries that person's identifier, and typing a different name is the
        // user correcting it: reusing it would return the wrong person, enrol
        // this cluster's audio into their profile, and then rewrite the typed
        // name back to theirs.
        var existing = identityID
        if existing == nil {
            existing = try await anonymousOccurrenceIdentity(
                meetingID: meetingID, clusterID: key
            )
        }
        let resolved = try await identity(
            named: name, existing: existing,
            account: try await sensorAccount(store: found.store, metadata: found.metadata, key: key)
        )

        var speakers = try found.store.readSpeakerMap()
        speakers.assign(name, to: key, identityID: resolved)
        try found.store.writeSpeakerMap(speakers)
        try await rerenderMarkdown(store: found.store, metadata: found.metadata)

        // The microphone track has no diarization cluster, because its speaker is
        // true by construction. Saying it is somebody else withdraws that
        // construction for this meeting, and the vector it produced claims to be
        // the local user's own voice: the one profile no person ever reviews.
        if key == SpeakerLabel.localUser, resolved != settings.processing.localUserIdentityID {
            try await retractMicrophoneTrack(meetingID: meetingID)
        }
        // The row that says the microphone track was heard names whoever the
        // map now names, or the meeting still counts towards the person the
        // user has just said was not speaking.
        // Read without throwing: a transcript that cannot be decoded is a row
        // this cannot update, not a rename to undo. The name has already been
        // written to the speaker map by this point.
        if key == SpeakerLabel.localUser, let transcript = try? found.store.readCanonicalTranscript() {
            await recordLocalUserOccurrence(
                meetingID: meetingID, transcript: transcript, speakers: speakers
            )
        }
        if let resolved {
            try await confirmCluster(
                meetingID: meetingID, clusterID: key, identityID: resolved, settings: settings
            )
            // A person just said who this platform account belongs to. Where
            // the platform's identifier outlives the meeting, that binding is
            // the strongest re-identification there is: every later meeting
            // names this account's speech from it before any audio is scored.
            // Only a human statement writes one; an automatic voice match at
            // any confidence never does.
            if let participantID = SpeakerLabel.sensorParticipantID(from: key),
                let source = found.store.readRawSensors()?.source,
                let provider = SensorAttribution.handleProvider(source: source),
                let service = backends.speakers
            {
                try await service.speakerStore.setHandle(
                    IdentityHandle(provider: provider, handle: participantID),
                    to: resolved, now: clock.now
                )
            }
            try await refreshCachedNames(for: resolved)
        } else {
            // Leave unknown. Clearing the name used to leave the vector behind,
            // so the person it had been given to kept somebody else's voice, and
            // because their profile then matched this very cluster at close to
            // 1.0, the next resolution pass wrote the cleared name straight back
            // at High confidence.
            try await retractCluster(meetingID: meetingID, clusterID: key)
            // The handle binding is the same shape of leftover: naming this
            // speaker bound their platform account, so clearing the name has to
            // withdraw the binding too, or the next meeting with this account,
            // and a re-analysis of this one, writes the cleared name back.
            if let participantID = SpeakerLabel.sensorParticipantID(from: key),
                let source = found.store.readRawSensors()?.source,
                let provider = SensorAttribution.handleProvider(source: source),
                let service = backends.speakers
            {
                try await service.speakerStore.removeHandle(
                    IdentityHandle(provider: provider, handle: participantID)
                )
            }
        }
        return resolved
    }

    /// Takes back everything the microphone track taught, for one meeting.
    ///
    /// The whole track, because that is the unit the deterministic enrolment
    /// covers: it is stored on the claim that this track is the local user, and
    /// the user has just said it is not.
    private func retractMicrophoneTrack(meetingID: String) async throws {
        guard let service = backends.speakers else { return }
        let store = await service.speakerStore
        _ = try await store.retractTrack(meetingID: meetingID, track: .mic, now: clock.now)
    }

    /// Undoes a confirmation: the vector it produced, and the link it wrote.
    private func retractCluster(meetingID: String, clusterID: String) async throws {
        guard let service = backends.speakers else { return }
        let store = await service.speakerStore
        if let found = repository.findMeeting(id: meetingID, includingMerged: true),
            let audio = try await audioBehind(
                clusterID, store: found.store, metadata: found.metadata
            )
        {
            // Nobody is claiming the audio, so nothing is exempt: every vector
            // that stood on it loses it. Leaving it behind used to mean the
            // person the name was taken away from kept the voice, and because
            // their profile then matched this very cluster at close to 1.0, the
            // next resolution pass wrote the cleared name straight back at High
            // confidence.
            _ = try await store.retractEvidence(
                VoiceEvidenceRetraction(
                    meetingID: meetingID, track: audio.run.track, spans: audio.spans
                ),
                keepingClaimant: false, now: clock.now
            )
        }
        try await store.clearOccurrenceIdentity(meetingID: meetingID, clusterID: clusterID)
    }

    /// Applies a match found by re-scoring an unnamed voice: it becomes that
    /// identity, everywhere it was heard.
    ///
    /// Two steps, in this order. The merge is the identity decision and it is
    /// made against the identifier the caller names, rather than left to the
    /// name lookup inside `applySpeakerName`, which goes by display name and can
    /// only guess between two people called the same thing.
    ///
    /// Naming each cluster afterwards is what puts the name in the transcript. A
    /// voice the first pass only seeded was never written into a speaker map at
    /// all: it lives in an occurrence row and nowhere else, so a merge on its
    /// own renames nothing a reader can see. This is the ordinary human
    /// confirmation path, so the audio also joins the profile the way typing the
    /// name onto the meeting does.
    public func applyRematch(
        voice: IdentityID, into match: IdentityID, named name: String
    ) async throws {
        guard let service = backends.speakers else { return }
        let store = await service.speakerStore
        // Before the merge, while the occurrences still name this voice rather
        // than resolving through a tombstone.
        let occurrences = try await store.occurrences(identityID: voice)
        try await store.merge(voice, into: match)
        for occurrence in occurrences {
            _ = try await applySpeakerName(
                name, to: occurrence.clusterID, meetingID: occurrence.meetingID,
                identityID: match
            )
        }
        // Meetings that reference this voice through an occurrence the loop
        // above could not name, and the participant block of every meeting the
        // person is in, which carries their organization and notes too.
        try await refreshCachedNames(for: match)
    }

    /// Changes the speaker on transcript lines, without touching the cluster
    /// they belong to.
    ///
    /// Writes one override per line. The cluster keeps its name, every other
    /// line assigned to it keeps its name, the raw diarization is untouched,
    /// and nothing is transcribed again. What a turn's header writes, and what
    /// a division writes once it knows which pieces changed hands.
    public func applyUtteranceSpeaker(
        _ name: String, utteranceIDs: [String], meetingID: String, identityID: IdentityID? = nil
    ) async throws {
        _ = try await correctUtterances(
            name, utteranceIDs: utteranceIDs, meetingID: meetingID, identityID: identityID
        )
    }

    /// Divides the transcript where a person put a boundary, and gives the
    /// stretch between the boundaries to one speaker.
    ///
    /// This is what a split and a pull-out both are. A split names everything
    /// from a word to the end of the turn, so its range ends where the turn
    /// does; a pull-out names a phrase inside a turn and the words on either
    /// side stay where they were. Nothing is transcribed again and the raw
    /// diarization is untouched: the boundaries go in `speakers.map.json`
    /// beside the corrections and the transcript is divided when it is read.
    ///
    /// The boundaries are written first and the names second. A failure between
    /// them leaves the line divided and both halves reading as the cluster,
    /// which is a state the panel can show and the user can finish. Writing the
    /// names first would leave a correction covering words that were never
    /// separated from the ones around them.
    /// - Parameter parts: one window per line the reader was pointing at, in
    ///   that line's own coordinates. Per line rather than one range over the
    ///   track, because a turn's lines are not in time order: chunks overlap by
    ///   eight seconds and a near-duplicate is only dropped above a similarity
    ///   bar, so a line printed second can begin before the line printed first.
    ///   One range over both put a boundary in the wrong line, renamed a
    ///   stretch the reader had not selected, and left a selection dragged
    ///   backwards across a seam matching nothing at all.
    @discardableResult
    public func applySpeakerRange(
        _ name: String, meetingID: String, track: CaptureTrack, parts: [SpeakerRangePart],
        identityID: IdentityID? = nil
    ) async throws -> IdentityID? {
        // The folder is held for the whole edit: an edit writes into it, and the
        // rename at the end of a trim must not move it out from under one.
        holdFolder(meetingID)
        defer { releaseFolder(meetingID) }
        try await requireNoTrimPending(meetingID)
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            throw StorageError.meetingNotFound(id: meetingID)
        }
        let first = parts.first?.utteranceID ?? ""
        guard let before = try found.store.readCanonicalTranscript() else {
            throw ProcessingError.utteranceNotFound(id: first)
        }
        var windows: [(line: Utterance, part: SpeakerRangePart)] = []
        for part in parts {
            guard
                let line = before.utterances.first(where: {
                    $0.id == part.utteranceID && $0.track == track
                })
            else { continue }
            windows.append((line, part))
        }
        guard !windows.isEmpty else { throw ProcessingError.utteranceNotFound(id: first) }
        try divide(store: found.store, windows: windows)

        guard let after = try found.store.readCanonicalTranscript() else {
            throw ProcessingError.utteranceNotFound(id: first)
        }
        // A piece of a line the reader named, by the middle of what is spoken
        // in it: a boundary landing a hair inside the neighbouring piece cannot
        // hand that piece over. Each piece is judged against the window of the
        // line it came from, so two lines sharing a second cannot claim each
        // other's words.
        //
        // Measured across its words rather than its span. A line begins before
        // its first word and ends after its last, and the outermost piece keeps
        // those outer edges so no audio ends up belonging to nobody. The window
        // comes from the words the reader pointed at, so comparing it against
        // the padded span made pulling out the first or last phrase of a turn
        // match no piece at all: the boundary was written and the name was not.
        var selected: [String] = []
        for (line, part) in windows {
            for piece in after.utterances
            where piece.chunkID == line.chunkID
                && piece.track == track && piece.start >= line.start && piece.end <= line.end
            {
                let spokenStart = piece.words?.first?.start ?? piece.start
                let spokenEnd = piece.words?.last?.end ?? piece.end
                let middle = (spokenStart + spokenEnd) / 2
                guard middle >= part.startSeconds, middle <= part.endSeconds else { continue }
                if !selected.contains(piece.id) { selected.append(piece.id) }
            }
        }
        guard !selected.isEmpty else { throw ProcessingError.utteranceNotFound(id: first) }
        return try await correctUtterances(
            name, utteranceIDs: selected, meetingID: meetingID, identityID: identityID
        )
    }

    /// Records boundaries and carries any correction on a divided line onto its
    /// pieces.
    ///
    /// Both pieces of a corrected line sit inside the correction's span, so a
    /// later correction on one of them would take the wide override off both.
    /// Dividing the correction with the line keeps the piece nobody touched
    /// reading as the person it was corrected to.
    ///
    /// Divided rather than re-anchored: a correction keeps the seconds it was
    /// made on, clipped to the piece it now belongs to. Re-anchoring it to the
    /// whole piece would widen it, and a correction's width is what says how
    /// much of a line a person actually vouched for. A name set on a
    /// three-second interjection displays across the turn it was merged into
    /// and confirms none of it; stretched to the piece, it would confirm all of
    /// it and put the other speaker's audio in that person's voice profile.
    private func divide(
        store: MeetingStore, windows: [(line: Utterance, part: SpeakerRangePart)]
    ) throws {
        var speakers = try store.readSpeakerMap()
        var changed = false
        for window in windows {
            // This line's own pieces, so a second boundary is placed against
            // what the first one left rather than against the line it replaced.
            var pieces = [window.line]
            for moment in [window.part.startSeconds, window.part.endSeconds] {
                guard let piece = pieces.first(where: { moment > $0.start && moment < $0.end }),
                    let boundary = LineDivision.boundary(in: piece, near: moment)
                else { continue }
                let cut = LineCut(
                    track: piece.track, atSeconds: boundary, chunkID: piece.chunkID,
                    createdAt: clock.now
                )
                let count = speakers.lineCuts.count
                speakers.cut(cut)
                guard speakers.lineCuts.count != count else { continue }
                changed = true
                let divided = LineDivision.divide(piece, at: [cut])
                if divided.count > 1, let override = speakers.override(for: piece) {
                    speakers.utteranceOverrides.removeAll { $0 == override }
                    let start = override.startSeconds ?? piece.start
                    let end = override.endSeconds ?? piece.end
                    for part in divided {
                        let clippedStart = max(start, part.start)
                        let clippedEnd = min(end, part.end)
                        guard clippedEnd > clippedStart else { continue }
                        speakers.utteranceOverrides.append(
                            UtteranceOverride(
                                track: part.track,
                                anchorSeconds: (clippedStart + clippedEnd) / 2,
                                startSeconds: clippedStart,
                                endSeconds: clippedEnd,
                                assignment: override.assignment,
                                createdAt: override.createdAt,
                                utteranceID: part.id,
                                chunkID: part.chunkID
                            ))
                    }
                }
                if let at = pieces.firstIndex(where: { $0.id == piece.id }) {
                    pieces.replaceSubrange(at...at, with: divided)
                }
            }
        }
        guard changed else { return }
        try store.writeSpeakerMap(speakers)
    }

    /// Moves a set of lines to one speaker, all of them or none.
    ///
    /// The selection is one decision, so it is resolved, applied in memory and
    /// written once. Applying line by line meant a failure part way through left
    /// the map half rewritten with no error shown: seventeen of thirty lines
    /// renamed, the person who lost them still holding a vector built from their
    /// audio, and nothing left to say a rebuild was owed.
    @discardableResult
    private func correctUtterances(
        _ name: String, utteranceIDs: [String], meetingID: String, identityID: IdentityID?
    ) async throws -> IdentityID? {
        // The folder is held for the whole edit: an edit writes into it, and the
        // rename at the end of a trim must not move it out from under one.
        holdFolder(meetingID)
        defer { releaseFolder(meetingID) }
        try await requireNoTrimPending(meetingID)
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            throw StorageError.meetingNotFound(id: meetingID)
        }
        guard let transcript = try found.store.readCanonicalTranscript() else {
            throw ProcessingError.utteranceNotFound(id: utteranceIDs.first ?? "")
        }
        // Every line is looked up before anything is written. The transcript
        // moves under a correction when a re-analysis lands between the click and
        // this call, and saying so is the point: returning nil silently left the
        // user watching a name appear and then vanish.
        var lines: [Utterance] = []
        for id in utteranceIDs {
            guard let utterance = transcript.utterances.first(where: { $0.id == id }) else {
                throw ProcessingError.utteranceNotFound(id: id)
            }
            lines.append(utterance)
        }
        guard !lines.isEmpty else { return nil }

        let settings = settingsProvider()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Resolved before the map is read, and once for the whole selection. This
        // actor is re-entrant at that suspension, so a map read before it is a
        // snapshot another correction can write over: two lines named in quick
        // succession both read an empty map, and the second write dropped the
        // first line's name. It also reverted the cluster names recognition wrote
        // while the user was typing.
        let resolved =
            trimmed.isEmpty
            ? nil
            : try await identity(named: trimmed, existing: identityID)

        var speakers = try found.store.readSpeakerMap()
        // The audio that actually changes hands, and who it changes hands to.
        //
        // A line already reading as the person being named moves nothing, and
        // the menu offers this on every line: treating those as moves cost the
        // cluster's owner a voice profile for a click that changed nothing on
        // screen. Grouped by the new owner rather than by the correction,
        // because clearing a line hands it back to whoever the cluster says, and
        // claiming it for nobody took those seconds off that person too.
        var moved: [Claim: [AudioSpan]] = [:]
        // Read before any of them is written. Two selected lines can overlap,
        // and writing the first changes what the second reads as: the second
        // would then look like it was already the person being named, and the
        // audio moving away from its previous owner would go unrecorded.
        let owners = lines.map { utterance -> SpeakerAssignment? in
            let override = speakers.override(for: utterance)?.assignment
            return (override?.origin == .human ? override : nil)
                ?? speakers.entries[utterance.speakerKey]
        }
        for (utterance, before) in zip(lines, owners) {
            let after: IdentityID?
            if trimmed.isEmpty {
                speakers.clearOverride(for: utterance)
                // Clearing hands the line back to whatever the cluster says.
                after = speakers.entries[utterance.speakerKey]?.identityID
            } else {
                speakers.overrideUtterance(
                    utterance,
                    with: SpeakerAssignment(
                        displayName: trimmed, origin: .human, identityID: resolved,
                        provenance: .human()
                    ),
                    at: clock.now
                )
                after = resolved
            }
            guard before?.identityID != after else { continue }
            moved[Claim(track: utterance.track, owner: after), default: []]
                .append(AudioSpan(start: utterance.start, end: utterance.end))
        }
        try found.store.writeSpeakerMap(speakers)
        try await rerenderMarkdown(store: found.store, metadata: found.metadata)

        try await settleVoiceMemory(
            found: found, moved: moved, claimant: resolved, speakers: speakers, settings: settings
        )
        return resolved
    }

    /// One track's audio and whoever it now belongs to.
    private struct Claim: Hashable {
        var track: CaptureTrack
        /// Nil only when the line ends up belonging to a cluster nobody has
        /// named, in which case no vector may keep it.
        var owner: IdentityID?

        var sortKey: String { "\(track.rawValue)/\(owner?.rawValue ?? -1)" }
    }

    /// Brings voice memory back in line with a correction that has landed.
    ///
    /// Whoever held a vector built on the audio that just changed hands is found
    /// by asking which stored vectors cover those spans, rather than by reasoning
    /// about who used to own which cluster. That is the whole reason spans are
    /// recorded: the question has one answer, and it does not change when a
    /// re-analysis renumbers the clustering underneath it.
    private func settleVoiceMemory(
        found: (metadata: MeetingMetadata, store: MeetingStore),
        moved: [Claim: [AudioSpan]],
        claimant: IdentityID?, speakers: SpeakerMap, settings: AppSettings
    ) async throws {
        guard !moved.isEmpty, let service = backends.speakers else { return }
        let store = await service.speakerStore
        var displaced: [IdentityID] = []
        for (claim, spans) in moved.sorted(by: { $0.key.sortKey < $1.key.sortKey }) {
            let track = claim.track
            // Ungated by the learning setting, like the cluster path. The user
            // has said this audio is not theirs, and refusing to remove it
            // because learning is switched off leaves them auto-named from
            // somebody else's voice forever. The rebuild below carries the gate,
            // so with the setting off the vector goes and nothing replaces it,
            // which is what the setting asks for.
            for stale in try await store.retractEvidence(
                VoiceEvidenceRetraction(
                    meetingID: found.metadata.id, track: track, spans: spans,
                    claimedBy: claim.owner
                ),
                keepingClaimant: true, now: clock.now
            ) where !displaced.contains(stale) {
                displaced.append(stale)
            }
        }
        // Each of them derives a replacement from the lines that are still
        // theirs. If too little of their speech remains they correctly end with
        // none.
        for identity in displaced where identity != claimant {
            try await accumulateConfirmedSpeech(
                store: found.store, metadata: found.metadata, speakers: speakers,
                identityID: identity, settings: settings
            )
        }
        guard let claimant else { return }
        try await accumulateConfirmedSpeech(
            store: found.store, metadata: found.metadata, speakers: speakers,
            identityID: claimant, settings: settings
        )
        try await refreshCachedNames(for: claimant)
    }

    /// Writes the title, description, summary and notes a finished meeting
    /// never got.
    ///
    /// For a meeting processed before a key was stored, where the enriching
    /// stage skipped every part of itself and completed. One request fills all
    /// four fields, so this is the same call the pipeline makes rather than a
    /// second kind of enrichment, and the folder is held for it exactly as the
    /// stage would.
    public func generateEnrichment(meetingID: String) async throws {
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            throw StorageError.meetingNotFound(id: meetingID)
        }
        holdFolder(meetingID)
        defer { releaseFolder(meetingID) }
        // Holding the folder tells the runtime a job will notice a move, so the
        // runtime skips its own cleanup and this has to do it. Without this a
        // meeting trashed mid-request came back, because every write here
        // recreates the folder it writes into.
        defer { _ = discardIfGone(meetingID, store: found.store) }
        await waitForSlot()
        defer { jobLock.release() }
        // A trim that held the slot has changed this meeting's audio and its
        // times, and is not finished with them yet.
        guard !hasUnfinishedTrim(meetingID) else { throw TrimError.inProgress }

        // Re-read after the wait, as every re-run does: the pre-wait snapshot
        // predates whatever job held the slot.
        let store = found.store
        var metadata = (try? store.readMetadata()) ?? found.metadata
        if discardIfGone(meetingID, store: store) { return }
        let settings = settingsProvider()
        // The control says nothing already here is replaced, and a generated
        // title is the one field enrichment overwrites rather than fills.
        // Where the slot is empty this run fills it, which is the point.
        let existingTitle = metadata.titles.ai?.trimmingCharacters(in: .whitespacesAndNewlines)
        let debts = summaryDebtGeneration[meetingID, default: 0]
        let wrote = try await runEnrichment(store: store, metadata: &metadata, settings: settings) == .wrote
        if let existingTitle, !existingTitle.isEmpty { metadata.titles.ai = existingTitle }
        // The notice is why the user pressed the button. Leaving it up after
        // the button worked says the key is still missing on a meeting that
        // just used it.
        await recordMissingKey(&metadata, settings: settings)
        // The document carries the title and the participant block, so it is
        // rewritten from what enrichment just wrote rather than left stale.
        // Not `finish`: that also hunts for a calendar event and appends its
        // attendees, which would rename a months-old meeting and add people to
        // it. Neither is a summary, and neither is what the button offered.
        // Saved first and read back: a split meeting's combined document reads
        // its title from disk, and a rename made during the request is there.
        try persist(metadata, to: store)
        if let saved = try? store.readMetadata() { metadata.titles = saved.titles }
        try await writeTranscriptMarkdown(store: store, metadata: metadata)
        // A summary written from every recording is what a rewrite owed.
        // Unless a newer debt is pending, as in `rewriteSummary`.
        // A debt taken off the list by a payer waiting for the slot is still a
        // debt, so the count is compared as well as the list.
        if wrote, !summaryRewritesOwed.contains(meetingID),
            summaryDebtGeneration[meetingID, default: 0] == debts
        {
            _ = try? store.updateMetadata {
                $0.summaryNeedsRewrite = nil
                $0.summaryRewriteGivenUp = nil
                $0.summaryCoversParts = true
            }
        }
        report(metadata, chunks: nil)
        // Before the rename, not only in the defer below. The writes above
        // recreate the folder, so a meeting trashed during the request has a
        // metadata.json again by now and settles happily under a new name,
        // which moves it out from under the deferred check and leaves a ghost
        // nothing will ever clean up.
        if discardIfGone(meetingID, store: store) { return }
        // A newly filled title can be the one the folder is named for.
        if !heldByOthers(meetingID, besidesSelf: true) {
            repository.settleFolderName(for: metadata)
        }
    }

    /// Asks the model to name the speakers this meeting never named.
    ///
    /// The same stage the pipeline runs last, on its own. It reads the speaker
    /// map as it stands now, so anyone named by hand since is left out of the
    /// question and a name already accepted is never asked about again.
    public func suggestSpeakers(meetingID: String) async throws {
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            throw StorageError.meetingNotFound(id: meetingID)
        }
        holdFolder(meetingID)
        defer { releaseFolder(meetingID) }
        // As above: holding the folder makes this job responsible for noticing
        // a move that lands while the request is in flight.
        defer { _ = discardIfGone(meetingID, store: found.store) }
        await waitForSlot()
        defer { jobLock.release() }
        guard !hasUnfinishedTrim(meetingID) else { throw TrimError.inProgress }

        let store = found.store
        var metadata = (try? store.readMetadata()) ?? found.metadata
        if discardIfGone(meetingID, store: store) { return }
        let settings = settingsProvider()
        try await suggestSpeakerNames(store: store, metadata: metadata, settings: settings)
        // Nothing here writes metadata, but the key may have appeared since the
        // meeting was processed and the notice has to stop saying it has not.
        await recordMissingKey(&metadata, settings: settings)
        try persist(metadata, to: store)
        report(metadata, chunks: nil)
    }

    /// Re-clusters a meeting, optionally at a speaker count the user chose.
    ///
    /// Words are not touched: this re-runs clustering only. Where the prepared
    /// state from the first pass is still in memory it costs about a second on a
    /// 60-minute meeting instead of about fifteen. The previous result stays on
    /// disk, marked inactive, so the change can be undone.
    public func reanalyzeSpeakers(meetingID: String, speakerCount: Int?) async throws {
        guard !hasUnfinishedTrim(meetingID) else { throw TrimError.inProgress }
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            throw StorageError.meetingNotFound(id: meetingID)
        }
        guard let reanalyze = backends.reanalyzeDiarization else { return }
        holdFolder(meetingID)
        defer { releaseFolder(meetingID) }
        // This diarizes for minutes and writes the result into the folder, so a
        // meeting trashed while it runs would come back holding it. Registered
        // after the release above, so it runs before the hold goes and takes
        // the mark with it.
        defer { _ = discardIfGone(meetingID, store: found.store) }
        await waitForSlot()
        defer { jobLock.release() }
        guard !hasUnfinishedTrim(meetingID) else { throw TrimError.inProgress }
        defer { scratch.discard(meetingID: meetingID) }

        // Re-read after the wait: the pre-wait snapshot predates whatever job
        // held the slot, and compaction in particular flips audioArchive and
        // deletes the segment files a stale location would name.
        let store = found.store
        let metadata = (try? store.readMetadata()) ?? found.metadata
        let settings = settingsProvider()
        let track = diarizedTrack(metadata, evidence: store.readSpeechEvidence())
        let timeline = try store.readTimeline()
        let location = store.trackAudioLocation(track: track, metadata: metadata, timeline: timeline)
        guard !location.isEmpty else { return }

        // The diarizer alone: re-analysis re-clusters, it never re-transcribes,
        // so pulling the configured transcription engine and its aligner would
        // download gigabytes this button will not use.
        if let prepare = backends.prepareDiarizer {
            report(metadata, chunks: nil, detail: Progress.preparingModels)
            try await prepare()
        } else {
            try await prepareLocalModels(metadata: metadata)
        }
        guard
            let audio = try scratch.trackAudio(
                meetingID: metadata.id, track: track, segments: location.segments,
                segmentsDirectory: location.directory
            )
        else { return }

        let output = try await reanalyze(metadata.id, audio, speakerCount)
        var diarization = try store.readRawDiarization()
        let previous =
            diarization.activeRun(track: track)
            ?? (try? store.readCanonicalTranscript()).map {
                DiarizationRun.fromLines($0.utterances, track: track)
            }
        let leadIn = timeline.leadIn(track: track)
        let run = DiarizationRun(
            id: diarization.nextRunID(track: track),
            track: track,
            // What actually ran: the local diarizer chooses between two models.
            backend: output.configuration["backend"] ?? LocalSpeechStack.diarizerBackendIdentifier,
            producedAt: clock.now,
            timelineOffset: leadIn,
            configuration: output.configuration,
            clusters: output.clusters,
            intervals: output.intervals.map {
                DiarizationInterval(
                    start: $0.start + leadIn, end: $0.end + leadIn,
                    clusterID: $0.clusterID, quality: $0.quality
                )
            }
        )
        diarization.setActive(run)
        try store.writeRawDiarization(diarization)

        // Re-clustering renumbers, so every name keyed to the old clusters is
        // now keyed to nothing. Sensor keys survive by construction, and the
        // client's account of the call is still on disk and still true, so the
        // cluster-level fallback names are applied again here. Without this,
        // re-analysing a meeting silently threw away its names.
        var reNamed = try store.readSpeakerMap()
        // Ahead of the automatic stages, which may not overwrite a person's
        // name, and ahead of recognition, which can only bring back a name
        // whose voice profile matches.
        if let previous { reNamed.carryHumanNames(from: previous, to: run) }
        await applySensorNames(
            store: store, metadata: metadata, diarization: diarization, into: &reNamed
        )
        await applySensorHandles(store: store, metadata: metadata, into: &reNamed)
        await linkPlatformNames(into: &reNamed)
        try store.writeSpeakerMap(reNamed)

        // Deliberately not deleting this meeting's confirmed enrolments here.
        // The clusters they came from no longer exist under these identifiers,
        // so a wrong name confirmed before a re-analysis cannot be retracted
        // through the panel any more, which is a real gap. Deleting them was
        // worse: it read no settings, so it destroyed human-verified material
        // for a user who had switched learning from corrections off and could
        // not re-confirm it, and it matched on source type alone, so it took the
        // promoted seed that is a named person's only vector and left them with
        // an empty profile that the next pass re-seeded as a stranger.
        //
        // Retracting a cluster's enrolment is exposed where the confirmation was
        // made instead: naming the cluster again, or leaving it unknown.

        try await recordOccurrences(
            meetingID: metadata.id, run: run, chunkEmbeddings: output.chunkEmbeddings
        )

        // The new clusters carry the new run's identifiers, so a name follows
        // only where `carryHumanNames` matched the speech above. Line-level
        // corrections always do: they are anchored to a moment rather than to
        // a cluster.
        var metadataCopy = metadata
        let raw = try store.readRawTranscriptForAssembly()
        let transcript = makeAssembler().assemble(
            raw: raw, diarization: diarization,
            speech: store.readSpeechEvidence(),
            sensors: await sensorRecord(store: store, metadata: metadata),
            micTrackIsLocalUser: micHoldsLocalUserAlone(
                metadata, evidence: store.readSpeechEvidence()
            ),
            generatedAt: clock.now
        )
        try store.writeCanonicalTranscript(transcript)
        try await recognizeVoices(store: store, metadata: &metadataCopy, settings: settings)
        if micHoldsLocalUserAlone(metadata, evidence: store.readSpeechEvidence()) {
            await checkMicrophoneVoices(store: store, metadata: metadataCopy, settings: settings)
        }
        // After recognition, which may name a person on a current key and so
        // show that an old entry for them is the same person renumbered.
        dropNamesOfVanishedClusters(store: store)
        try await rerenderMarkdown(store: store, metadata: metadataCopy)

        // A rename made while this ran was refused, correctly, because the paths
        // above were in flight. Without this it would wait for the next launch.
        if !heldByOthers(meetingID, besidesSelf: true) {
            repository.settleFolderName(for: metadataCopy)
        }
    }

    /// Re-runs identity resolution alone, after the expected-participant list
    /// changed. Cheap: no audio is read and nothing is transcribed.
    public func refreshSpeakerIdentities(meetingID: String) async throws {
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true) else {
            throw StorageError.meetingNotFound(id: meetingID)
        }
        // Where a cloud diarizer left no vectors this reads a whole track and
        // runs the embedding model, which is a processing stage in everything
        // but name and waits for the same things.
        await waitForSlot()
        defer { jobLock.release() }
        guard !hasUnfinishedTrim(meetingID) else { throw TrimError.inProgress }
        defer { scratch.discard(meetingID: meetingID) }
        // Re-read after the wait; see reanalyzeSpeakers.
        var metadata = (try? found.store.readMetadata()) ?? found.metadata
        try await recognizeVoices(
            store: found.store, metadata: &metadata, settings: settingsProvider()
        )
        try await rerenderMarkdown(store: found.store, metadata: metadata)
    }

    // MARK: - identity plumbing

    /// The identity a typed name refers to, creating one if it is new.
    /// The unnamed identity a cluster is already linked to.
    ///
    /// Naming that cluster promotes this identity rather than creating a second
    /// one holding the same voice. Nil when the cluster has no identity or when
    /// it has a named one, which is a different situation: a correction.
    private func anonymousOccurrenceIdentity(
        meetingID: String, clusterID: String
    ) async throws -> IdentityID? {
        guard let service = backends.speakers else { return nil }
        let store = await service.speakerStore
        let occurrences = try await store.occurrences(meetingID: meetingID)
        guard let found = occurrences.first(where: { $0.clusterID == clusterID }),
            let identityID = found.resolvedIdentityID,
            let identity = try await store.current(identityID),
            identity.kind == .anonymous
        else { return nil }
        return identity.id
    }

    /// The person a typed name refers to, creating one only where nobody
    /// already answers to it.
    ///
    /// - Parameter account: the platform account this cluster belongs to, where
    ///   the meeting client named one. Consulted before the name is, because an
    ///   account already bound to somebody names that person whatever string is
    ///   being typed over them.
    ///
    ///   Without it the lookup is display-name equality and nothing else, and
    ///   that is how a second record for one human gets made: on 1 September
    ///   2026 a cluster reading Slack's roster string "Bryn Callister" was named
    ///   with that string, the search for a person of that name missed "Bryn
    ///   C", and identity 24 was created beside identity 2, which holds the
    ///   voice profile and the Slack handle for the same man.
    /// The platform account behind one speaker key, where the platform's
    /// identifier outlives the meeting.
    ///
    /// Nil for Meet, whose `spaces/{space}/devices/{n}` names a join rather than
    /// a person, so binding it would only mislead a later meeting.
    private func sensorAccount(
        store: MeetingStore, metadata: MeetingMetadata, key: String
    ) async throws -> IdentityHandle? {
        guard let sensors = await sensorRecord(store: store, metadata: metadata),
            let provider = SensorAttribution.handleProvider(source: sensors.source)
        else { return nil }
        var participantID = SpeakerLabel.sensorParticipantID(from: key)
        if participantID == nil {
            participantID = (try? store.readSpeakerMap())?.entries[key]?.participantID
        }
        guard let participantID else { return nil }
        return IdentityHandle(provider: provider, handle: participantID)
    }

    private func identity(
        named name: String, existing: IdentityID?, account: IdentityHandle? = nil
    ) async throws -> IdentityID? {
        guard let service = backends.speakers else { return existing }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let store = await service.speakerStore
        // Before the voice match, because the account is a statement about who
        // this is where a voice match is a guess about it. After the name,
        // because the person typing it is correcting something, and a correction
        // is the one thing nothing else may overrule.
        //
        // The bound account only answers where the typed name does not name
        // somebody else. A diarizer that runs two people together, or a sensor
        // turn that sticks, gives a cluster somebody else's account; taking the
        // account regardless returned the wrong person, enrolled this cluster's
        // audio into their profile, and made the typed name an alias of them
        // for good. `.human` outranks everything and is never overwritten.
        if let account,
            try await person(named: trimmed) == nil,
            let bound = await store.identity(handle: account.handle, provider: account.provider),
            bound.resolvedName.isEmpty
                || bound.resolvedName.caseInsensitiveCompare(trimmed) == .orderedSame
                || bound.aliases.contains(where: {
                    $0.caseInsensitiveCompare(trimmed) == .orderedSame
                })
        {
            return bound.id
        }
        if let existing {
            // Naming a recurring voice promotes it in place. Every historical
            // occurrence already points at this identifier, so nothing else
            // moves.
            if let identity = try await store.current(existing), identity.kind == .anonymous {
                // Someone by that name already exists, so this voice is theirs.
                // Promoting instead would leave two people with one name and
                // near-identical centroids, which splits every future margin
                // and means neither is ever recognised again.
                if let match = try await person(named: trimmed) {
                    try await store.merge(identity.id, into: match)
                    return match
                }
                return try await store.promoteToPerson(identity.id, name: trimmed, now: clock.now)?.id
                    ?? identity.id
            }
            // Resolved, because a caller can hold an identifier that has since
            // been merged away and everything downstream would write to a row
            // no read reaches.
            return try await store.current(existing)?.id ?? existing
        }
        if let match = try await person(named: trimmed) { return match }
        return try await store.createPerson(name: trimmed, now: clock.now).id
    }

    /// The person already answering to a name, by what they are called or by
    /// anything they have been called before.
    ///
    /// Aliases are read here because they are written when an account resolves
    /// to somebody under a different name. Without this the string typed on one
    /// meeting finds nobody on the next one, and a second record for the same
    /// human is made instead.
    private func person(named name: String) async throws -> IdentityID? {
        guard let service = backends.speakers else { return nil }
        let store = await service.speakerStore
        let people = try await store.identities(kind: .person)
        if let exact = people.first(where: { PersonName.isSame($0.resolvedName, name) }) {
            return exact.id
        }
        return people.first { $0.aliases.contains { PersonName.isSame($0, name) } }?.id
    }

    private func confirmCluster(
        meetingID: String, clusterID: String, identityID: IdentityID, settings: AppSettings
    ) async throws {
        guard let service = backends.speakers else { return }
        let store = await service.speakerStore
        let occurrences = try await store.occurrences(meetingID: meetingID)
        guard let occurrence = occurrences.first(where: { $0.clusterID == clusterID }) else { return }
        guard
            let vector = try await store.occurrenceEmbedding(
                meetingID: meetingID, clusterID: clusterID
            )
        else { return }
        // Without the audio the cluster covers there is nothing to record and
        // nothing to retract later, so the confirmation writes the name and
        // learns no voice from it.
        guard let found = repository.findMeeting(id: meetingID, includingMerged: true),
            let audio = try await audioBehind(
                clusterID, store: found.store, metadata: found.metadata
            ), !audio.spans.isEmpty
        else { return }
        // Minus the lines inside it a person has already given to somebody else.
        // A line-level correction outranks the cluster's name on screen, so
        // claiming the whole cluster's audio took the corrected lines' voice
        // away from the person still shown as speaking them: the transcript said
        // one thing and voice memory the other.
        let claimed = AudioSpan.subtracting(
            correctedElsewhere(in: found.store, track: occurrence.track, besides: identityID),
            from: audio.spans
        )
        guard !claimed.isEmpty else { return }
        _ = try await service.confirmCluster(
            meetingID: meetingID,
            cluster: SpeakerClusterInput(
                clusterID: clusterID, track: occurrence.track,
                speechSeconds: min(occurrence.speechSeconds, AudioSpan.totalDuration(claimed)),
                centroid: vector,
                spans: claimed, analysisID: audio.run.id
            ),
            identityID: identityID,
            settings: settings.processing.speakers,
            now: clock.now
        )
    }

    /// Turns confirmed transcript lines into enrolment material.
    ///
    /// One line is identity truth and almost never enough audio: below ten
    /// seconds the 1st percentile of genuine scores is 0.28. Confirmed speech
    /// accumulates and is embedded in one piece once it clears 45 seconds, from
    /// the audio itself rather than from anything stored per line.
    private func accumulateConfirmedSpeech(
        store: MeetingStore, metadata: MeetingMetadata, speakers: SpeakerMap,
        identityID: IdentityID, settings: AppSettings
    ) async throws {
        guard settings.processing.speakers.learnFromCorrections,
            let service = backends.speakers,
            let extractor = backends.embeddings,
            let transcript = try store.readCanonicalTranscript()
        else { return }

        // One meeting contributes one enrolment. Without this, correcting more
        // lines later re-embeds the whole growing set again and stacks several
        // near-identical vectors from one session into a profile that is meant
        // to be diverse.
        let speakerStore = await service.speakerStore
        guard
            try await !speakerStore.hasEnrolment(
                identityID: identityID, meetingID: metadata.id,
                source: .humanConfirmedUtterances, model: extractor.model
            )
        else { return }

        // The lines this person was confirmed on, minus any that another line
        // overlaps: the assembler folds words spoken over a speaker into the
        // surrounding turn, and a vector must never mix two voices.
        var confirmed: [Utterance] = []
        for utterance in transcript.utterances {
            guard let assignment = speakers.assignment(for: utterance),
                assignment.origin == .human, assignment.identityID == identityID
            else { continue }
            // A line-level correction only counts as this person's speech when
            // it covers most of the line. After a re-analysis merges a short
            // corrected interjection into a long turn, the correction rightly
            // keeps its name on the merged line, but the rest of that turn is
            // somebody else's voice and must not reach a profile.
            if speakers.hasOverride(for: utterance), !speakers.confirms(utterance) { continue }
            let overlapped = transcript.utterances.contains {
                $0.id != utterance.id && $0.track == utterance.track
                    && $0.start < utterance.end && utterance.start < $0.end
            }
            if overlapped { continue }
            confirmed.append(utterance)
        }
        guard !confirmed.isEmpty else { return }

        // Grouped by track, and the enrolment is built from one track only. A
        // remote meeting's microphone track holds a different person, so summing
        // both and then embedding whichever came first would enrol the wrong
        // voice under this name.
        var byTrack: [CaptureTrack: [Utterance]] = [:]
        for utterance in confirmed { byTrack[utterance.track, default: []].append(utterance) }
        let best = byTrack.max { left, right in
            left.value.reduce(0) { $0 + ($1.end - $1.start) }
                < right.value.reduce(0) { $0 + ($1.end - $1.start) }
        }
        guard let (track, lines) = best.map({ ($0.key, $0.value) }) else { return }
        let seconds = lines.reduce(0) { $0 + max(0, $1.end - $1.start) }
        let policy = await service.resolutionPolicy
        guard seconds >= policy.enrolmentSpeechSeconds else { return }

        // Reading a whole meeting off disk and running the embedding model is
        // the same class of work a processing stage does, so it waits for the
        // same things.
        await waitForSlot()
        defer { jobLock.release() }
        guard !store.trimIsChangingFiles else { return }
        defer { scratch.discard(meetingID: metadata.id) }

        // Resolved after the wait, from a fresh read: the job this call queued
        // behind can be compaction, which moves the audio into the archive and
        // deletes the segments a pre-wait location would still point at.
        let currentMetadata = (try? store.readMetadata()) ?? metadata
        let timeline = try store.readTimeline()
        let location = store.trackAudioLocation(
            track: track, metadata: currentMetadata, timeline: timeline
        )
        guard !location.isEmpty else { return }

        guard await localModelsAvailable() else { return }
        guard
            let audio = try scratch.trackAudio(
                meetingID: metadata.id, track: track, segments: location.segments,
                segmentsDirectory: location.directory
            )
        else { return }

        let leadIn = timeline.leadIn(track: track)
        let intervals = lines.map {
            DiarizationInterval(
                start: max(0, $0.start - leadIn), end: max(0, $0.end - leadIn),
                clusterID: "confirmed"
            )
        }
        let vectors = try await extractor.embed(audio: audio, intervals: intervals)
        guard !vectors.isEmpty else { return }
        _ = try await service.confirmUtterances(
            meetingID: metadata.id, identityID: identityID, vectors: vectors,
            track: track,
            // The lines themselves, on the meeting timeline. The intervals above
            // are track-relative because that is what the extractor reads.
            spans: lines.map { AudioSpan(start: $0.start, end: $0.end) },
            settings: settings.processing.speakers, now: clock.now
        )
    }

    /// The audio a person has already assigned to somebody other than
    /// `identityID`, line by line.
    private func correctedElsewhere(
        in store: MeetingStore, track: CaptureTrack, besides identityID: IdentityID
    ) -> [AudioSpan] {
        guard let transcript = (try? store.readCanonicalTranscript()) ?? nil,
            let speakers = try? store.readSpeakerMap()
        else { return [] }
        return AudioSpan.union(
            transcript.utterances.compactMap { utterance in
                guard utterance.track == track,
                    let override = speakers.override(for: utterance)?.assignment,
                    override.origin == .human,
                    override.identityID != identityID
                else { return nil }
                return AudioSpan(start: utterance.start, end: utterance.end)
            }
        )
    }

    /// Rewrites the cached names in every meeting that refers to an identity.
    ///
    /// The name beside an identity in a meeting folder is a cache, so the folder
    /// stays readable on its own. Renaming, promoting or merging updates the
    /// store, and this brings the copies in line without touching a transcript's
    /// words or its raw diarization.
    /// Brings every meeting this person appears in back in line with the
    /// database: the cached name in the speaker map, and the rendered markdown.
    public func refreshCachedNames(for identityID: IdentityID) async throws {
        guard let service = backends.speakers else { return }
        let store = await service.speakerStore
        guard let identity = try await store.current(identityID) else { return }
        // Every identifier that reads as this person, because a meeting keeps
        // the link it was written with. Refreshing only the one passed in left
        // every meeting that saw a merged-away identity showing the old name
        // forever: meetingsReferencing already walks the family, so those
        // meetings were visited and then skipped for not matching.
        let family = try await store.family(of: identityID)
        for meetingID in try await store.meetingsReferencing(identityID) {
            // Including a folded continuation. It is a real recording holding
            // real lines, so a rename that skipped it left the second half of a
            // dropped call showing a name nobody uses any more.
            guard
                let found = repository.findMeeting(
                    id: meetingID, includingMerged: true
                )
            else { continue }
            // Left for later while a trim is working on the files.
            if found.store.trimIsChangingFiles { continue }
            var speakers = try found.store.readSpeakerMap()
            // Only the cached name is rewritten. The identity link stays as it
            // was written, because reads resolve through the merge tombstone
            // and rewriting it would make separating the merge unable to find
            // these entries again: the meeting would stay attributed to the
            // wrong person forever.
            var changed = false
            for member in family
            where speakers.refreshName(of: member, to: identity.resolvedName) {
                changed = true
            }
            // The map is written only when an entry was found to update; the
            // markdown is re-rendered either way, because the participant block
            // carries the organization and the notes as well as the name, and a
            // meeting can reference this person through an occurrence whose
            // speaker map no longer names them.
            if changed { try found.store.writeSpeakerMap(speakers) }
            try await rerenderMarkdown(store: found.store, metadata: found.metadata)
        }
    }

    /// Re-renders named meetings whatever they currently resolve to.
    ///
    /// For a person who has just been deleted: `meetingsReferencing` can no
    /// longer find them, so the caller collects the identifiers first and the
    /// render then drops their line from each participant block.
    public func rerenderMeetings(_ meetingIDs: [String]) async {
        for meetingID in meetingIDs {
            guard let found = repository.findMeeting(id: meetingID, includingMerged: true)
            else { continue }
            try? await rerenderMarkdown(store: found.store, metadata: found.metadata)
        }
    }

    /// Writes the combined transcript of every conversation made of several
    /// recordings. Run after a launch tidy moved parts into place.
    public func rerenderConversations() async {
        for summary in repository.listMeetings() where summary.recordingCount > 1 {
            do {
                try await writeConversationMarkdown(containing: summary.id)
            } catch {
                Log.processing.notice(
                    "conversation transcript not written: \(logSafeDescription(error), privacy: .public)"
                )
            }
        }
    }

    /// Waits until heavy work may start, and holds the slot on return.
    ///
    /// The two waits happen in the wrong order to check once: acquiring the
    /// slot can take the length of another meeting's transcription, and a
    /// recording that starts in that window makes the gate reading stale. The
    /// caller pairs this with a `defer { jobLock.release() }`.
    private func waitForSlot() async {
        while true {
            await gate.waitUntilAllowed()
            await jobLock.acquire()
            if !gate.isBlocked { return }
            jobLock.release()
        }
    }

    /// Categorises a stage failure.
    ///
    /// Anything unrecognised used to become `.transport`, whose message names
    /// OpenAI and whose retryable flag is true. A fully local user with no key
    /// was told Pipit could not reach a service they never configured, and a
    /// deterministic local failure was retried three times with backoff.
    public static func processingError(
        from error: any Error, afterPaidResponse: Bool = false
    ) -> ProcessingError {
        if let processing = error as? ProcessingError { return processing }
        if error is CancellationError { return .cancelled }
        if let local = error as? any LocalProcessingFailure {
            return .localProcessingFailed(
                reason: local.userMessage, retryable: local.isRetryable, cause: local.cause
            )
        }
        // A download that lost its connection. Left to the fallback below it
        // read as a fault on this Mac that another attempt repeats, and a
        // meeting offline for three launches was stranded.
        if error is URLError || (error as NSError).domain == NSURLErrorDomain {
            return .localProcessingFailed(
                reason: "A download Pipit needs did not finish.", retryable: true,
                cause: .clearsByWaiting
            )
        }
        if error is VoiceEnrollmentRejection {
            return .localProcessingFailed(
                reason: "Voice memory could not use this meeting's audio.", retryable: false
            )
        }
        // Still unknown, and not from the cloud client, which raises
        // ProcessingError for everything it can categorise. The message that
        // reaches the user cannot name a cause, so the one thing that can is
        // written to the log: without it a failed meeting says only that it
        // failed, and there is nothing to work from.
        //
        // Every cloud failure is a ProcessingError by now, so what reaches
        // here is local work (a storage write, a model), which costs nothing to
        // run again, and the next launch tries it. Not after a paid response in
        // the same attempt: another launch would send the request again and
        // pay again, so the failure counts as a repeat.
        Log.processing.error(
            "unrecognised processing failure: \(logSafeDescription(error), privacy: .public)"
        )
        return .localProcessingFailed(
            reason: "Processing this meeting on this Mac failed.", retryable: true,
            cause: afterPaidResponse ? .sameResultEachTime : .clearsByWaiting
        )
    }

    /// Re-renders one meeting's markdown from what is on disk.
    ///
    /// The speaker map is read here rather than passed in. Resolving the
    /// participants suspends on the speaker store, so a map handed over before
    /// that suspension can be stale by the time the file is written: two
    /// corrections in quick succession would leave `transcript.md` showing the
    /// earlier one while `speakers.map.json` held the later.
    private func rerenderMarkdown(
        store: MeetingStore, metadata: MeetingMetadata
    ) async throws {
        guard let transcript = try store.readCanonicalTranscript() else { return }
        // Read twice on purpose: once to learn which identities to look up, and
        // again after the last suspension point so the map the file is rendered
        // from is the one currently on disk.
        let participants = await participants(in: try store.readSpeakerMap())
        let speakers = try store.readSpeakerMap()
        try store.writeTranscriptMarkdown(
            TranscriptRenderer().markdown(
                transcript: transcript,
                speakers: speakers,
                title: metadata.displayTitle,
                startedAt: metadata.startedAt,
                durationSeconds: metadata.durationSeconds,
                participants: participants
            ))
        try await writeConversationMarkdown(containing: metadata.id)
    }

    /// Who was in the meeting, with whatever the user has written about them.
    ///
    /// Read from the identity links the speaker map already carries, so a line
    /// the user reassigned brings the right person's notes with it. Resolved
    /// through `current`, because a meeting keeps the identifier it was written
    /// with and a merge since then has to land on the survivor.
    private func participants(in speakers: SpeakerMap) async -> [TranscriptParticipant] {
        guard let service = backends.speakers else { return [] }
        let store = await service.speakerStore
        var seen = Set<IdentityID>()
        var out: [TranscriptParticipant] = []
        for identityID in speakers.referencedIdentities {
            guard let identity = try? await store.current(identityID),
                seen.insert(identity.id).inserted
            else { continue }
            out.append(
                TranscriptParticipant(
                    name: identity.resolvedName,
                    organization: identity.organization,
                    notes: identity.notes
                ))
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// One track's place among the tracks a step runs over.
struct TrackShare: Equatable {
    var index: Int
    var count: Int

    static let whole = TrackShare(index: 0, count: 1)

    /// A fraction of this track as a fraction of the whole step.
    func of(_ fraction: Double) -> Double {
        (Double(index) + min(max(fraction, 0), 1)) / Double(max(count, 1))
    }
}
