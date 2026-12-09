import Foundation

/// Reads the Microsoft Teams desktop app's windows from their accessibility
/// trees.
///
/// Teams draws its interface in a web view, and its elements carry the page's
/// own `id` attributes, which name what they are in any language: the join
/// screen's button is `prejoin-join-button` and the meeting's leave button
/// `hangup-button`. The lobby keeps the join screen, with its button disabled,
/// until someone lets you in. So the leave button is the meeting, and either
/// button is a meeting window.
///
/// People are read from their tiles' labels, which are English-only: your own
/// tile is a picture labelled "Myself video, Name, Unmuted, Has context menu"
/// and everyone else's a menu item labelled "Name, Context menu is available".
/// Teams 26 marks who is speaking only in a page attribute that macOS
/// accessibility does not carry, so the desktop reading has no speaker.
public enum TeamsMeetingWindow {
    static let leaveButton = "hangup-button"
    static let joinButton = "prejoin-join-button"
    /// The parts of a Teams window title that name a Teams screen rather than
    /// a meeting.
    static let genericTitleParts: Set<String> = [
        "Microsoft Teams", "Microsoft Teams meeting", "Teams", "Meeting join", "Meeting compact view",
        "Meet", "Chat", "Calendar", "Activity", "People", "Calls", "Communities", "Copilot",
    ]
    /// What Teams appends to a name to say what kind of attendee it is.
    static let attendeeMarkers = [" (Guest)", " (Unverified)", " (External)"]
    /// The name Teams shows for a participant it cannot name, which says
    /// nothing about who they are.
    static let placeholderNames: Set<String> = ["Unknown user"]

    public static func observe(windows: [AccessibilityNode]) -> MeetingWindowObservation {
        var hasMeetingWindow = false
        var isInMeeting = false
        var topic: String?
        var tiles: [MeetingWindowTile] = []
        for window in windows {
            var hasLeave = false
            var hasJoin = false
            var windowTiles: [MeetingWindowTile] = []
            visit(window) { node in
                if node.domIdentifier == leaveButton { hasLeave = true }
                if node.domIdentifier == joinButton { hasJoin = true }
                if let tile = tile(from: node) { windowTiles.append(tile) }
            }
            guard hasLeave || hasJoin else { continue }
            // Chat and people menus in Teams' other windows carry the same
            // "Name, Context menu is available" labels, so only the window
            // holding the leave button names who is in the meeting.
            if hasLeave {
                for tile in windowTiles where !tiles.contains(where: { $0.id == tile.id }) { tiles.append(tile) }
            }
            hasMeetingWindow = true
            isInMeeting = isInMeeting || hasLeave
            if topic == nil { topic = meetingName(windowTitle: window.title) }
        }
        return MeetingWindowObservation(
            hasMeetingWindow: hasMeetingWindow, isInMeeting: isInMeeting, topic: topic,
            tiles: isInMeeting ? tiles : []
        )
    }

    /// The meeting's name in a window title such as
    /// "Meet | Weekly sync | Microsoft Teams": the first part that is not one
    /// of Teams' own.
    ///
    /// A signed-in app ends every title with the account, as in
    /// "Weekly sync | Personal | someone@example.com": the organization (or
    /// "Personal") and then the address. Both are cut before looking for the
    /// name, or a lobby title with no meeting name would yield "Personal".
    static func meetingName(windowTitle: String) -> String? {
        var parts = windowTitle.components(separatedBy: " | ").map { $0.trimmingCharacters(in: .whitespaces) }
        if let account = parts.firstIndex(where: looksLikeEmailAddress) {
            parts = Array(parts[..<max(account - 1, 0)])
        }
        return parts.first { !$0.isEmpty && !genericTitleParts.contains($0) }
    }

    /// A title part that is an account's address. A meeting named
    /// "Standup @ 10" holds an "@" too, but an address has no spaces and a
    /// dotted domain.
    static func looksLikeEmailAddress(_ part: String) -> Bool {
        let halves = part.split(separator: "@", omittingEmptySubsequences: false)
        return halves.count == 2 && !halves[0].isEmpty && halves[1].contains(".")
            && !halves[1].hasPrefix(".") && !halves[1].hasSuffix(".") && !part.contains(where: \.isWhitespace)
    }

    static func tile(from node: AccessibilityNode) -> MeetingWindowTile? {
        let parts = node.description.components(separatedBy: ", ")
        if node.role == "AXImage", parts.count >= 2, parts[0] == "Myself video" {
            guard let name = displayName(parts[1]) else { return nil }
            let muted: Bool? =
                parts.dropFirst(2).contains("Muted") ? true : parts.dropFirst(2).contains("Unmuted") ? false : nil
            return MeetingWindowTile(id: participantID(name), displayName: name, isMuted: muted, isSelf: true)
        }
        if node.role == "AXMenuItem", parts.count >= 2, parts.last == "Context menu is available" {
            guard let name = displayName(parts.dropLast().joined(separator: ", ")) else { return nil }
            return MeetingWindowTile(id: participantID(name), displayName: name, isMuted: nil)
        }
        return nil
    }

    /// A tile's name without Teams' attendee marker, or nil for a placeholder.
    static func displayName(_ raw: String) -> String? {
        var name = raw.trimmingCharacters(in: .whitespaces)
        for marker in attendeeMarkers where name.hasSuffix(marker) {
            name = String(name.dropLast(marker.count))
        }
        guard !name.isEmpty, !placeholderNames.contains(name) else { return nil }
        return name
    }

    /// The identifier the browser add-on gives the same person on Teams on
    /// the web, which knows people only by name too.
    static func participantID(_ displayName: String) -> String { "teams-name:\(displayName.lowercased())" }

    private static func visit(_ node: AccessibilityNode, _ body: (AccessibilityNode) -> Void) {
        body(node)
        for child in node.children { visit(child, body) }
    }
}
