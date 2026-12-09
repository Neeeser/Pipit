import Foundation

/// One element of an accessibility tree, copied out of the app that owns it so
/// the reading can be tested without that app.
public struct AccessibilityNode: Sendable, Equatable {
    public var role: String
    /// The app's own name for the element (`AXIdentifier`).
    public var identifier: String
    /// The page's `id` attribute, for an element of web content
    /// (`AXDOMIdentifier`).
    public var domIdentifier: String
    public var title: String
    public var description: String
    public var value: String
    public var children: [AccessibilityNode]

    public init(
        role: String, identifier: String = "", domIdentifier: String = "", title: String = "",
        description: String = "", value: String = "", children: [AccessibilityNode] = []
    ) {
        self.role = role
        self.identifier = identifier
        self.domIdentifier = domIdentifier
        self.title = title
        self.description = description
        self.value = value
        self.children = children
    }
}

/// One person a meeting app's window shows.
public struct MeetingWindowTile: Sendable, Equatable {
    /// The identifier the browser add-on gives the same person in the app's
    /// web version, so a person keeps one identifier whichever version they
    /// were heard in.
    public let id: String
    public let displayName: String
    /// Nil where the app's label does not say, as in an app set to a language
    /// other than English.
    public let isMuted: Bool?
    /// The app marks this tile as the local user's.
    public let isSelf: Bool

    public init(id: String, displayName: String, isMuted: Bool?, isSelf: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.isMuted = isMuted
        self.isSelf = isSelf
    }
}

/// One reading of a desktop meeting app's windows.
public struct MeetingWindowObservation: Sendable, Equatable {
    /// The app shows a meeting in any stage: the join screen, the waiting
    /// room or lobby, or the meeting itself.
    public let hasMeetingWindow: Bool
    /// The app shows the meeting itself, not a stage before it.
    public let isInMeeting: Bool
    /// The meeting's name, where the window shows one.
    public let topic: String?
    public let tiles: [MeetingWindowTile]
    /// Accessibility is not granted, so the window cannot be read and the
    /// detector has to go by audio.
    public let accessibilityUnavailable: Bool
    /// The app's window was there but its contents came back empty. Apps
    /// built on a web view do this now and then mid-meeting, so it says
    /// nothing either way.
    public let isUnreadable: Bool
    /// The window shows a stage before the meeting in so many words: Zoom's
    /// preview and waiting room have their own toolbar. Audio says nothing
    /// there, since Zoom runs the microphone and the speaker in both.
    public let isBeforeMeeting: Bool
    /// No meeting window was found, but the app's other windows read fine, so
    /// the app is showing something else, such as its settings, rather than a
    /// window Pipit cannot read.
    public let hasOtherReadableWindows: Bool

    public init(
        hasMeetingWindow: Bool, isInMeeting: Bool, topic: String? = nil, tiles: [MeetingWindowTile] = [],
        accessibilityUnavailable: Bool = false, isUnreadable: Bool = false, isBeforeMeeting: Bool = false,
        hasOtherReadableWindows: Bool = false
    ) {
        self.hasMeetingWindow = hasMeetingWindow
        self.isInMeeting = isInMeeting
        self.topic = topic
        self.tiles = tiles
        self.accessibilityUnavailable = accessibilityUnavailable
        self.isUnreadable = isUnreadable
        self.isBeforeMeeting = isBeforeMeeting
        self.hasOtherReadableWindows = hasOtherReadableWindows
    }

    public static let noWindow = MeetingWindowObservation(hasMeetingWindow: false, isInMeeting: false)

    public static let unavailable = MeetingWindowObservation(
        hasMeetingWindow: false, isInMeeting: false, accessibilityUnavailable: true
    )

    public static let unreadable = MeetingWindowObservation(
        hasMeetingWindow: false, isInMeeting: false, isUnreadable: true
    )
}

/// Decides whether the person is in a meeting in a desktop app whose window
/// says so: Zoom and Microsoft Teams.
///
/// Both apps hold the microphone and the speaker before the meeting: Zoom from
/// the moment you click Join, waiting room included, and Teams on its join
/// screen, for the level meter. Audio alone would start the recording while
/// nobody has let you in yet. Joining therefore needs the window to show the
/// meeting, and leaving is the window no longer showing one, which both apps
/// do within a second of the leave, releasing the microphone with it.
public struct MeetingWindowDetector: Sendable {
    public enum State: String, Sendable, Equatable {
        case idle
        /// The app holds the microphone, or shows a meeting window, but not
        /// the meeting itself: a join screen, a waiting room or a lobby.
        case candidate
        case joined
        /// The meeting is no longer seen, but not for long enough to end it.
        case leaving
    }

    public struct Configuration: Sendable, Equatable {
        /// How long the meeting, or the waiting room, can go unseen before it
        /// is over. One poll without it is not enough: Zoom rebuilds its window
        /// when the view changes and when you are let in, and a read can land
        /// in between.
        public var endGraceSeconds: Double
        /// Where the window cannot say (accessibility not granted, the window
        /// unreadable, or no meeting window found), a candidate is promoted on
        /// two-way audio held this long. Zoom plays nothing in the waiting
        /// room, so the output is what separates it from the meeting.
        public var audioOnlyPromotionSeconds: Double
        /// Where the window reads as a stage before the meeting, two-way audio
        /// held this long promotes the candidate anyway, so an app update that
        /// changes the meeting's tiles does not leave the call a candidate
        /// until it is dropped. Nil for an app that plays audio before the
        /// meeting: Teams holds the speaker on its join screen.
        public var windowFallbackPromotionSeconds: Double?
        /// How long the meeting's window may be gone while the app keeps the
        /// microphone before the meeting is over. Starting or stopping a share
        /// rebuilds Zoom's window, which ended the meeting after the plain
        /// grace and started a second one when the window came back.
        public var windowGapGraceSeconds: Double

        public init(
            endGraceSeconds: Double = 2.0, audioOnlyPromotionSeconds: Double = 8,
            windowFallbackPromotionSeconds: Double? = nil, windowGapGraceSeconds: Double = 15
        ) {
            self.endGraceSeconds = endGraceSeconds
            self.audioOnlyPromotionSeconds = audioOnlyPromotionSeconds
            self.windowFallbackPromotionSeconds = windowFallbackPromotionSeconds
            self.windowGapGraceSeconds = windowGapGraceSeconds
        }
    }

    public private(set) var state: State = .idle
    /// The meeting's name, kept through the meeting from the last stage that
    /// showed it. Nil when the app never showed it.
    public private(set) var topic: String?
    /// A candidate in which the app has held the microphone: the person is on
    /// the way in, as opposed to looking at a preview.
    public private(set) var isWaiting = false

    private let configuration: Configuration
    private var unseenSince: Double?
    private var outputSince: Double?
    /// Since when, without a break, the window has not been able to say:
    /// accessibility off, the window unreadable, or no meeting window found.
    private var blindSince: Double?
    /// Joined on audio while the window could not say, so a readable stage
    /// before the meeting showing up again undoes it.
    private var joinedWhileBlind = false
    /// Since when a joined meeting's window has shown a stage before a meeting.
    private var beforeMeetingSince: Double?
    /// Joined on audio rather than on the window, so the meeting lasts while
    /// the app holds the microphone.
    public private(set) var joinedByAudio = false
    /// How many meetings this detector has joined. Each join is a new meeting,
    /// which the session uses to tell back-to-back meetings apart.
    public private(set) var joinCount = 0

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Feeds one poll.
    ///
    /// - Parameters:
    ///   - holdsMicrophone: one of the app's processes has an input stream
    ///     running.
    ///   - producesOutput: one of the app's processes is playing audio.
    public mutating func update(
        observation: MeetingWindowObservation, holdsMicrophone: Bool, producesOutput: Bool, at now: Double
    ) {
        // The first name seen is kept, so another meeting's preview opened
        // while waiting does not rename this one. One first seen in the
        // meeting is taken too, as Teams titles its meeting window, but only
        // from the meeting itself: Zoom's reader falls back to the window's
        // first line of text whenever the meeting is not on show, which mid-
        // meeting is a sharing banner naming whoever shares.
        if let topic = observation.topic, self.topic == nil,
            state == .idle || state == .candidate || observation.isInMeeting
        {
            self.topic = topic
        }
        outputSince = producesOutput ? (outputSince ?? now) : nil
        let blind = Self.isBlind(observation)
        blindSince = blind ? (blindSince ?? now) : nil

        switch state {
        case .idle, .candidate:
            if observation.isInMeeting {
                join()
            } else if holdsMicrophone, let since = audioPromotionStart(blind: blind),
                let dwell = audioPromotionSeconds(blind: blind, observation: observation), now - since >= dwell
            {
                join()
                joinedByAudio = true
                joinedWhileBlind = blind
            } else if holdsMicrophone || observation.hasMeetingWindow {
                state = .candidate
                unseenSince = nil
                if holdsMicrophone { isWaiting = true }
            } else if state == .candidate {
                // Being let in rebuilds Zoom's window, and for a moment Zoom
                // shows no meeting window and holds no microphone. Forgetting
                // the waiting room there would lose the meeting's name.
                let since = unseenSince ?? now
                unseenSince = since
                if now - since >= configuration.endGraceSeconds { reset() }
            }

        case .joined, .leaving:
            // A stage before a meeting in so many words, after a meeting, is
            // the next meeting's preview or waiting room: this one is over.
            // Held for the end grace: being let in rebuilds Zoom's window, and
            // one poll can still show the waiting room's toolbar.
            if observation.isBeforeMeeting, !joinedWhileBlind {
                let since = beforeMeetingSince ?? now
                beforeMeetingSince = since
                if now - since >= configuration.endGraceSeconds {
                    reset()
                    state = .candidate
                    topic = observation.topic
                    isWaiting = holdsMicrophone
                }
                return
            }
            beforeMeetingSince = nil
            // The window can read again and shows a stage before the meeting:
            // the audio that joined was the join screen's or the lobby's.
            if joinedWhileBlind, !blind, observation.hasMeetingWindow, !observation.isInMeeting {
                state = .candidate
                joinedByAudio = false
                joinedWhileBlind = false
                unseenSince = nil
                isWaiting = holdsMicrophone
                return
            }
            // The window shows the meeting: from here it, not the microphone,
            // says when the meeting is over.
            if joinedByAudio, !blind, observation.isInMeeting {
                joinedByAudio = false
                joinedWhileBlind = false
            }
            if stillInMeeting(observation, holdsMicrophone: holdsMicrophone) {
                state = .joined
                unseenSince = nil
                return
            }
            let since = unseenSince ?? now
            unseenSince = since
            state = .leaving
            // The window gone while the app keeps the microphone is the window
            // being rebuilt, not the meeting ending.
            let grace =
                holdsMicrophone && !observation.hasMeetingWindow
                ? configuration.windowGapGraceSeconds : configuration.endGraceSeconds
            if now - since >= grace { reset() }
        }
    }

    /// The meeting goes on while its window does. A window that stops showing
    /// tiles mid-meeting (a shared screen, Zoom's minimal view) is still the
    /// meeting, and so is one that cannot be read while the app keeps the
    /// microphone.
    private func stillInMeeting(_ observation: MeetingWindowObservation, holdsMicrophone: Bool) -> Bool {
        if observation.accessibilityUnavailable || observation.isUnreadable || joinedByAudio {
            return holdsMicrophone
        }
        return observation.hasMeetingWindow
    }

    /// The window cannot say whether the meeting is on.
    private static func isBlind(_ observation: MeetingWindowObservation) -> Bool {
        observation.accessibilityUnavailable || observation.isUnreadable
            || (!observation.hasMeetingWindow && !observation.hasOtherReadableWindows)
    }

    /// When two-way audio started counting. Where the window cannot say, from
    /// the later of the output starting and the window going blind: Teams
    /// keeps a silent speaker running on the join screen and in the lobby, so
    /// its output alone says nothing about how long a call has been on.
    private func audioPromotionStart(blind: Bool) -> Double? {
        guard let outputSince else { return nil }
        guard blind else { return outputSince }
        guard let blindSince else { return nil }
        return max(outputSince, blindSince)
    }

    /// How long two-way audio has to last before it is the meeting: the short
    /// dwell where the window cannot say, the configured long one where it
    /// reads as a stage before the meeting, and never where none is set.
    private func audioPromotionSeconds(blind: Bool, observation: MeetingWindowObservation) -> Double? {
        if blind { return configuration.audioOnlyPromotionSeconds }
        if observation.isBeforeMeeting { return nil }
        return configuration.windowFallbackPromotionSeconds
    }

    private mutating func join() {
        if state != .joined, state != .leaving { joinCount += 1 }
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
        joinedWhileBlind = false
        blindSince = nil
        beforeMeetingSince = nil
    }
}
