import Foundation

/// Where a participant's name came from.
public enum ParticipantOrigin: String, Codable, Sendable {
    case human
    case calendar
    case browser
    case provider
    case ai
    case localUser = "local_user"
}

public struct Participant: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var displayName: String
    public var email: String?
    public var origin: ParticipantOrigin
    /// True for the person holding the microphone. Their speech is attributed by
    /// construction and never diarized.
    public var isLocalUser: Bool
    /// The persistent identity this participant is, when the user has linked
    /// one. Present only as a soft prior for speaker recognition: it relaxes the
    /// margin the identity needs and never restricts the search.
    public var identityID: IdentityID?

    public init(
        id: String = UUID().uuidString,
        displayName: String,
        email: String? = nil,
        origin: ParticipantOrigin,
        isLocalUser: Bool = false,
        identityID: IdentityID? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.email = email
        self.origin = origin
        self.isLocalUser = isLocalUser
        self.identityID = identityID
    }
}

/// Title candidates in precedence order. A human title always wins, and the
/// generated one is used when nothing a person or a meeting client supplied is
/// there.
public struct TitleCandidates: Codable, Sendable, Equatable {
    public var human: String?
    public var provider: String?
    /// The provider title was read from the people in the meeting, or guessed
    /// before anyone was known, so a later reading may replace it. Nil for every
    /// other origin, and for metadata saved before this existed.
    public var providerIsProvisional: Bool?
    public var calendar: String?
    /// The provider and the call's number or code (`Zoom 91234567890`), kept
    /// when the meeting client gives the call no name.
    ///
    /// Below `calendar`, because nobody calls a meeting by its number and the
    /// invitation's title is the one people use. Above the generated title,
    /// because a call with no calendar event keeps one name across every
    /// instance only if the number wins.
    public var meetingCode: String?
    /// What an imported recording's file was called, without its extension.
    ///
    /// Ranked above the generated title and apart from `window`, because the two
    /// are not the same kind of evidence. A window title is scraped, and for a
    /// call it reads "Meet - abc-defg-hij". A filename is something a person
    /// chose.
    public var filename: String?
    public var window: String?
    public var ai: String?
    public var timestampFallback: String

    public init(
        human: String? = nil, provider: String? = nil, calendar: String? = nil,
        filename: String? = nil, window: String? = nil, ai: String? = nil,
        timestampFallback: String
    ) {
        self.human = human
        self.provider = provider
        self.calendar = calendar
        self.filename = filename
        self.window = window
        self.ai = ai
        self.timestampFallback = timestampFallback
    }

    /// Records what the meeting client reports. The first title fills the empty
    /// slot. After that only a title that itself came from the people in the
    /// meeting, or a guess, is replaced, and only by a different reading. A title from a
    /// window or a meeting client, and one a person typed (`human`, a separate
    /// slot), is left alone.
    public mutating func applyProvider(title: String?, origin: ProviderTitleOrigin) {
        guard let title else { return }
        if provider == nil || (providerIsProvisional == true && provider != title) {
            provider = title
            providerIsProvisional = origin == .provider ? nil : true
        }
    }

    /// The order titles are trusted in.
    ///
    /// The generated title sits above `window` because a scraped window title is
    /// usually the meeting client's own noise, and a sentence read off the
    /// transcript beats it. It stays below `provider` and `calendar`: those are
    /// what the meeting is called by the people in it, and a recurring meeting
    /// keeps one name across every instance only if they win.
    public var resolved: String {
        for candidate in [human, provider, calendar, meetingCode, filename, ai, window] {
            if let candidate, !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return candidate
            }
        }
        return timestampFallback
    }

    /// The generated title, when it is worth offering and is not already the
    /// name.
    ///
    /// Nil where there is nothing to decide: no generated title, one the user
    /// typed themselves (they have answered this question), or a generated
    /// title that already won because nothing outranks it. What is left is a
    /// meeting named by a huddle, a calendar event or a file, where the
    /// generated title is the alternative nobody has been shown.
    public var unusedGeneratedTitle: String? {
        guard let ai = ai?.trimmingCharacters(in: .whitespacesAndNewlines), !ai.isEmpty else {
            return nil
        }
        guard human?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else {
            return nil
        }
        guard resolvedOrigin != "ai" else { return nil }
        let shown = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ai.caseInsensitiveCompare(shown) != .orderedSame else { return nil }
        return ai
    }

    public var resolvedOrigin: String {
        if human?.isEmpty == false { return "human" }
        if provider?.isEmpty == false { return "provider" }
        if calendar?.isEmpty == false { return "calendar" }
        if filename?.isEmpty == false { return "filename" }
        if ai?.isEmpty == false { return "ai" }
        if window?.isEmpty == false { return "window" }
        return "timestamp"
    }
}

public struct CalendarLink: Codable, Sendable, Equatable {
    public var eventIdentifier: String
    /// Shared by every occurrence of a repeating event, where `eventIdentifier`
    /// is unique per occurrence. It is what lets a folder recognise the next
    /// meeting in a series it already holds, whatever the occurrence is called
    /// that week. Absent on meetings linked before folders existed.
    public var seriesIdentifier: String?
    public var title: String
    public var startDate: Date
    public var endDate: Date
    public var organizer: String?
    public var attendees: [String]
    /// How confident the match is, so a weak link can be shown as a suggestion.
    public var confidence: Double

    public init(
        eventIdentifier: String, seriesIdentifier: String? = nil, title: String,
        startDate: Date, endDate: Date,
        organizer: String?, attendees: [String], confidence: Double
    ) {
        self.eventIdentifier = eventIdentifier
        self.seriesIdentifier = seriesIdentifier
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.organizer = organizer
        self.attendees = attendees
        self.confidence = confidence
    }
}

/// One continuous capture period inside a logical meeting. A disconnect and
/// rejoin produces a second run, not a second meeting.
public struct RecordingRun: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var startedAt: Date
    public var endedAt: Date?
    public var durationSeconds: Double
    public var wasInterrupted: Bool
    public var endReason: String?

    public init(
        id: String, startedAt: Date, endedAt: Date? = nil,
        durationSeconds: Double = 0, wasInterrupted: Bool = false, endReason: String? = nil
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.wasInterrupted = wasInterrupted
        self.endReason = endReason
    }
}

/// The microphone track with the call audio subtracted out of it, and the
/// measurement that says the subtraction was worth keeping.
///
/// Its presence is what makes every reader take the cleaned file instead of the
/// raw one, so it is written only after the cleaner has decided the output is
/// good. A meeting whose canceller found no echo path records the outcome and
/// no track here, and every reader stays on the raw microphone.
public struct CleanedMicrophone: Codable, Sendable, Equatable {
    /// The file, in the same coordinates a compacted track carries, so a reader
    /// gets the same shape whichever representation it is handed.
    public var track: AudioArchive.Track
    /// Median decibels the microphone came down by over the quarter-second
    /// windows where the call audio was playing, measured on the audio.
    ///
    /// Recordings made before 12 September 2026 hold the canceller's own
    /// report here instead, a figure from its linear filter that read near
    /// zero on calls the pass had cleaned.
    public var echoRemovedMedianDB: Double
    /// How many of those windows there were. The median above cannot be read
    /// without it. A high figure over a handful of windows says the call audio
    /// barely played, and says nothing about the room.
    public var remoteActiveWindows: Int
    /// How well the microphone's loudness envelope followed the remote track's
    /// before the pass, and how well the cleaned track's does after it.
    ///
    /// Measured the way the pass measures alignment: the best agreement of
    /// the two envelopes within eight seconds either way. A pair with an
    /// audible echo path reads 0.5 and up before cleaning, and one without
    /// reads 0.32 or under. A cleaned track that still reads high holds the
    /// call audio still, and that is the one thing the transcript needs to be
    /// read with. Nil on recordings made before this was measured.
    public var echoCorrelationBefore: Double?
    public var echoCorrelationAfter: Double?
    public var producedAt: Date

    /// Agreement at or above which an envelope is the remote track's.
    public static let echoCorrelationBar = 0.40

    /// Whether the call audio was in the microphone and is still in the cleaned
    /// track: sound from the speakers that the transcript may show as the
    /// user's.
    public var echoRemains: Bool {
        guard let before = echoCorrelationBefore, let after = echoCorrelationAfter else {
            return false
        }
        return before >= Self.echoCorrelationBar && after >= Self.echoCorrelationBar
    }

    public init(
        track: AudioArchive.Track, echoRemovedMedianDB: Double, remoteActiveWindows: Int,
        echoCorrelationBefore: Double? = nil, echoCorrelationAfter: Double? = nil,
        producedAt: Date
    ) {
        self.track = track
        self.echoRemovedMedianDB = echoRemovedMedianDB
        self.remoteActiveWindows = remoteActiveWindows
        self.echoCorrelationBefore = echoCorrelationBefore
        self.echoCorrelationAfter = echoCorrelationAfter
        self.producedAt = producedAt
    }

    enum CodingKeys: String, CodingKey {
        case track, echoRemovedMedianDB, echoCorrelationBefore, echoCorrelationAfter, producedAt
        /// The stored key predates the rename to `remoteActiveWindows` and is
        /// kept so existing `metadata.json` files still decode.
        case remoteActiveWindows = "farEndActiveWindows"
    }
}

/// What the microphone cleaner did with one meeting.
///
/// Recorded whatever the answer, because the cleaner runs once and this is what
/// says it already ran. Only `cleaned` leaves a file behind.
public enum CleaningOutcome: String, Codable, Sendable, Equatable {
    /// The call audio was subtracted and the result is on disk.
    case cleaned
    /// No call audio was recorded to subtract, or too little of it played for the
    /// canceller to be judged on.
    case skippedNoReference
    /// The pass took the user's own speech down with the echo, measured over
    /// the windows where the call audio was quiet and the microphone held
    /// something. A call with no echo path to lock on to is where that
    /// happens. The recording is kept instead.
    case bypassedNoEchoPath
    /// One track holding everyone, which is every import and every in-person
    /// session. There is no separate call audio and nothing to subtract.
    case skippedOneTrack
    /// The pass did not finish. What went wrong is on this Mac rather than in
    /// the recording, so the meeting is read on the microphone as it was
    /// captured and nothing about it is lost.
    case failed
}

/// `metadata.json`. Mutable by design: titles, notes, participants, calendar
/// linkage and speaker names all change after the fact. The recording itself never
/// does.
public struct MeetingMetadata: Codable, Sendable, Equatable, Identifiable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var id: String
    /// The folder name Pipit last wrote for this meeting.
    ///
    /// The identifier used to be the folder name. It no longer is, so that a
    /// folder can be called what the meeting is called while the identifier
    /// stays fixed for the speakers database. Absent on every meeting recorded
    /// before that change, and on a folder a person renamed in Finder, and in
    /// both cases Pipit leaves the folder alone.
    public var directoryName: String?
    /// Set when the user turned down the generated title for this meeting, so
    /// the offer is never made again.
    ///
    /// A flag rather than clearing `titles.ai`, because the generated title is
    /// still the fallback if the user later clears a title of their own.
    public var generatedTitleDeclined: Bool?
    public var source: MeetingSource
    public var provider: MeetingProvider
    public var createdAt: Date
    public var startedAt: Date
    public var endedAt: Date?
    public var durationSeconds: Double
    public var titles: TitleCandidates
    public var descriptionText: String?
    public var providerMeetingID: String?
    public var meetingURL: String?
    public var browser: BrowserKind?
    public var applicationBundleID: String?
    public var windowTitle: String?
    public var calendar: CalendarLink?
    public var participants: [Participant]
    public var processing: ProcessingStatus
    public var runs: [RecordingRun]
    /// Meetings folded into this one after the fact. Their directories stay intact.
    public var absorbedMeetingIDs: [String]
    /// Set on the meeting that was folded into another.
    public var mergedIntoMeetingID: String?
    /// An earlier meeting this one might be a continuation of. Recorded rather
    /// than acted on: an uncertain match is offered to the user, never guessed.
    public var possibleContinuationOf: String?
    public var possibleContinuationReason: String?
    /// Set on the first recording of a conversation whose summary was written
    /// before the conversation last changed, by linking or separating
    /// recordings, and cleared when a summary is written from all of them. Kept
    /// on disk so a rewrite that could not run, for want of a key or because the
    /// app quit, is still owed at the next launch.
    public var summaryNeedsRewrite: Bool?
    /// Set when a rewrite failed in a way that asking again will not fix, such
    /// as a rejected key or a refused request, so launches stop trying. The
    /// notice and its button stay; a new ask or a change of recordings clears it.
    public var summaryRewriteGivenUp: Bool?
    /// Set on the first recording when its summary was written from every
    /// recording of the conversation, and cleared when the recordings change.
    /// The launch pass marks joined conversations that lack it.
    public var summaryCoversParts: Bool?
    /// Original filename for an imported recording, preserved verbatim.
    public var importedOriginalFilename: String?
    /// Where an imported recording's `startedAt` came from. Absent on captured
    /// meetings, whose start is the moment capture began, and on imports made
    /// before the file's own timestamp was read.
    public var recordedDateSource: RecordedDateSource?
    /// Whether the user confirmed a provisionally recorded unknown call.
    public var provisionalDecision: ProvisionalDecision?
    public var captureWarnings: [String]
    /// Another browser tab was audible during the meeting, so the remote track may
    /// contain audio that was not part of the call.
    public var hadOtherAudibleTabs: Bool
    /// Set once the PCM segments have been transcoded to verified archive files
    /// and deleted. Nil while the segments are still the source representation.
    public var audioArchive: AudioArchive?
    /// Set just before the separate tracks and the raw model output are deleted,
    /// once the time Settings keeps them for is over. From then on
    /// `recording.m4a` is the only audio, so nothing that reads a track can run:
    /// Remove Echo, re-analysing speakers, rebuilding the transcript.
    public var diagnosticFilesRemovedAt: Date?
    /// Set once the microphone has been cleaned and the result was worth
    /// keeping. Nil on every meeting the cleaner bypassed, skipped or has not
    /// reached, and on every meeting recorded before the cleaner existed.
    public var cleanedMic: CleanedMicrophone?
    /// What the cleaner decided. Written whatever the answer, and what stops it
    /// running a second time.
    public var cleaningOutcome: CleaningOutcome?
    /// Set while the user's microphone is being cleaned and transcribed again,
    /// and holding when they asked.
    ///
    /// The marker is what makes that redo resumable. The meeting is moved back
    /// to the transcription stage for the length of it, and a stage that is
    /// interrupted is picked up at launch like any other. Without a marker the
    /// resumed stage would be a first transcription, which also redoes the call
    /// audio. Cleared in the same write that marks the meeting complete again.
    public var microphoneRedoRequestedAt: Date?
    /// When the user took this meeting out of the list. Every file it holds
    /// stays where it is. Archiving changes which list a meeting is in and
    /// nothing else.
    public var archivedAt: Date?
    /// When this meeting was last cut to a range. A trimmed meeting keeps its
    /// place: processing it again does not file it by rules written since.
    public var trimmedAt: Date?
    /// The folder this meeting is filed in, which is also the directory holding
    /// it. Nil for a meeting still under `Meetings/YYYY/MM`. The path is the
    /// truth and this is the record of it, so a folder renamed in Finder is
    /// noticed the same way a meeting folder renamed in Finder is.
    public var folderName: String?
    /// Set when the user turned down the offered folder, so the bar is never
    /// shown for this meeting again. The same shape as `generatedTitleDeclined`,
    /// and for the same reason: the suggestion stays on disk as evidence.
    public var folderSuggestionDeclined: Bool?
    /// Folders the user has taken this meeting out of. Never offered again,
    /// because being moved out is a clearer answer than any rule.
    public var removedFromFolders: [String]?

    public enum ProvisionalDecision: String, Codable, Sendable {
        case pending
        case kept
        case discarded
    }

    public init(
        id: String,
        source: MeetingSource,
        provider: MeetingProvider,
        createdAt: Date,
        startedAt: Date,
        titles: TitleCandidates,
        schemaVersion: Int = MeetingMetadata.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.directoryName = nil
        self.generatedTitleDeclined = nil
        self.source = source
        self.provider = provider
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.endedAt = nil
        self.durationSeconds = 0
        self.titles = titles
        self.descriptionText = nil
        self.providerMeetingID = nil
        self.meetingURL = nil
        self.browser = nil
        self.applicationBundleID = nil
        self.windowTitle = nil
        self.calendar = nil
        self.participants = []
        self.processing = ProcessingStatus()
        self.runs = []
        self.absorbedMeetingIDs = []
        self.mergedIntoMeetingID = nil
        self.possibleContinuationOf = nil
        self.possibleContinuationReason = nil
        self.importedOriginalFilename = nil
        self.recordedDateSource = nil
        self.provisionalDecision = nil
        self.captureWarnings = []
        self.hadOtherAudibleTabs = false
        self.audioArchive = nil
        self.diagnosticFilesRemovedAt = nil
        self.cleanedMic = nil
        self.cleaningOutcome = nil
        self.microphoneRedoRequestedAt = nil
        self.archivedAt = nil
        self.trimmedAt = nil
        self.folderName = nil
        self.folderSuggestionDeclined = nil
        self.removedFromFolders = nil
    }

    /// Ends the last run where it is still open.
    ///
    /// `recordedSeconds` is the whole recording so far. The run gets what the
    /// runs before it do not hold, so the runs always add up to the recording.
    /// A sum of each run's longer track would not: the longer track can differ
    /// from run to run, and the recording's length is that of one track.
    public mutating func closeLastRun(at end: Date, recordedSeconds: Double, reason: String) {
        guard let index = runs.indices.last, runs[index].endedAt == nil else { return }
        let earlier = runs[..<index].reduce(0) { $0 + $1.durationSeconds }
        runs[index].endedAt = end
        runs[index].durationSeconds = max(recordedSeconds - earlier, 0)
        runs[index].endReason = reason
    }

    public var displayTitle: String { titles.resolved }

    public var isArchived: Bool { archivedAt != nil }

    /// The generated title to offer the user, or nil when there is nothing to
    /// ask about. Declining once settles it for good.
    public var titleSuggestion: String? {
        generatedTitleDeclined == true ? nil : titles.unusedGeneratedTitle
    }

    public var isProcessingComplete: Bool { processing.state == .complete }

    /// Whether the microphone can be cleaned and transcribed again: a finished
    /// meeting with a microphone track of its own and call audio recorded apart
    /// from it. An in-person or imported recording has one track holding
    /// everyone, so there is no call audio to take out of it. Whether the call audio
    /// was actually recorded is a fact about the files and is checked against
    /// them when the action runs.
    public var canRedoMicrophone: Bool {
        source.micTrackIsLocalUser && processing.state == .complete && diagnosticFilesRemovedAt == nil
    }

    /// How this meeting is named in the log.
    ///
    /// The identifier ends in a slug of the title, and titles come from window
    /// titles and calendar entries, which are meeting content. This is the same
    /// identifier built with no title, so it is the timestamp and the source and
    /// nothing a person said. Built by `MeetingArchiveLayout.meetingID` so the
    /// two forms cannot drift apart.
    public var logIdentifier: String {
        MeetingArchiveLayout.meetingID(startedAt: startedAt, source: source, title: nil)
    }

    /// Whether this meeting may be offered a folder at all. One offer per
    /// meeting for its whole life, and none once it is already filed.
    public var acceptsFolderSuggestion: Bool {
        folderSuggestionDeclined != true && folderName == nil
    }
}
