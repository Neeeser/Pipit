import Foundation

/// One element of an accessibility tree, copied out of the app that owns it so
/// the reading can be tested without that app.
public struct AccessibilityNode: Sendable, Equatable {
    public var role: String
    public var identifier: String
    public var title: String
    public var description: String
    public var value: String
    public var children: [AccessibilityNode]

    public init(
        role: String, identifier: String = "", title: String = "", description: String = "",
        value: String = "", children: [AccessibilityNode] = []
    ) {
        self.role = role
        self.identifier = identifier
        self.title = title
        self.description = description
        self.value = value
        self.children = children
    }
}

/// One person's tile in a Zoom meeting.
public struct ZoomMeetingTile: Sendable, Equatable {
    public let displayName: String
    /// Nil where the tile's label does not say, as in a Zoom set to a language
    /// other than English.
    public let isMuted: Bool?

    public init(displayName: String, isMuted: Bool?) {
        self.displayName = displayName
        self.isMuted = isMuted
    }

    /// The identifier the browser add-on gives a Zoom participant it knows only
    /// by name, so a person keeps one identifier whichever Zoom they used.
    public var participantID: String { "zoom-name:\(displayName.lowercased())" }
}

/// One reading of the Zoom desktop app's meeting window.
public struct ZoomMeetingObservation: Sendable, Equatable {
    /// Zoom's meeting window is open, in any stage: the join preview, the
    /// waiting room or the meeting itself.
    public let hasMeetingWindow: Bool
    /// The window shows the meeting itself: participant tiles, or the controls
    /// only a meeting has.
    public let isInMeeting: Bool
    /// The meeting's name. Zoom shows it in the join preview and the waiting
    /// room, and titles the window "Zoom Meeting" once you are in.
    public let topic: String?
    public let tiles: [ZoomMeetingTile]
    /// Accessibility is not granted, so the window cannot be read and the
    /// detector has to go by audio.
    public let accessibilityUnavailable: Bool

    public init(
        hasMeetingWindow: Bool, isInMeeting: Bool, topic: String? = nil,
        tiles: [ZoomMeetingTile] = [], accessibilityUnavailable: Bool = false
    ) {
        self.hasMeetingWindow = hasMeetingWindow
        self.isInMeeting = isInMeeting
        self.topic = topic
        self.tiles = tiles
        self.accessibilityUnavailable = accessibilityUnavailable
    }

    public static let noWindow = ZoomMeetingObservation(hasMeetingWindow: false, isInMeeting: false)

    public static let unavailable = ZoomMeetingObservation(
        hasMeetingWindow: false, isInMeeting: false, accessibilityUnavailable: true
    )
}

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
    public static func observe(windows: [AccessibilityNode]) -> ZoomMeetingObservation {
        guard let window = windows.first(where: { $0.identifier == identifier }) else { return .noWindow }
        var tiles: [ZoomMeetingTile] = []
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
        return ZoomMeetingObservation(
            hasMeetingWindow: true, isInMeeting: isInMeeting, topic: topic, tiles: tiles
        )
    }

    /// A participant tile: a tab group whose own children are a picture and a
    /// button that names the person. Speaker view and gallery view both draw
    /// tiles this way; the groups that hold tiles have neither child.
    static func tile(from node: AccessibilityNode) -> ZoomMeetingTile? {
        guard node.role == "AXTabGroup",
            node.children.contains(where: { $0.role == "AXImage" }),
            let button = node.children.first(where: { $0.role == "AXButton" })
        else { return nil }
        let displayName = button.description.trimmingCharacters(in: .whitespaces)
        guard !displayName.isEmpty else { return nil }
        return ZoomMeetingTile(displayName: displayName, isMuted: isMuted(tileDescription: node.description))
    }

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

/// Decides whether the person is in a Zoom meeting in the desktop app.
///
/// Zoom holds the microphone and the speaker from the moment you click Join,
/// waiting room included, so audio alone would start the recording while
/// nobody has let you in yet. Joining therefore needs the meeting window to
/// show the meeting, and leaving is the meeting window closing, which Zoom
/// does within a second of the leave, releasing the microphone with it.
public struct ZoomMeetingDetector: Sendable {
    public enum State: String, Sendable, Equatable {
        case idle
        /// Zoom holds the microphone, or shows its meeting window, but not the
        /// meeting itself: the join preview or the waiting room.
        case candidate
        case joined
        /// The meeting is no longer seen, but not for long enough to end it.
        case leaving
    }

    public struct Configuration: Sendable, Equatable {
        /// How long the meeting, or the waiting room, can go unseen before it
        /// is over. One poll without the window is not enough: Zoom rebuilds it
        /// when the view changes and when you are let in, and a read can land
        /// in between.
        public var endGraceSeconds: Double
        /// Without accessibility, or with no meeting window Pipit can find, a
        /// candidate is promoted on two-way audio held this long. Zoom plays
        /// nothing in the waiting room, so the output is what separates it
        /// from the meeting.
        public var audioOnlyPromotionSeconds: Double
        /// Two-way audio held this long promotes a candidate even where the
        /// window reads as the preview or the waiting room. A Zoom update that
        /// changes the meeting's tiles would otherwise leave the call a
        /// candidate until it is dropped, and the generic detector no longer
        /// covers Zoom.
        public var windowFallbackPromotionSeconds: Double

        public init(
            endGraceSeconds: Double = 2.0, audioOnlyPromotionSeconds: Double = 8,
            windowFallbackPromotionSeconds: Double = 60
        ) {
            self.endGraceSeconds = endGraceSeconds
            self.audioOnlyPromotionSeconds = audioOnlyPromotionSeconds
            self.windowFallbackPromotionSeconds = windowFallbackPromotionSeconds
        }
    }

    public private(set) var state: State = .idle
    /// The meeting's name, from the preview or the waiting room, kept through
    /// the meeting. Nil when Zoom never showed it, as when the preview is
    /// turned off and nobody waits to be let in.
    public private(set) var topic: String?
    /// A candidate in which Zoom has held the microphone: the person clicked
    /// Join and is waiting to be let in, as opposed to looking at the preview.
    public private(set) var isWaiting = false

    private let configuration: Configuration
    private var unseenSince: Double?
    private var outputSince: Double?
    /// Joined on audio rather than on the window, so the meeting lasts while
    /// Zoom holds the microphone.
    public private(set) var joinedByAudio = false

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Feeds one poll.
    ///
    /// - Parameters:
    ///   - zoomHoldsMicrophone: a Zoom process has an input stream running.
    ///   - zoomProducesOutput: a Zoom process is playing audio.
    public mutating func update(
        observation: ZoomMeetingObservation, zoomHoldsMicrophone: Bool, zoomProducesOutput: Bool, at now: Double
    ) {
        // The first name seen is kept: a later window, such as another
        // meeting's preview opened while waiting, does not rename this one.
        if let topic = observation.topic, state == .idle || state == .candidate, self.topic == nil {
            self.topic = topic
        }
        outputSince = zoomProducesOutput ? (outputSince ?? now) : nil

        switch state {
        case .idle, .candidate:
            if observation.isInMeeting {
                join()
            } else if zoomHoldsMicrophone, let since = outputSince,
                now - since >= audioPromotionSeconds(for: observation)
            {
                join()
                joinedByAudio = true
            } else if zoomHoldsMicrophone || observation.hasMeetingWindow {
                state = .candidate
                unseenSince = nil
                if zoomHoldsMicrophone { isWaiting = true }
            } else if state == .candidate {
                // Being let in rebuilds the window, and for a moment Zoom shows
                // no meeting window and holds no microphone. Forgetting the
                // waiting room there would lose the meeting's name.
                let since = unseenSince ?? now
                unseenSince = since
                if now - since >= configuration.endGraceSeconds { reset() }
            }

        case .joined, .leaving:
            if stillInMeeting(observation, zoomHoldsMicrophone: zoomHoldsMicrophone) {
                state = .joined
                unseenSince = nil
                return
            }
            let since = unseenSince ?? now
            unseenSince = since
            state = .leaving
            if now - since >= configuration.endGraceSeconds { reset() }
        }
    }

    /// The meeting goes on while its window does. A window that stops showing
    /// tiles mid-meeting (a shared screen, minimal view) is still the meeting,
    /// and so is an unreadable one while Zoom keeps the microphone.
    private func stillInMeeting(_ observation: ZoomMeetingObservation, zoomHoldsMicrophone: Bool) -> Bool {
        if observation.accessibilityUnavailable || joinedByAudio { return zoomHoldsMicrophone }
        return observation.hasMeetingWindow
    }

    /// How long two-way audio has to last before it is the meeting: the short
    /// dwell where the window cannot say, the long one where it reads as a
    /// stage before the meeting.
    private func audioPromotionSeconds(for observation: ZoomMeetingObservation) -> Double {
        observation.accessibilityUnavailable || !observation.hasMeetingWindow
            ? configuration.audioOnlyPromotionSeconds : configuration.windowFallbackPromotionSeconds
    }

    private mutating func join() {
        state = .joined
        isWaiting = false
        unseenSince = nil
    }

    public mutating func reset() {
        state = .idle
        topic = nil
        isWaiting = false
        unseenSince = nil
        outputSince = nil
        joinedByAudio = false
    }
}
