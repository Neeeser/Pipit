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
    /// ` (External)`) taken off. Anything else, an email address included,
    /// comes back trimmed and otherwise as it was.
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
        guard !last.isEmpty, !first.isEmpty else { return trimmed }
        return "\(first) \(last)"
    }

    /// The people with the calendar's attendees added, each under
    /// `displayName(calendar:)`, leaving out anyone already listed. An
    /// attendee known only by email address is left out when a listed name
    /// spells out its local part (`rowan.ashby@` beside Rowan Ashby).
    public static func adding(calendarAttendees: [String], to participants: [Participant]) -> [Participant] {
        let names = calendarAttendees.map(displayName(calendar:))
        var merged = participants
        for name in names where !name.contains("@") {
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
    /// tie a roster name to a voice. Listing the names lets a person pick
    /// them when naming a speaker, and gives the name matcher its hints.
    public static func adding(roster sensors: RawSensors?, to participants: [Participant]) -> [Participant] {
        guard let sensors else { return participants }
        var merged = participants
        for person in sensors.participants where !person.isSelf {
            guard let name = person.personName.map(displayName(calendar:)) else { continue }
            if !merged.contains(where: { key($0.displayName) == key(name) }) {
                merged.append(Participant(displayName: name, origin: .browser))
            }
        }
        return merged
    }

    /// Compared without case, accents, or extra spaces, so `Inés  Calloway`
    /// and `ines calloway` are one person.
    private static func key(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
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
