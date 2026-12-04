import Foundation

/// One speaker of a meeting, as much as the meeting's own files know.
///
/// Read from `speakers.map.json` rather than from the identity store, because
/// the sidebar draws this for every meeting in the archive and the store is one
/// database query per meeting. The identifier is here so the same person keeps
/// the same colour as in the People window.
public struct MeetingRowSpeaker: Sendable, Equatable, Identifiable {
    public var key: String
    /// nil for a cluster nobody has named.
    public var displayName: String?
    public var identityID: IdentityID?
    /// The meeting client's own identifier for the person, where the assignment
    /// carries one. Kept so the row can tell one person's several clusters
    /// apart from several people.
    public var participantID: String?

    public var id: String { key }

    public var isNamed: Bool { !(displayName ?? "").isEmpty }

    public init(
        key: String, displayName: String?, identityID: IdentityID?,
        participantID: String? = nil
    ) {
        self.key = key
        self.displayName = displayName
        self.identityID = identityID
        self.participantID = participantID
    }
}

/// One row of the meetings list: the summary, who was in it, and the text a
/// search can match.
public struct MeetingRow: Sendable, Equatable, Identifiable {
    public var summary: MeetingSummary
    public var speakers: [MeetingRowSpeaker]
    /// The user's own notes, which are searched alongside the title.
    public var notes: String
    /// The folder this meeting was offered, when it was offered one and has
    /// neither taken it nor turned it down. Carried on the row rather than read
    /// where it is drawn: the pane and the folder list both ask for it, and a
    /// file read per row per redraw is a scroll that stutters.
    public var folderSuggestion: FolderSuggestion?

    public var id: String { summary.id }
    public var title: String { summary.title }
    public var startedAt: Date { summary.startedAt }
    public var namedSpeakers: [MeetingRowSpeaker] { speakers.filter(\.isNamed) }
    public var unnamedCount: Int { speakers.count { !$0.isNamed } }
    /// Whether there is something here for a person to do.
    ///
    /// An interrupted run only counts while processing has not finished.
    /// `wasInterrupted` is also true for a call that dropped and was rejoined,
    /// and that never clears, so treating it as attention on its own filed every
    /// rejoined call under Needs attention forever with nothing to act on.
    public var needsAttention: Bool {
        summary.processingState == .failed
            || (summary.wasInterrupted && summary.processingState != .complete)
    }
    public var isProcessing: Bool {
        summary.processingState != .complete && summary.processingState != .failed
    }
    public var isArchived: Bool { summary.isArchived }

    /// The folder this meeting is filed in, from where it sits on disk.
    public var folderName: String? { summary.folderName }

    public init(
        summary: MeetingSummary, speakers: [MeetingRowSpeaker], notes: String,
        folderSuggestion: FolderSuggestion? = nil
    ) {
        self.summary = summary
        self.speakers = speakers
        self.notes = notes
        self.folderSuggestion = folderSuggestion
    }
}

/// Which rows the meetings list is showing.
public enum MeetingsFilter: String, Sendable, CaseIterable, Identifiable {
    case all
    /// Meetings still holding a voice nobody has named. This is the filter that
    /// turns "somewhere in the archive" into a short list of work.
    case unnamed
    /// Processing failed, or the recording was interrupted.
    case needsAttention
    /// Meetings the user took out of the list. Every file is still on disk, and
    /// this is where they are put back from.
    case archived

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: "All meetings"
        case .unnamed: "Unnamed speakers"
        case .needsAttention: "Needs attention"
        case .archived: "Archived"
        }
    }

    /// An archived meeting is in one list and one list only. Leaving it under
    /// All would make archiving a badge rather than a way to put a recording
    /// down, and leaving it under Attention would keep a failed run that the
    /// user has already dismissed in front of them.
    public func admits(_ row: MeetingRow) -> Bool {
        switch self {
        case .archived: row.isArchived
        case .all: !row.isArchived
        case .unnamed: !row.isArchived && row.unnamedCount > 0
        case .needsAttention: !row.isArchived && row.needsAttention
        }
    }
}

/// How the meetings list is split under headings. Chosen in the sidebar and in
/// General settings, and saved with the settings.
public enum MeetingsGrouping: String, Codable, Sendable, CaseIterable, Identifiable {
    /// A heading per day for the past week, per week for the past month, then
    /// per month: the most detail where most lookups land.
    case automatic
    case day
    case week
    case month
    /// Meetings that share a title, such as a daily stand-up, under one heading.
    case meetingName

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .automatic: "Automatic"
        case .day: "Day"
        case .week: "Week"
        case .month: "Month"
        case .meetingName: "Meeting name"
        }
    }
}

/// How much of the date a row spells out, given what its heading already says.
///
/// Repeating the full date under a heading that names the day pushed the
/// duration off the end of the line.
public enum MeetingRowDate: Sendable, Equatable {
    /// The heading names the day.
    case time
    /// The heading names the week.
    case weekdayAndTime
    /// The heading names the month.
    case date
    /// The heading is not a date at all.
    case relativeDay
}

public struct MeetingsSection: Sendable, Equatable, Identifiable {
    public var title: String
    public var rows: [MeetingRow]
    public var rowDate: MeetingRowDate
    /// Apart from the title, because under meeting-name grouping a meeting can
    /// be titled the same as the heading for one-off meetings.
    public var id: String

    public init(title: String, rows: [MeetingRow], rowDate: MeetingRowDate = .date, id: String? = nil) {
        self.title = title
        self.rows = rows
        self.rowDate = rowDate
        self.id = id ?? title
    }
}

/// Turns the archive into what the sidebar draws.
///
/// Pure and outside the view, for the same reason the people directory's filter
/// is: at a few hundred meetings the grouping and the search are the difference
/// between a list and a scroll, and neither is worth discovering through a
/// window.
public enum MeetingsDirectoryFilter {
    /// Search matches what the user can see and what they wrote: the title,
    /// the kind of recording, the speaker names, their own notes and, once the
    /// index has been built, every word of the transcript. The kind is in there
    /// because the row draws it as an icon, and "zoom" is a thing a person
    /// remembers about a meeting they are looking for.
    ///
    /// The transcript text is passed in rather than read here. Reading a
    /// hundred transcripts is file work, and this runs on every keystroke.
    public static func matches(
        _ row: MeetingRow, query: String, transcript: String? = nil
    ) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return true }
        var haystack = [
            row.title, row.notes, row.summary.source.displayName,
            row.summary.source.listName,
        ]
        haystack.append(contentsOf: row.speakers.compactMap(\.displayName))
        if haystack.contains(where: { $0.lowercased().contains(needle) }) { return true }
        guard let transcript else { return false }
        return bytesContain(transcript, needle)
    }

    /// Whether `needle` occurs in `haystack`, compared as UTF-8 bytes.
    ///
    /// The transcript and the query are both lowercased already, so a byte
    /// search finds what a character search would. `String.contains` walks
    /// characters, and a word that occurs nowhere walked every transcript in
    /// the archive that way on each keystroke: measured at two thousand
    /// meetings, over half a second per key.
    static func bytesContain(_ haystack: String, _ needle: String) -> Bool {
        var haystack = haystack
        var needle = needle
        return haystack.withUTF8 { hay in
            needle.withUTF8 { word in
                guard !word.isEmpty else { return true }
                guard let hayStart = hay.baseAddress, let wordStart = word.baseAddress,
                    word.count <= hay.count
                else { return false }
                return memmem(hayStart, hay.count, wordStart, word.count) != nil
            }
        }
    }

    /// Whether this row came from the source being held. A nil source holds
    /// everything, which is the list with no filter taken.
    ///
    /// Apart from `matches` because it is a different question. The query asks
    /// what a meeting is about, and this asks where it came from, and a row has
    /// to answer both.
    public static func admits(_ row: MeetingRow, source: MeetingSource?) -> Bool {
        guard let source else { return true }
        return row.summary.source == source
    }

    /// The source a query names, offered above the list while somebody types.
    ///
    /// A whole name beats a word inside another name, so "m" offers Manual
    /// recording rather than Google Meet. Words count at all because "huddle"
    /// and "meet" are what people call these, not "Slack Huddle" and
    /// "Google Meet".
    public static func suggestedSource(for query: String) -> MeetingSource? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        func names(_ source: MeetingSource) -> [String] {
            [source.displayName.lowercased(), source.listName.lowercased()]
        }
        if let whole = MeetingSource.allCases.first(where: {
            names($0).contains { $0.hasPrefix(needle) }
        }) {
            return whole
        }
        return MeetingSource.allCases.first { source in
            names(source).contains { name in
                name.split(separator: " ").contains { $0.hasPrefix(needle) }
            }
        }
    }

    /// The source to offer above the list, or nothing.
    ///
    /// Three reasons there is nothing to offer, and all of them cost the user
    /// their typed words if the offer is taken anyway. Over a list of folders
    /// the query means folder names. With a source already held the offer
    /// narrows to what is showing. A source the archive holds none of empties
    /// the list, and the menu already leaves those out.
    public static func offeredSource(
        for query: String,
        held: MeetingSource?,
        counts: [MeetingSource: Int],
        listingFolders: Bool
    ) -> MeetingSource? {
        guard !listingFolders, held == nil else { return nil }
        guard let suggested = suggestedSource(for: query) else { return nil }
        return (counts[suggested] ?? 0) > 0 ? suggested : nil
    }

    /// How many of these rows each source holds, for the source menu.
    ///
    /// A source with nothing in it is left out rather than listed as zero: the
    /// menu is there to say what the archive has, and eight rows of which five
    /// say nothing is a worse answer than three rows.
    public static func sourceCounts(_ rows: [MeetingRow]) -> [MeetingSource: Int] {
        rows.reduce(into: [:]) { counts, row in counts[row.summary.source, default: 0] += 1 }
    }

    /// The speakers of one meeting: one per cluster its transcript uses, named
    /// where the meeting's own speaker map names it.
    ///
    /// The clusters come from the transcript because the map only holds the
    /// ones that have a name. `assign` deletes an entry rather than storing a
    /// blank, so a meeting nobody has worked through has an empty map, and
    /// counting the unnamed from the map alone reported no work to do in
    /// exactly the meetings holding the most of it.
    ///
    /// A meeting with no transcript yet keeps whatever the map named, so a row
    /// never loses a face while processing runs. The words no diarization
    /// interval claimed are left out, the way the speaker strip leaves them
    /// out: they belong to no cluster and there is nobody to name.
    ///
    /// A cluster holding under half a second is left out for the same reason
    /// the strip leaves it out, unless the map already names it. The strip is
    /// where a name is given, so counting a cluster the strip refuses to draw
    /// put a meeting under Unnamed that offers nothing to name.
    /// `recordingIndex` qualifies the keys, because a cluster identifier names
    /// a speaker inside one recording and both halves of a rejoined call number
    /// theirs from zero. Without it the two halves' `remote-001_speaker_00`
    /// collided and one of them vanished from the row.
    public static func speakers(
        clusters: [TranscriptSpeaker], named: [MeetingRowSpeaker], recordingIndex: Int = 0
    ) -> [MeetingRowSpeaker] {
        let byKey = Dictionary(named.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        func qualified(_ key: String) -> String {
            recordingIndex == 0 ? key : "\(recordingIndex)/\(key)"
        }
        let keys =
            clusters
            .filter { !$0.key.hasSuffix(SpeakerLabel.unattributed) }
            .filter { $0.isAudible || byKey[$0.key] != nil }
            .map(\.key)
        guard !keys.isEmpty else {
            return onePerPerson(named, qualifiedBy: qualified)
        }
        return onePerPerson(
            keys.map { key in
                let speaker = byKey[key]
                return MeetingRowSpeaker(
                    key: key,
                    displayName: speaker?.displayName,
                    identityID: speaker?.identityID,
                    participantID: speaker?.participantID
                )
            },
            qualifiedBy: qualified
        )
    }

    /// One face per person rather than one per diarization cluster.
    ///
    /// The same rule the speaker strip collapses by. The diarizer splits a voice
    /// into several clusters and the meeting client names each of them, so a
    /// call with one other person in it drew that person's face three times.
    /// The named member of a group leads it, because a face with a name on it
    /// says more than a grey circle standing for the same voice.
    ///
    /// Grouped on the recording's own keys and qualified afterwards. A sensor
    /// key carries the participant identifier in the key itself, and the
    /// qualifying prefix hides it.
    private static func onePerPerson(
        _ speakers: [MeetingRowSpeaker], qualifiedBy qualified: (String) -> String
    ) -> [MeetingRowSpeaker] {
        let byKey = Dictionary(
            speakers.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let groups = SpeakerGrouping.groups(
            speakers.map {
                SpeakerGroupMember(
                    key: $0.key, displayName: $0.displayName, identityID: $0.identityID,
                    participantID: $0.participantID
                )
            })
        return groups.compactMap { group -> MeetingRowSpeaker? in
            let members = group.compactMap { byKey[$0.key] }
            guard var leader = members.first(where: \.isNamed) ?? members.first else { return nil }
            leader.key = qualified(leader.key)
            return leader
        }
    }

    /// What a finished read of the transcripts may put into the index.
    ///
    /// A read that was in flight when a rewrite landed holds the words as they
    /// were before it. Merging those back, with the meeting marked as covered,
    /// left search answering from the old transcript for the life of the
    /// window, because nothing asks for a meeting the index believes it holds.
    /// The meetings dropped while the read ran are therefore left out of both.
    public static func admissible(
        read: [String: String], droppedWhileReading: Set<String>
    ) -> [String: String] {
        read.filter { !droppedWhileReading.contains($0.key) }
    }

    /// Newest first, under the headings `grouping` asks for.
    ///
    /// By when unless the person chose otherwise, because the question a
    /// person arrives with is "the call about the audio SDK, some time in July".
    public static func sections(
        _ rows: [MeetingRow],
        filter: MeetingsFilter = .all,
        source: MeetingSource? = nil,
        query: String = "",
        transcripts: [String: String] = [:],
        grouping: MeetingsGrouping = .automatic,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [MeetingsSection] {
        let visible =
            rows
            .filter {
                filter.admits($0) && admits($0, source: source)
                    && matches($0, query: query, transcript: transcripts[$0.id])
            }
            .sorted { $0.startedAt > $1.startedAt }

        if grouping == .meetingName { return sectionsByName(visible) }

        // One set of formatters for the whole grouping. Building one costs
        // about 0.13 ms, and search regroups every meeting in the archive on
        // every keystroke: 500 meetings spread over two years spent 69 ms of
        // the main actor per keystroke building 500 of these.
        let headings = DateHeadings(now: now, calendar: calendar)
        var sections: [MeetingsSection] = []
        for row in visible {
            let heading = headings.heading(for: row.startedAt, grouping: grouping)
            if sections.last?.title == heading.title {
                sections[sections.count - 1].rows.append(row)
            } else {
                sections.append(MeetingsSection(title: heading.title, rows: [row], rowDate: heading.rowDate))
            }
        }
        return sections
    }

    static let oneOffHeading = "Other meetings"

    /// A heading per title shared by two or more meetings, ordered by each
    /// one's newest meeting, then every meeting that happened once.
    ///
    /// Titles are compared without case or surrounding space, since a person
    /// renaming a meeting types the same title slightly differently.
    private static func sectionsByName(_ newestFirst: [MeetingRow]) -> [MeetingsSection] {
        func key(_ row: MeetingRow) -> String {
            row.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        var counts: [String: Int] = [:]
        for row in newestFirst { counts[key(row), default: 0] += 1 }
        var sections: [MeetingsSection] = []
        var index: [String: Int] = [:]
        var oneOffs: [MeetingRow] = []
        for row in newestFirst {
            let title = key(row)
            guard !title.isEmpty, (counts[title] ?? 0) > 1 else {
                oneOffs.append(row)
                continue
            }
            if let at = index[title] {
                sections[at].rows.append(row)
            } else {
                index[title] = sections.count
                sections.append(
                    MeetingsSection(
                        title: row.title.trimmingCharacters(in: .whitespacesAndNewlines),
                        rows: [row], rowDate: .relativeDay, id: "title:\(title)"
                    )
                )
            }
        }
        if !oneOffs.isEmpty {
            sections.append(
                MeetingsSection(title: oneOffHeading, rows: oneOffs, rowDate: .relativeDay, id: "one-off")
            )
        }
        return sections
    }

    /// The heading a meeting belongs under.
    ///
    /// A date in the future gets today's heading rather than one of its own: an
    /// imported file whose device clock ran ahead should not open a section
    /// above today.
    public static func sectionTitle(
        for date: Date, now: Date, calendar: Calendar = .current
    ) -> String {
        DateHeadings(now: now, calendar: calendar).heading(for: date, grouping: .month).title
    }
}

/// The date headings for one grouping pass, with the formatters built once.
///
/// Dates are read against `now` rather than through `isDateInToday`, which
/// reads the system clock and would ignore the date it was handed.
private struct DateHeadings {
    let now: Date
    let calendar: Calendar
    let today: Date
    let thisWeek: Date?
    let lastWeek: Date?
    let months: DateFormatter
    let days: DateFormatter
    let daysInOtherYears: DateFormatter
    let weeks: DateIntervalFormatter
    let weeksInOtherYears: DateIntervalFormatter

    /// How far back the automatic grouping keeps a heading per day, and then
    /// a heading per week.
    static let automaticDays = 7
    static let automaticWeekDays = 28

    init(now: Date, calendar: Calendar) {
        self.now = now
        self.calendar = calendar
        today = calendar.startOfDay(for: now)
        thisWeek = calendar.dateInterval(of: .weekOfYear, for: now)?.start
        lastWeek = thisWeek.flatMap { calendar.date(byAdding: .weekOfYear, value: -1, to: $0) }
        // In the reader's own language and order.
        let locale = calendar.locale ?? Locale.current
        func formatter(_ template: String) -> DateFormatter {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.setLocalizedDateFormatFromTemplate(template)
            return formatter
        }
        func interval(_ template: String) -> DateIntervalFormatter {
            let formatter = DateIntervalFormatter()
            formatter.locale = locale
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.dateTemplate = template
            return formatter
        }
        months = formatter("MMMM yyyy")
        days = formatter("EEEEMMMd")
        daysInOtherYears = formatter("EEEEMMMdyyyy")
        weeks = interval("MMMd")
        weeksInOtherYears = interval("yMMMd")
    }

    func heading(for date: Date, grouping: MeetingsGrouping) -> (title: String, rowDate: MeetingRowDate) {
        let daysAgo =
            date > now ? 0 : calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: today).day ?? 0
        switch grouping {
        case .day:
            return (day(date, daysAgo: daysAgo), .time)
        case .week:
            return (week(date), .weekdayAndTime)
        case .month, .meetingName:
            return month(date, daysAgo: daysAgo)
        case .automatic:
            if daysAgo < Self.automaticDays { return (day(date, daysAgo: daysAgo), .time) }
            if daysAgo < Self.automaticWeekDays { return (week(date), .weekdayAndTime) }
            return month(date, daysAgo: daysAgo)
        }
    }

    private func day(_ date: Date, daysAgo: Int) -> String {
        if daysAgo <= 0 { return "Today" }
        if daysAgo == 1 { return "Yesterday" }
        return calendar.isDate(date, equalTo: now, toGranularity: .year)
            ? days.string(from: date) : daysInOtherYears.string(from: date)
    }

    private func week(_ date: Date) -> String {
        guard let interval = calendar.dateInterval(of: .weekOfYear, for: date) else {
            return months.string(from: date)
        }
        if date > now || interval.start == thisWeek { return "This week" }
        if interval.start == lastWeek { return "Last week" }
        // The interval ends at the first moment of the next week, which would
        // print as the following Sunday.
        let shown = DateInterval(start: interval.start, end: interval.end.addingTimeInterval(-1))
        let formatter =
            calendar.isDate(interval.start, equalTo: now, toGranularity: .year) ? weeks : weeksInOtherYears
        return formatter.string(from: shown) ?? months.string(from: date)
    }

    private func month(_ date: Date, daysAgo: Int) -> (title: String, rowDate: MeetingRowDate) {
        if daysAgo <= 1 { return (day(date, daysAgo: daysAgo), .time) }
        if calendar.isDate(date, equalTo: now, toGranularity: .month) { return ("Earlier this month", .date) }
        return (months.string(from: date), .date)
    }
}
