import Foundation
import PipitCore
import PipitLocalAI
import PipitSpeakers

/// One line of a turn, and the stretch of it a person named.
///
/// In the line's own coordinates. A turn's lines are not in time order, so a
/// window belongs to a line rather than to the track: chunks overlap by eight
/// seconds and a near-duplicate is only dropped above a similarity bar, so the
/// line printed second can begin before the line printed first.
public struct SpeakerRangePart: Sendable, Equatable {
    public var utteranceID: String
    public var startSeconds: Double
    public var endSeconds: Double

    public init(utteranceID: String, startSeconds: Double, endSeconds: Double) {
        self.utteranceID = utteranceID
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

/// One speaker in one meeting, as the meetings window shows them.
/// One proposed name, and the speaker it is proposed for.
public struct MeetingSuggestionRow: Sendable, Equatable, Identifiable {
    public var clusterID: String
    public var recordingID: String
    /// What the speaker strip calls this speaker today, so the pill and the
    /// chip it points at read the same.
    public var speakerLabel: String
    public var suggestion: SpeakerNameSuggestion

    public var id: String { "\(recordingID)/\(clusterID)" }

    public init(
        clusterID: String, recordingID: String, speakerLabel: String,
        suggestion: SpeakerNameSuggestion
    ) {
        self.clusterID = clusterID
        self.recordingID = recordingID
        self.speakerLabel = speakerLabel
        self.suggestion = suggestion
    }
}

public struct MeetingSpeakerRow: Sendable, Equatable, Identifiable {
    public var clusterID: String
    /// The other keys in this recording that are the same person.
    ///
    /// The diarizer splits one voice across several clusters and the meeting
    /// client names every one of them from its roster, so a two-person huddle
    /// arrives as eleven keys. The row stands for the person, `clusterID` is
    /// the key that speaks longest, and every operation on the row reaches all
    /// of them.
    public var otherClusterIDs: [String]
    /// The recording this cluster was diarized in.
    ///
    /// A cluster identifier only means something inside one recording, and both
    /// halves of a dropped call number their speakers from zero. Naming one
    /// therefore has to say which recording it belongs to, or the name lands on
    /// a different person in the other half.
    public var recordingID: String
    public var displayName: String
    public var band: SpeakerConfidenceBand
    public var origin: SpeakerAssignmentOrigin
    public var identity: Identity?
    public var speechSeconds: Double
    public var provenance: SpeakerProvenance?
    /// Meetings this identity has been heard in, for the "seen before" context.
    public var meetingCount: Int

    /// Whether this cluster is still waiting for a name.
    ///
    /// Recorded when the row is built, from whether the meeting's own speaker
    /// map holds a name for the cluster. Not read back out of `displayName`,
    /// which falls back to a generated name. The microphone track is named "Me"
    /// from Settings and the fallback for that key is also "Me", so comparing
    /// the two drew the user's own voice as a voice asking for a name on every
    /// meeting recorded with the default name.
    ///
    /// Not read from the identity beside it either. A named cluster whose
    /// identity row could not be read still has a name, and drawing it as
    /// unnamed would put work in front of the user that they have already done.
    public var isUnnamed: Bool

    public var id: String { "\(recordingID)/\(clusterID)" }

    /// Every key this row stands for, the longest-speaking one first.
    public var allClusterIDs: [String] { [clusterID] + otherClusterIDs }

    /// Whether this row is worth putting in front of a reader.
    ///
    /// A diarizer can emit a label that ends up owning no transcript time: one
    /// cloud-diarized meeting listed eleven speakers, six of them showing 0s.
    /// There is nothing a user can do with a speaker who never says anything,
    /// so the speaker strip leaves them out. A cluster somebody has already
    /// named stays visible whatever it owns, because hiding it would hide their
    /// own work. This is display only, and the cluster still resolves anywhere
    /// an operation names it.
    public var hasSpeechToShow: Bool {
        // The same half second the meetings list counts a voice from, so the
        // list cannot report work this strip refuses to draw.
        speechSeconds >= TranscriptSpeaker.audibleSeconds || origin == .human
    }

    public init(
        clusterID: String, otherClusterIDs: [String] = [], recordingID: String,
        displayName: String, isUnnamed: Bool,
        band: SpeakerConfidenceBand,
        origin: SpeakerAssignmentOrigin, identity: Identity?, speechSeconds: Double,
        provenance: SpeakerProvenance?, meetingCount: Int
    ) {
        self.clusterID = clusterID
        self.otherClusterIDs = otherClusterIDs
        self.recordingID = recordingID
        self.displayName = displayName
        self.isUnnamed = isUnnamed
        self.band = band
        self.origin = origin
        self.identity = identity
        self.speechSeconds = speechSeconds
        self.provenance = provenance
        self.meetingCount = meetingCount
    }
}

/// One meeting a person was heard in, for the list on their profile.
public struct PersonAppearance: Identifiable, Sendable, Equatable {
    public let meetingID: String
    public let title: String
    public let startedAt: Date
    /// How long this person spoke in it, over every track and every recording
    /// of the conversation.
    public let speechSeconds: Double
    /// Whether a mixdown is on disk, which is what a sample plays from.
    public let hasAudio: Bool

    public var id: String { meetingID }

    public init(
        meetingID: String, title: String, startedAt: Date, speechSeconds: Double, hasAudio: Bool
    ) {
        self.meetingID = meetingID
        self.title = title
        self.startedAt = startedAt
        self.speechSeconds = speechSeconds
        self.hasAudio = hasAudio
    }
}

/// A stretch of one person's speech, and the file it plays from.
///
/// The file names the recording. Either half of a dropped call keeps its own
/// timeline, and the span is on the timeline of the mixdown beside it.
public struct VoiceSample: Sendable, Equatable {
    public let audio: URL
    public let start: Double
    public let end: Double

    public var duration: Double { max(0, end - start) }

    public init(audio: URL, start: Double, end: Double) {
        self.audio = audio
        self.start = start
        self.end = end
    }
}

extension PipitRuntime {
    // MARK: - model management

    public var localModelsInstalled: Bool { localModelState.isUsable }

    public func refreshLocalModelState() async {
        guard let models else { return }
        localModelState = await models.currentState
        followRecommendedLiveEngine()
    }

    /// Downloads and prepares the on-device models. Recording is unaffected
    /// while it runs; a meeting that finishes meanwhile queues.
    public func installLocalModels() async {
        await installLocalModels(LocalModelUnit.required(for: settings))
    }

    /// The units the current settings need, handed to the manager as the set to
    /// judge itself against and as the set to fetch.
    ///
    /// Both, in that order, on this one call: a download started right after a
    /// model change used to race the settings write that names the units, so
    /// picking Cohere fetched Parakeet.
    public func installLocalModels(_ units: Set<LocalModelUnit>) async {
        guard let models else { return }
        // Nemotron installs with the rest during setup but is never judged:
        // a machine without it still processes meetings.
        await models.setRequired(units.subtracting([.nemotronDiarizer]))
        do {
            _ = try await models.install(units: units)
        } catch {
            Log.app.error("model install failed: \(logSafeDescription(error), privacy: .public)")
        }
        await refreshLocalModelState()
    }

    /// Records which engine transcribes on this Mac, and answers with the units
    /// that choice needs.
    ///
    /// Separate from the download so a caller that owns the download itself, the
    /// setup wizard, can start it its own way.
    @discardableResult
    public func applyLocalTranscriptionModel(
        _ model: LocalTranscriptionModel
    ) -> Set<LocalModelUnit> {
        var updated = settings
        updated.processing.localTranscriptionModel = model
        update(settings: updated)
        return LocalModelUnit.required(for: updated)
    }

    /// What a downloaded transcription model is for.
    public enum TranscriptionModelUse: Sendable { case savedTranscript, liveText }

    /// Downloads a transcription model from its row in Settings, then uses it
    /// for what that row chooses.
    ///
    /// Settings lists only engines that are on this Mac as choices, so the
    /// download is the click that makes one a choice. It switches to the model
    /// when it finishes, unless the person picked another one meanwhile. A
    /// download from the live list leaves the saved transcript's model alone.
    public func downloadTranscriptionModel(
        _ model: LocalTranscriptionModel, for use: TranscriptionModelUse = .savedTranscript
    ) async {
        // One at a time, and not behind another install: the row's bar and
        // Cancel belong to this download alone.
        guard let models, transcriptionDownload == nil, !localModelState.isBusy, !model.downloadUnits.isEmpty
        else { return }
        let chosenAtStart = chosen(for: use)
        transcriptionDownload = model
        transcriptionDownloadFailed = nil
        do {
            _ = try await models.install(units: model.downloadUnits)
        } catch  where LocalModelError.isCancellation(error) {
            // Cancel deletes what was fetched; that is not a failure to show.
        } catch {
            Log.app.error("model download failed: \(logSafeDescription(error), privacy: .public)")
            transcriptionDownloadFailed = model
        }
        transcriptionDownload = nil
        await refreshLocalModelState()
        let installed = model.downloadUnits.allSatisfy { localModelState.present.bytes(for: $0) != nil }
        if installed {
            switch use {
            case .savedTranscript:
                if settings.processing.localTranscriptionModel == chosenAtStart { applyLocalTranscriptionModel(model) }
            case .liveText:
                // The refresh above may have moved an engine nobody picked to
                // the recommended one; only a pick made meanwhile wins.
                if !settings.live.enginePickedInSettings || settings.live.engine == chosenAtStart {
                    pickLiveEngine(model)
                }
            }
        }
        // The chosen engine may have gone while this ran and the fallback
        // waited on it.
        fallBackFromMissingTranscriptionModel()
        fallBackFromMissingLiveEngine()
    }

    private func chosen(for use: TranscriptionModelUse) -> LocalTranscriptionModel {
        switch use {
        case .savedTranscript: settings.processing.localTranscriptionModel
        case .liveText: settings.live.engine
        }
    }

    /// Stops the running transcription model download and removes what it
    /// fetched.
    public func cancelTranscriptionDownload() async {
        guard let unit = transcriptionDownload?.modelUnit else { return }
        await removeLocalModel(unit)
    }

    /// Deletes a transcription model's files. Deleting the one in use switches
    /// to the fallback, so the next meeting does not download it again.
    public func deleteTranscriptionModel(_ model: LocalTranscriptionModel) async {
        guard let unit = model.modelUnit else { return }
        await removeLocalModel(unit)
        fallBackFromMissingTranscriptionModel(evenWhileBusy: true)
        fallBackFromMissingLiveEngine(evenWhileBusy: true)
    }

    /// Switches away from an on-device engine whose model is not on disk,
    /// such as one deleted outside Pipit or a download the app quit during.
    ///
    /// Waits while a download runs, which may be fetching the chosen engine,
    /// unless `evenWhileBusy`: a Delete removed the chosen engine itself, so
    /// nothing running can bring it back.
    public func fallBackFromMissingTranscriptionModel(evenWhileBusy: Bool = false) {
        guard settings.processing.usesLocalTranscription,
            evenWhileBusy || (transcriptionDownload == nil && !localModelState.isBusy)
        else { return }
        let installed = Set(LocalModelUnit.allCases.filter { localModelState.present.bytes(for: $0) != nil })
        guard
            let fallback = LocalTranscriptionModel.fallback(
                for: settings.processing.localTranscriptionModel, installed: installed)
        else { return }
        Log.app.notice(
            "transcription model missing, switched to \(fallback.rawValue, privacy: .public)")
        applyLocalTranscriptionModel(fallback)
    }

    /// The two units Settings and setup show as one item, Nemotron 3
    /// Diarization. They stay separate units: the clusterer's embeddings serve
    /// voice memory and the fallback, Nemotron separates the speakers.
    public static let speakerSeparationUnits: Set<LocalModelUnit> = [.diarizer, .nemotronDiarizer]

    /// The speaker separation units this Mac still needs, as a Mac does that
    /// updated from a build that had no Nemotron unit. Empty when diarization
    /// is not local. Meetings use the previous speaker model until the set is
    /// installed.
    public var speakerSeparationMissingUnits: Set<LocalModelUnit> {
        guard settings.processing.usesLocalDiarization else { return [] }
        return Self.speakerSeparationUnits.filter { localModelState.present.bytes(for: $0) == nil }
    }

    /// Downloads whichever speaker separation units are missing. The Nemotron
    /// compile starts in the background when its download finishes.
    ///
    /// Launch calls it (`installSpeakerSeparationAfterUpdate`); setup fetches
    /// Nemotron with the other units it downloads. Nemotron is not in the required set the manager judges itself against,
    /// so a failed download leaves the state it had, and meetings keep using
    /// the previous speaker model.
    public func installSpeakerSeparation() async {
        await installSpeakerSeparation(units: speakerSeparationMissingUnits)
    }

    /// The update for a given set of missing units; the seam tests use.
    func installSpeakerSeparation(units missing: Set<LocalModelUnit>) async {
        guard let models else { return }
        guard !missing.isEmpty, !speakerSeparationUpdating else { return }
        speakerSeparationUpdating = true
        defer { speakerSeparationUpdating = false }
        do {
            _ = try await models.install(units: missing)
        } catch {
            Log.app.error("speaker separation install failed: \(logSafeDescription(error), privacy: .public)")
        }
        await refreshLocalModelState()
    }

    /// Refetches the models an older build pinned to other files. At launch,
    /// in the background: Settings has no button for it, and meetings keep
    /// using the copy on disk until the new one is in place.
    func updateOutdatedModels() async {
        guard let models else { return }
        do {
            try await models.updateOutdated()
        } catch {
            Log.app.error("model update failed: \(logSafeDescription(error), privacy: .public)")
        }
        await refreshLocalModelState()
    }

    /// Fetches Nemotron 3 Diarization on a Mac that updated from a build
    /// without it, at launch and without asking: it is part of how meetings
    /// are processed, not a choice. A Mac with no speaker models at all has
    /// not been through setup, which asks first.
    func installSpeakerSeparationAfterUpdate() async {
        guard localModelState.present.bytes(for: .diarizer) != nil else { return }
        await installSpeakerSeparation()
    }

    /// Removes one unit's files. The other units stay usable.
    public func removeLocalModel(_ unit: LocalModelUnit) async {
        guard let models else { return }
        await models.remove(unit: unit)
        await refreshLocalModelState()
    }

    // MARK: - the local user

    /// Makes sure one identity represents the person using this Mac.
    ///
    /// No training wizard: the microphone track of ordinary remote calls is the
    /// enrolment material, and it is correct by construction. This just gives
    /// that material somewhere to go.
    public func ensureLocalUserIdentity() async {
        guard let store = speakerStore else { return }
        do {
            if let identifier = settings.processing.localUserIdentityID,
                let existing = try await store.current(identifier)
            {
                if existing.resolvedName != settings.localUserName, !settings.localUserName.isEmpty {
                    _ = try await store.rename(existing.id, to: settings.localUserName)
                    // Past meetings cache the name beside the identity, and every
                    // other rename path refreshes them. Off the ordered chain:
                    // this walks every meeting the local user appears in and
                    // rewrites each one's markdown, and the chain is what carries
                    // arming a recording and what quit waits on.
                    let identityID = existing.id
                    runProcessing { [weak self] in
                        guard let self else { return }
                        do {
                            try await self.pipeline.refreshCachedNames(for: identityID)
                            self.reportMeetingsChanged()
                        } catch {
                            Log.app.error(
                                "name refresh failed: \(logSafeDescription(error), privacy: .public)"
                            )
                        }
                    }
                }
                return
            }
            let identity: Identity
            if let existing = try await store.localUser() {
                identity = existing
            } else {
                identity = try await store.createPerson(
                    name: settings.localUserName.isEmpty ? "Me" : settings.localUserName,
                    isLocalUser: true
                )
            }
            var updated = settings
            updated.processing.localUserIdentityID = identity.id
            update(settings: updated)
        } catch {
            Log.app.error("local identity unavailable: \(logSafeDescription(error), privacy: .public)")
        }
    }

    /// Repairs the archive once, for meetings recorded before the microphone
    /// track was written into voice memory.
    func backfillLocalUserOccurrences() async {
        guard !settings.processing.localUserOccurrencesBackfilled else { return }
        // A voice database that failed to open is a launch that can write
        // nothing. Marking the pass done here would spend the one shot on it
        // and leave the archive unrepaired on every later launch.
        guard speakerStore != nil else { return }
        let written = await pipeline.backfillLocalUserOccurrences()
        var updated = settings
        updated.processing.localUserOccurrencesBackfilled = true
        update(settings: updated)
        Log.app.info("microphone tracks recorded for \(written, privacy: .public) recordings")
    }

    // MARK: - reading a few sentences aloud

    /// Where the audio of a spoken enrolment is kept.
    public var voiceEnrollmentArchive: VoiceEnrollmentArchive {
        VoiceEnrollmentArchive(applicationSupport: applicationSupport)
    }

    /// A path for the next enrolment recording, under the person it is of.
    public func newEnrollmentRecording() async -> URL? {
        await ensureLocalUserIdentity()
        guard let identityID = settings.processing.localUserIdentityID else { return nil }
        return try? voiceEnrollmentArchive.newRecording(
            for: identityID, id: UUID().uuidString.lowercased()
        )
    }

    /// Adds a recording of the person at this Mac reading aloud to their voice
    /// profile, and reports what the profile holds afterwards.
    public func enrolSpokenSample(
        audio: URL
    ) async throws(SpokenEnrollmentError) -> VoiceProfileStatus {
        guard let identityID = settings.processing.localUserIdentityID else {
            throw .noLocalUser
        }
        let status = try await pipeline.enrolSpokenSample(audio: audio, identityID: identityID)
        reportMeetingsChanged()
        return status
    }

    /// Forgets unnamed voices heard once and never matched again.
    public func pruneVoiceMemory() async {
        guard let store = speakerStore else { return }
        do {
            let removed = try await store.expireEphemeralIdentities()
            if removed > 0 {
                Log.app.info("expired \(removed, privacy: .public) unmatched voice candidates")
            }
        } catch {
            Log.app.error("voice memory prune failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    /// Folds unnamed copies of a known voice into the person they copy.
    ///
    /// Older recognition passes seeded a copy from every meeting where a known
    /// voice missed the naming margin, and the copies kept it missing. Runs at
    /// launch; a second run finds nothing to fold.
    public func consolidateVoiceTwins() async {
        guard let store = speakerStore else { return }
        do {
            let folded = try await store.foldAnonymousTwins()
            if folded.total > 0 {
                Log.app.info(
                    "folded \(folded.total, privacy: .public) unnamed copies into known voices (\(folded.intoLocalUser, privacy: .public) into the local user)"
                )
            }
            let forgotten = try await store.forgetBlendedCandidates()
            if forgotten > 0 {
                Log.app.info("forgot \(forgotten, privacy: .public) unnamed candidates that blend a known voice")
            }
        } catch {
            Log.app.error(
                "voice consolidation failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    // MARK: - the people list

    public func speakerDirectory(kind: IdentityKind? = nil) async -> [SpeakerDirectoryEntry] {
        guard let store = speakerStore else { return [] }
        do {
            let identities = try await store.identities(kind: kind)
            var rows: [SpeakerDirectoryEntry] = []
            for identity in identities {
                // A candidate heard once is not shown as a recurring voice: it
                // becomes one only when it turns up again.
                if identity.kind == .anonymous, identity.state == .ephemeral { continue }
                rows.append(
                    SpeakerDirectoryEntry(
                        identity: identity,
                        profile: try await store.profileStatus(of: identity.id, model: .fluidAudioOffline),
                        meetingCount: try await store.meetingCount(for: identity.id)
                    ))
            }
            return rows
        } catch {
            Log.app.error("people list unavailable: \(logSafeDescription(error), privacy: .public)")
            return []
        }
    }

    /// Records that the user reached for this person just now.
    ///
    /// The same stamp recognition writes when it matches a voice. Naming
    /// somebody by hand is at least as strong a signal, and the picker orders
    /// its "Recent" section by it.
    public func notePersonUsed(_ identityID: IdentityID) {
        guard let store = speakerStore else { return }
        Task {
            do {
                try await store.noteSeen(identityID, at: Date())
            } catch {
                Log.app.error(
                    "last-seen not recorded: \(logSafeDescription(error), privacy: .public)"
                )
            }
        }
    }

    public func voiceMemoryStatistics() async -> SpeakerStore.Statistics? {
        guard let store = speakerStore else { return nil }
        return try? await store.statistics()
    }

    /// Every meeting a person was heard in, newest first.
    ///
    /// The list on their profile, rather than a count: what a reader wants from
    /// "heard in nine meetings" is which nine, and a way into each transcript.
    ///
    /// Occurrences are per recording and a dropped call is two recordings of one
    /// conversation, so each is resolved to the conversation it belongs to and
    /// the seconds of both halves are added together.
    public func appearances(of identityID: IdentityID, limit: Int = 60) async -> [PersonAppearance] {
        guard let store = speakerStore else { return [] }
        guard let occurrences = try? await store.occurrences(identityID: identityID) else {
            return []
        }
        guard !occurrences.isEmpty else { return [] }
        // Off the main actor: it reads every meeting in the archive, and the
        // People window asks for it on every click on a person.
        let repository = self.repository
        return await Task.detached(priority: .userInitiated) {
            Self.appearances(occurrences, in: repository, limit: limit)
        }.value
    }

    private nonisolated static func appearances(
        _ occurrences: [SpeakerOccurrence], in repository: MeetingRepository, limit: Int
    ) -> [PersonAppearance] {
        // The rows the list can already answer for, read once, so the common
        // case is a set lookup rather than a resolve. After the microphone
        // track started writing one row per meeting, resolving every occurrence
        // through `logicalMeeting` was one lookup per meeting in the archive.
        let listed = repository.listMeetings()
        let conversations = Set(listed.map(\.id))
        var seconds: [String: Double] = [:]
        for occurrence in occurrences {
            // Only a folded half needs resolving: its own identifier is not in
            // the list, because the conversation is listed under the recording
            // it started with.
            let conversation =
                conversations.contains(occurrence.meetingID)
                ? occurrence.meetingID
                : repository.logicalMeeting(id: occurrence.meetingID)?
                    .primary.metadata.id ?? occurrence.meetingID
            seconds[conversation, default: 0] += occurrence.speechSeconds
        }
        return
            listed
            .filter { seconds[$0.id] != nil }
            .prefix(limit)
            .map { summary in
                PersonAppearance(
                    meetingID: summary.id,
                    title: summary.title,
                    startedAt: summary.startedAt,
                    speechSeconds: seconds[summary.id] ?? 0,
                    hasAudio: repository.stores(ofConversation: summary).contains {
                        FileManager.default.fileExists(atPath: $0.layout.recordingAudio.path)
                    }
                )
            }
    }

    /// A stretch of one person's speech from one meeting, to play back.
    ///
    /// Their longest turn, because the longest is the one least likely to be a
    /// word said over somebody else, and the mixdown it points at is aligned to
    /// the same timeline the transcript is on.
    public func voiceSample(
        of identityID: IdentityID, inMeeting meetingID: String
    ) async -> VoiceSample? {
        guard let store = speakerStore else { return nil }
        guard let logical = repository.logicalMeeting(id: meetingID) else { return nil }
        let family = Set((try? await store.family(of: identityID)) ?? [identityID])
        for recording in logical.recordings {
            let audio = recording.store.layout.recordingAudio
            guard FileManager.default.fileExists(atPath: audio.path),
                let map = try? recording.store.readSpeakerMap(),
                let transcript = try? recording.store.readCanonicalTranscript()
            else { continue }
            let keys = Set(
                map.entries
                    .filter { $0.value.identityID.map(family.contains) ?? false }
                    .map(\.key)
            )
            guard !keys.isEmpty else { continue }
            guard
                let longest = transcript.utterances
                    .filter({ keys.contains($0.speakerKey) })
                    .max(by: { $0.end - $0.start < $1.end - $1.start })
            else { continue }
            let start = max(0, longest.start)
            return VoiceSample(
                audio: audio,
                start: start,
                end: min(longest.end, start + Self.voiceSampleSeconds)
            )
        }
        return nil
    }

    /// Long enough to recognise a voice, short enough that a person listens to
    /// the whole of it before deciding.
    private static let voiceSampleSeconds: Double = 8

    /// Which meetings a voice has been heard in, for the "seen before" panel.
    public func meetingsHeard(identityID: IdentityID, limit: Int = 6) async -> [MeetingSummary] {
        guard let store = speakerStore else { return [] }
        guard let ids = try? await store.meetingsReferencing(identityID) else { return [] }
        let wanted = Set(ids)
        let repository = self.repository
        return await Task.detached(priority: .userInitiated) {
            repository.listMeetings().filter { wanted.contains($0.id) }.prefix(limit).map { $0 }
        }.value
    }

    public func renamePerson(
        _ identityID: IdentityID, to name: String, organization: String? = nil
    ) async {
        guard let store = speakerStore else { return }
        do {
            let current = try await store.current(identityID)
            if current?.kind == .anonymous {
                _ = try await store.promoteToPerson(
                    identityID, name: name, organization: organization
                )
            } else {
                _ = try await store.rename(identityID, to: name, organization: .some(organization))
            }
            // ensureLocalUserIdentity renames this identity back to
            // settings.localUserName at every launch, so renaming yourself in
            // the People tab reverted on the next start, and new meetings kept
            // labelling the microphone track with the old name.
            if current?.isLocalUser == true {
                var updated = settings
                updated.localUserName = name
                update(settings: updated)
            }
            try await pipeline.refreshCachedNames(for: identityID)
            reportMeetingsChanged()
        } catch {
            Log.app.error("rename failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    /// Says two identities are one person.
    ///
    /// Nothing is deleted and no transcript is rewritten. The merged identity
    /// keeps its rows and points at the other, reads follow the pointer, and
    /// undoing it is clearing one column.
    public func mergeIdentities(_ source: IdentityID, into target: IdentityID) async {
        guard let store = speakerStore else { return }
        do {
            let wasLocalUser = try await store.current(source)?.isLocalUser == true
            try await store.merge(source, into: target)
            // Settings caches which row is you and what it is called. Reads
            // resolve through the tombstone either way, but the launch sync
            // writes the cached name onto whatever row is flagged, so leaving
            // the old name here renamed the survivor back on the next start.
            if wasLocalUser, let survivor = try await store.current(target) {
                var updated = settings
                updated.processing.localUserIdentityID = survivor.id
                updated.localUserName = survivor.resolvedName
                update(settings: updated)
            }
            try await pipeline.refreshCachedNames(for: source)
            reportMeetingsChanged()
        } catch {
            Log.app.error("merge failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    /// The platform accounts confirmed as this person, merged family included.
    public func personHandles(of identityID: IdentityID) async -> [IdentityHandle] {
        guard let store = speakerStore else { return [] }
        return (try? await store.handles(of: identityID)) ?? []
    }

    /// Withdraws the claim that a platform account is this person. Their voice
    /// and their name stay; only the account link goes.
    public func unlinkHandle(_ handle: IdentityHandle) async {
        guard let store = speakerStore else { return }
        do {
            try await store.removeHandle(handle)
        } catch {
            Log.app.error("unlink failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    public func separateIdentity(_ identityID: IdentityID) async {
        guard let store = speakerStore else { return }
        do {
            try await store.unmerge(identityID)
            try await pipeline.refreshCachedNames(for: identityID)
        } catch {
            Log.app.error("unmerge failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    /// Deletes the biometric material and keeps the name.
    ///
    /// Past transcripts still say Bryn. Nothing about his voice can be matched
    /// from audio again until he is confirmed on a new recording.
    public func forgetVoice(of identityID: IdentityID) async {
        guard let store = speakerStore else { return }
        do {
            // Every identifier that reads as this person, because the vectors
            // go for the whole family and a reading filed under a row that has
            // since been merged away would otherwise stay on disk. Forgetting a
            // voice that leaves its audio behind is a promise half kept.
            let family = (try? await store.family(of: identityID)) ?? [identityID]
            try await store.forgetVoice(of: identityID)
            for member in family { voiceEnrollmentArchive.remove(for: member) }
        } catch {
            Log.app.error("forget voice failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    /// Free text about a person, and the markdown that carries it.
    ///
    /// Every transcript this person appears in is re-rendered, because the notes
    /// are written into the participant block of each one and a stale block is
    /// what the downstream reader will actually see.
    public func setNotes(_ notes: String?, on identityID: IdentityID) async {
        guard let store = speakerStore else { return }
        do {
            try await store.setNotes(notes, on: identityID)
            try await pipeline.refreshCachedNames(for: identityID)
        } catch {
            Log.app.error("notes update failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    public func setBadges(_ badges: [PersonBadge], on identityID: IdentityID) async {
        guard let store = speakerStore else { return }
        do {
            try await store.setBadges(badges, on: identityID)
        } catch {
            Log.app.error("badge update failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    public func setOrganization(_ organization: String?, on identityIDs: [IdentityID]) async {
        guard let store = speakerStore else { return }
        do {
            try await store.setOrganization(organization, on: identityIDs)
            for identityID in identityIDs {
                try await pipeline.refreshCachedNames(for: identityID)
            }
        } catch {
            Log.app.error("organization update failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    public func setAvatar(_ png: Data?, on identityID: IdentityID) async {
        guard let store = speakerStore else { return }
        do {
            try await store.setAvatar(png, on: identityID)
        } catch {
            Log.app.error("avatar update failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    public func avatar(of identityID: IdentityID) async -> Data? {
        guard let store = speakerStore else { return nil }
        return try? await store.avatar(of: identityID)
    }

    /// Forgets that a meeting was ever heard, after its folder has been deleted.
    ///
    /// The confirmed voice material stays. It lives in its own table and was
    /// built from meetings the user stood behind, so deleting one accidental
    /// recording must not cost the profile the rest of them built.
    public func forgetOccurrences(ofMeeting meetingID: String) async {
        guard let store = speakerStore else { return }
        do {
            _ = try await store.deleteOccurrences(meetingID: meetingID)
        } catch {
            Log.app.error(
                "meeting occurrences not deleted: \(logSafeDescription(error), privacy: .public)"
            )
        }
    }

    public func deletePeople(_ identityIDs: [IdentityID]) async {
        for identityID in identityIDs { await deletePerson(identityID) }
    }

    public func deletePerson(_ identityID: IdentityID) async {
        guard let store = speakerStore else { return }
        do {
            let family = try await store.family(of: identityID)
            // Collected first: once the row is gone `meetingsReferencing` cannot
            // find it, and the participant block of every transcript this person
            // is in still holds the notes the confirmation just said were
            // removed.
            let affected = (try? await store.meetingsReferencing(identityID)) ?? []
            for member in family { voiceEnrollmentArchive.remove(for: member) }
            try await store.delete(identityID)
            await pipeline.rerenderMeetings(affected)
            // Otherwise the stored identifier names a row that no longer
            // exists, and every new meeting writes it into its speaker map.
            if let stored = settings.processing.localUserIdentityID, family.contains(stored) {
                var updated = settings
                updated.processing.localUserIdentityID = nil
                update(settings: updated)
            }
        } catch {
            Log.app.error("delete person failed: \(logSafeDescription(error), privacy: .public)")
        }
    }

    // MARK: - meeting speaker review

    /// Every speaker in one conversation, with how each was decided.
    ///
    /// Every recording of it, not only the first. A call that dropped and was
    /// rejoined is two recordings and one row in the list, and reading the
    /// first alone meant a voice that only spoke after the drop had no chip:
    /// the list counted it as work to do and the strip offered no way to do it.
    ///
    /// Each row carries the recording its cluster belongs to, because a cluster
    /// identifier means nothing outside one recording's own diarization.
    public func speakers(inMeeting meetingID: String) async -> [MeetingSpeakerRow] {
        // Answers for either half of a dropped call, and holds every recording
        // of the conversation, so nothing on disk is unreachable through an
        // identifier a notification or a link still carries.
        await folderChangesSettled()
        guard let recordings = repository.logicalMeeting(id: meetingID)?.recordings else {
            return []
        }
        var rows: [MeetingSpeakerRow] = []
        for (index, recording) in recordings.enumerated() {
            // The speakers alone, which the store caches, rather than the whole
            // transcript, which this ran on the main actor for every click on a
            // meeting. Numbered from the first-spoken order the same way.
            guard let speakers = try? recording.store.readTranscriptSpeakers(),
                !speakers.isEmpty,
                let map = try? recording.store.readSpeakerMap()
            else { continue }
            var perKey: [MeetingSpeakerRow] = []
            let numbers = SpeakerNumbers(lineKeys: speakers.map(\.key))
            for speaker in speakers {
                let key = speaker.key
                // Words no interval claimed are not a speaker. Offering the row
                // for naming would put a name on a scatter of backchannels
                // spoken over other people, and then feed those spans to the
                // enrolment that builds that person's voice profile.
                if key.hasSuffix(SpeakerLabel.unattributed) { continue }
                let assignment = map.entries[key]
                let stored = map.displayName(for: key)
                var identity: Identity?
                var heardIn = 0
                if let identifier = assignment?.identityID, let store = speakerStore {
                    identity = try? await store.current(identifier)
                    heardIn = (try? await store.meetingCount(for: identifier)) ?? 0
                }
                // Both halves call their first speaker the same thing, so a
                // generated name says which half it came from. A name a person
                // typed stands on its own.
                let fallback = SpeakerMap.fallbackName(
                    for: key, numbers: numbers, recordingIndex: index, recordingCount: recordings.count)
                perKey.append(
                    MeetingSpeakerRow(
                        clusterID: key,
                        recordingID: recording.metadata.id,
                        displayName: stored ?? fallback,
                        isUnnamed: stored == nil,
                        // Absent provenance means nothing measured this, so it is
                        // not High. The badge reads a human or microphone-track
                        // assignment from its origin, and everything else falls
                        // back honestly.
                        band: assignment?.provenance?.band ?? .unknown,
                        origin: assignment?.origin ?? .ai,
                        identity: identity,
                        speechSeconds: speaker.speechSeconds,
                        provenance: assignment?.provenance,
                        meetingCount: heardIn
                    ))
            }
            rows.append(contentsOf: Self.collapsed(perKey, named: map))
        }
        return rows
    }

    /// One row per person rather than one per diarization cluster.
    ///
    /// Grouped inside a recording only. A cluster identifier means something in
    /// the recording it was diarized in, both halves of a rejoined call number
    /// theirs from zero, and naming a row writes one recording's speaker map, so
    /// a row that spanned both halves could not be written.
    ///
    /// The key that speaks longest leads, and it is what the row's name, origin
    /// and identity are read from. A named key leads an unnamed one whatever the
    /// two lengths are: a sensor key covering four seconds still says who the
    /// person is, and letting the silent-but-unnamed cluster lead would draw the
    /// row as asking for a name it already has.
    private static func collapsed(
        _ rows: [MeetingSpeakerRow], named map: SpeakerMap
    ) -> [MeetingSpeakerRow] {
        let byKey = Dictionary(rows.map { ($0.clusterID, $0) }, uniquingKeysWith: { first, _ in first })
        let groups = SpeakerGrouping.groups(
            rows.map { row in
                SpeakerGroupMember(
                    key: row.clusterID,
                    displayName: map.displayName(for: row.clusterID),
                    identityID: map.entries[row.clusterID]?.identityID,
                    participantID: map.entries[row.clusterID]?.participantID
                )
            })
        return groups.compactMap { group in
            let members = group.compactMap { byKey[$0.key] }
            guard
                var leader = members.max(by: { left, right in
                    if left.isUnnamed != right.isUnnamed { return left.isUnnamed }
                    return left.speechSeconds < right.speechSeconds
                })
            else { return nil }
            leader.otherClusterIDs =
                members
                .filter { $0.clusterID != leader.clusterID }
                .map(\.clusterID)
            leader.speechSeconds = members.reduce(0) { $0 + $1.speechSeconds }
            // The person behind the group, from whichever key carries them. The
            // stage that links a voice profile writes the identifier on one key
            // and the roster names the rest, so the longest-speaking key is
            // routinely the one without it, and the chip drew a coloured face
            // for a person it was showing as unrecognised.
            if leader.identity == nil, let known = members.first(where: { $0.identity != nil }) {
                leader.identity = known.identity
                leader.meetingCount = known.meetingCount
            }
            return leader
        }
    }

    /// Names the model proposed for speakers this meeting could not name.
    ///
    /// Read against the speaker map as it stands now, so a label named by hand
    /// since the suggestion was written drops out of the answer. That is what
    /// makes accepting one pill remove exactly that pill and leave the rest.
    public func speakerSuggestions(inMeeting meetingID: String) -> [MeetingSuggestionRow] {
        guard let recordings = repository.logicalMeeting(id: meetingID)?.recordings else {
            return []
        }
        var rows: [MeetingSuggestionRow] = []
        for (index, recording) in recordings.enumerated() {
            guard let map = try? recording.store.readSpeakerMap() else { continue }
            let set = recording.store.readSpeakerSuggestions()
            guard !set.suggestions.isEmpty else { continue }
            guard let keys = try? recording.store.readTranscriptSpeakers().map(\.key) else {
                continue
            }
            // Listed in the order each speaker first talks, which is the order
            // the chips number them in.
            let numbers = SpeakerNumbers(lineKeys: keys)
            // A person who clears a name has said no to it. Offering the same
            // name straight back is the automatic naming this whole change
            // exists to stop, one step further along.
            let unnamed = Set(
                keys.filter { map.entries[$0] == nil && !map.clearedKeys.contains($0) }
            )
            for suggestion in set.visible(forUnnamed: unnamed) {
                // The same fallback the speaker chips draw, so a pill and the
                // chip it points at agree on what that speaker is called.
                let label = SpeakerMap.fallbackName(
                    for: suggestion.label, numbers: numbers,
                    recordingIndex: index, recordingCount: recordings.count)
                rows.append(
                    MeetingSuggestionRow(
                        clusterID: suggestion.label,
                        recordingID: recording.metadata.id,
                        speakerLabel: label,
                        suggestion: suggestion
                    ))
            }
        }
        return rows
    }

    /// How many speakers the model would actually be asked about.
    ///
    /// The same predicate `suggestSpeakerNames` applies, deliberately, because
    /// this number decides whether the control is drawn at all. Counting rows
    /// the strip calls unnamed instead gave a button for speakers the stage
    /// then refused to ask about: the microphone track, and anyone whose name
    /// the user cleared on purpose. Pressing it made one request less than zero
    /// and left the button there forever.
    public func unnamedSpeakerCount(inMeeting meetingID: String) -> Int {
        guard let recordings = repository.logicalMeeting(id: meetingID)?.recordings else {
            return 0
        }
        var total = 0
        for recording in recordings {
            guard let map = try? recording.store.readSpeakerMap(),
                let keys = try? recording.store.readTranscriptSpeakers().map(\.key)
            else { continue }
            total += keys.count {
                $0 != SpeakerLabel.localUser
                    && !$0.hasSuffix(SpeakerLabel.unattributed)
                    && map.entries[$0] == nil
                    && !map.clearedKeys.contains($0)
            }
        }
        return total
    }

    /// Records that the user turned a suggestion down, so a re-run does not
    /// offer the same name again.
    public func dismissSpeakerSuggestion(clusterID: String, recordingID: String) {
        writeSuggestions(recordingID: recordingID) { $0.dismiss(clusterID) }
    }

    /// Turns down every suggestion still showing for one meeting.
    public func dismissAllSpeakerSuggestions(inMeeting meetingID: String) {
        let rows = speakerSuggestions(inMeeting: meetingID)
        for recordingID in Set(rows.map(\.recordingID)) {
            let labels = rows.filter { $0.recordingID == recordingID }.map(\.clusterID)
            writeSuggestions(recordingID: recordingID) { set in
                for label in labels { set.dismiss(label) }
            }
        }
    }

    /// Named for a recording rather than a meeting on purpose. A suggestion
    /// belongs to the half of a rejoined call it was made in, and the ordinary
    /// lookup hides a half that has been folded into another, so a dismissal on
    /// part two used to find no folder, write nothing, and let the same pill
    /// come back on the next read.
    private func writeSuggestions(
        recordingID: String, _ body: (inout SpeakerSuggestionSet) -> Void
    ) {
        guard let recording = repository.findMeeting(id: recordingID, includingMerged: true)
        else { return }
        // Left alone while a trim is replacing the file, so the change would
        // be written over or lost. Said in the log; the suggestion shows
        // again until the dismissal is made once the trim is done.
        guard !recording.store.trimIsChangingFiles else {
            Log.app.notice("suggestion update skipped while the meeting is being trimmed")
            return
        }
        var set = recording.store.readSpeakerSuggestions()
        body(&set)
        do {
            try recording.store.writeSpeakerSuggestions(set)
        } catch {
            Log.app.error(
                "suggestion update failed: \(logSafeDescription(error), privacy: .public)"
            )
        }
    }

    /// Changes the speaker on several selected lines at once.
    public func assignUtteranceSpeakers(
        name: String, utteranceIDs: [String], meetingID: String, identityID: IdentityID? = nil
    ) {
        runProcessing { [weak self] in
            guard let self else { return }
            do {
                try await pipeline.applyUtteranceSpeaker(
                    name, utteranceIDs: utteranceIDs, meetingID: meetingID, identityID: identityID
                )
            } catch {
                Log.app.error("line speakers not saved: \(logSafeDescription(error), privacy: .public)")
            }
            onProcessingUpdate?(meetingID)
        }
    }

    /// Divides the transcript at a word and gives the stretch that follows, or
    /// a phrase inside a turn, to one speaker.
    public func assignSpeakerRange(
        name: String, meetingID: String, track: CaptureTrack, parts: [SpeakerRangePart],
        identityID: IdentityID? = nil
    ) {
        runProcessing { [weak self] in
            guard let self else { return }
            do {
                _ = try await pipeline.applySpeakerRange(
                    name, meetingID: meetingID, track: track, parts: parts,
                    identityID: identityID
                )
            } catch {
                Log.app.error("range speaker not saved: \(logSafeDescription(error), privacy: .public)")
            }
            onProcessingUpdate?(meetingID)
        }
    }

    /// Re-runs clustering, optionally at a count the user chose.
    ///
    /// Words are untouched. Where the meeting's prepared state is still in
    /// memory this costs about a second rather than a full pass.
    public func reanalyzeSpeakers(
        meetingID: String, speakerCount: Int?,
        completion: @escaping @Sendable @MainActor () -> Void = {}
    ) {
        runProcessing { [weak self] in
            guard let self else { return completion() }
            do {
                try await pipeline.reanalyzeSpeakers(
                    meetingID: meetingID, speakerCount: speakerCount
                )
            } catch {
                Log.app.error("re-analysis failed: \(logSafeDescription(error), privacy: .public)")
            }
            onProcessingUpdate?(meetingID)
            reportMeetingsChanged()
            completion()
        }
    }

    /// Re-runs identity resolution after the expected-participant list changed.
    /// No audio is read and nothing is transcribed.
    public func refreshSpeakerIdentities(meetingID: String) {
        runProcessing { [weak self] in
            guard let self else { return }
            do {
                try await pipeline.refreshSpeakerIdentities(meetingID: meetingID)
            } catch {
                Log.app.error("identity refresh failed: \(logSafeDescription(error), privacy: .public)")
            }
            onProcessingUpdate?(meetingID)
        }
    }
}
