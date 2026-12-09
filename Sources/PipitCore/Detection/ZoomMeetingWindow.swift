import Foundation

/// Reads Zoom's meeting window from its accessibility tree.
///
/// Zoom 7.2 keeps one window, identified `zm.meeting.window.main`, through the
/// whole join: the preview with a Join button, the waiting room, and the
/// meeting. Only the meeting has participant tiles. A tile is a tab group
/// holding a picture and a button named after the person, with the person's
/// audio state in the group's description ("Name, Computer audio muted, Video
/// off"). The meeting controls (`leave`, `participant`) are present only while
/// Zoom shows them, which by default is while the pointer is over the window,
/// so the tiles are the signal and the controls a second one.
public enum ZoomMeetingWindow {
    public static let identifier = "zm.meeting.window.main"
    /// Controls that exist only inside a meeting.
    static let meetingControlIdentifiers: Set<String> = ["leave", "participant"]
    /// Zoom's own titles for the window, which are not a meeting's name.
    static let genericTitles: Set<String> = ["Zoom Meeting", "Zoom Workplace", "Zoom"]

    /// Reads the observation from the app's windows.
    public static func observe(windows: [AccessibilityNode]) -> MeetingWindowObservation {
        guard let window = windows.first(where: { $0.identifier == identifier }) else { return .noWindow }
        var tiles: [MeetingWindowTile] = []
        var hasMeetingControl = false
        var firstText: String?
        visit(window) { node in
            if meetingControlIdentifiers.contains(node.identifier) { hasMeetingControl = true }
            if firstText == nil, node.role == "AXStaticText", !node.value.isEmpty { firstText = node.value }
            guard let tile = tile(from: node) else { return true }
            if !tiles.contains(where: { $0.displayName == tile.displayName }) { tiles.append(tile) }
            return false
        }
        let isInMeeting = !tiles.isEmpty || hasMeetingControl
        // Outside the meeting the window's title, or in the waiting room its
        // first line of text, is the meeting's name. Inside, the title is
        // Zoom's own, sometimes followed by the plan's time limit.
        let topic = isInMeeting ? nil : name(window.title) ?? firstText.flatMap(name)
        return MeetingWindowObservation(
            hasMeetingWindow: true, isInMeeting: isInMeeting, topic: topic, tiles: tiles
        )
    }

    /// A participant tile: a tab group whose own children are a picture and a
    /// button that names the person. Speaker view and gallery view both draw
    /// tiles this way; the groups that hold tiles have neither child.
    static func tile(from node: AccessibilityNode) -> MeetingWindowTile? {
        guard node.role == "AXTabGroup",
            node.children.contains(where: { $0.role == "AXImage" }),
            let button = node.children.first(where: { $0.role == "AXButton" })
        else { return nil }
        let displayName = button.description.trimmingCharacters(in: .whitespaces)
        guard !displayName.isEmpty else { return nil }
        return MeetingWindowTile(
            id: participantID(displayName), displayName: displayName,
            isMuted: isMuted(tileDescription: node.description)
        )
    }

    /// The identifier the browser add-on gives a Zoom participant it knows only
    /// by name.
    static func participantID(_ displayName: String) -> String { "zoom-name:\(displayName.lowercased())" }

    /// The audio state in a tile's description, read only where it is said in
    /// so many words. "Computer audio muted" and "Phone audio unmuted" are
    /// Zoom's; anything else, a translation included, says nothing.
    static func isMuted(tileDescription: String) -> Bool? {
        let parts = tileDescription.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        for part in parts.dropFirst() where part.hasSuffix(" audio muted") || part == "muted" {
            return true
        }
        for part in parts.dropFirst() where part.hasSuffix(" audio unmuted") || part == "unmuted" {
            return false
        }
        return nil
    }

    private static func name(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        // The free plan adds its time limit to Zoom's own title: "Zoom Meeting
        // 40-minutes".
        guard !trimmed.isEmpty, !genericTitles.contains(trimmed), !trimmed.hasPrefix("Zoom Meeting ") else {
            return nil
        }
        return trimmed
    }

    /// Depth-first, with `body` returning false to skip a node's children.
    private static func visit(_ node: AccessibilityNode, _ body: (AccessibilityNode) -> Bool) {
        guard body(node) else { return }
        for child in node.children { visit(child, body) }
    }
}
