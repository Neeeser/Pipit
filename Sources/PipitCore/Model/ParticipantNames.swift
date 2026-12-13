import Foundation

/// Merges the names a meeting's sources give for the people in it into one
/// list, so each person is listed once and under the name they go by.
///
/// The sources disagree on form. A company directory hands the calendar
/// `Ashby, Rowan - Contractor`, the same invitation can list that person again
/// by email address alone, and the meeting client shows `Rowan Ashby`. Listed
/// as they came, one person was three participants, and the name picker
/// offered all three.
public enum ParticipantNames {
    /// A calendar attendee's name as people say it: `Last, First` turned
    /// around, and the directory's note after it (` - Contractor`,
    /// ` (External)`) taken off. A name whose comma sets off a suffix
    /// (`Teo Park, PhD`) is not a `Last, First` name and is left as it is, as
    /// is anything else, an email address included, apart from trimming.
    public static func displayName(calendar raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("@") else { return trimmed }
        let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return trimmed }
        let last = parts[0].trimmingCharacters(in: .whitespaces)
        var first = parts[1].trimmingCharacters(in: .whitespaces)
        if let note = first.range(of: #"\s+-\s+.*$|\s*\(.*\)$"#, options: .regularExpression) {
            first = String(first[..<note.lowerBound])
        }
        guard !last.isEmpty, !first.isEmpty, !isSuffix(first) else { return trimmed }
        return "\(first) \(last)"
    }

    /// Whether two names given for people in a meeting are the same person's,
    /// whichever source each came from: `Ashby, Rowan - Contractor`,
    /// `Rowan Ashby` and `rowan  ashby` are one person.
    public static func samePerson(_ one: String, _ other: String) -> Bool {
        key(one) == key(other)
    }

    /// A name reduced to the form `samePerson` compares, for callers that
    /// compare whole sets of names.
    public static func matchKey(_ name: String) -> String { key(name) }

    /// The people with the calendar's attendees added, each under
    /// `displayName(calendar:)`, leaving out anyone already listed. An
    /// attendee known only by email address is left out when a listed name
    /// spells out its local part (`rowan.ashby@` beside Rowan Ashby).
    public static func adding(calendarAttendees: [String], to participants: [Participant]) -> [Participant] {
        let names = calendarAttendees.map(displayName(calendar:))
        var merged = participants
        for name in names where !name.isEmpty && !name.contains("@") {
            if !merged.contains(where: { key($0.displayName) == key(name) }) {
                merged.append(Participant(displayName: name, origin: .calendar))
            }
        }
        for name in names where name.contains("@") {
            let spelled = emailNameKey(name)
            let known = merged.contains { participant in
                key(participant.displayName) == key(name)
                    || (spelled != nil && emailNameKey(participant.displayName) == spelled)
                    || (spelled != nil && nameTokens(participant.displayName) == spelled)
            }
            if !known { merged.append(Participant(displayName: name, origin: .calendar)) }
        }
        return merged
    }

    /// The people with the meeting client's roster added, leaving out the
    /// local user, interface text read as a name, and anyone already listed.
    ///
    /// The roster is the one source that lists everyone who was in the call
    /// under the name the call showed. On Zoom's web client it is also the
    /// only one, because Zoom draws who is talking as pixels and so no turns
    /// tie a roster name to a voice. Listing the names gives the name matcher
    /// its hints and puts anyone already in the People directory first when
    /// naming a speaker.
    public static func adding(roster sensors: RawSensors?, to participants: [Participant]) -> [Participant] {
        guard let sensors else { return participants }
        var merged = participants
        for person in sensors.participants where !person.isSelf {
            // Kept in the form the call showed, which is also the form speaker
            // chips take their names in. A row with no letters is a dial-in's
            // phone number, not a name.
            guard let name = person.personName?.trimmingCharacters(in: .whitespacesAndNewlines),
                name.contains(where: \.isLetter)
            else { continue }
            if !merged.contains(where: { key($0.displayName) == key(name) }) {
                merged.append(Participant(displayName: name, origin: .browser))
            }
        }
        return merged
    }

    /// Compared in the order people say the name, and without case, accents,
    /// or extra spaces, so `Calloway, Inés` and `ines  calloway` are one person.
    /// Both sides of every comparison go through this, so a name stored before
    /// names were turned around still matches its new form.
    private static func key(_ name: String) -> String {
        displayName(calendar: name)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Generational suffixes, degrees and credentials that follow a full name
    /// after a comma.
    private static let suffixes: Set<String> = [
        "jr", "sr", "ii", "iii", "iv", "phd", "md", "dds", "jd", "esq", "mba", "cpa", "rn", "cfa", "pmp",
    ]

    private static func isSuffix(_ text: String) -> Bool {
        let word = text.lowercased().filter(\.isLetter)
        return suffixes.contains(word)
    }

    /// The words of a name, folded, in order.
    private static func nameTokens(_ name: String) -> [String]? {
        let tokens = key(name).split(whereSeparator: { !$0.isLetter }).map(String.init)
        return tokens.count >= 2 ? tokens : nil
    }

    /// The words an address's local part spells, when it spells at least two:
    /// `rowan.ashby@` gives `rowan ashby`, and `rowan@` gives nothing, since one
    /// word is not enough to say whose address it is.
    private static func emailNameKey(_ address: String) -> [String]? {
        guard let at = address.firstIndex(of: "@") else { return nil }
        return nameTokens(String(address[..<at]))
    }
}
