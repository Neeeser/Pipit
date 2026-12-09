import Testing

@testable import PipitCore

/// Trees shaped like the ones Zoom 7.2.5 exposes, with made-up names.
private enum ZoomTree {
    static func tile(_ name: String, _ audio: String = "Computer audio unmuted") -> AccessibilityNode {
        AccessibilityNode(
            role: "AXTabGroup", description: "\(name), \(audio), Video off",
            children: [
                AccessibilityNode(role: "AXImage"),
                AccessibilityNode(role: "AXButton", description: name),
            ]
        )
    }

    static func window(title: String = "", _ children: [AccessibilityNode]) -> AccessibilityNode {
        AccessibilityNode(
            role: "AXWindow", identifier: ZoomMeetingWindow.identifier, title: title, children: children
        )
    }

    static let home = AccessibilityNode(
        role: "AXWindow", title: "Login",
        children: [AccessibilityNode(role: "AXButton", title: "Join a meeting", description: "Join a meeting")]
    )

    static let preview = window(
        title: "Quarterly planning",
        [
            AccessibilityNode(
                role: "AXTabGroup",
                children: [
                    AccessibilityNode(role: "AXButton", identifier: "Video", description: "Video, turn on"),
                    AccessibilityNode(role: "AXButton", identifier: "Audio", description: "Audio, turn off"),
                ]
            ),
            AccessibilityNode(role: "AXButton", description: "Join"),
            AccessibilityNode(role: "AXStaticText", value: "Quarterly planning"),
        ]
    )

    static let waitingRoom = window([
        AccessibilityNode(
            role: "AXTabGroup",
            children: [AccessibilityNode(role: "AXButton", identifier: "Audio", description: "Audio, turn off")]
        ),
        AccessibilityNode(role: "AXStaticText", value: "Quarterly planning"),
        AccessibilityNode(role: "AXStaticText", value: "Scheduled: 2:45 PM"),
        AccessibilityNode(role: "AXStaticText", value: "Host has joined. We've let them know you're here."),
    ])

    static let speakerView = window(
        title: "Zoom Meeting",
        [
            tile("Avery Example"),
            AccessibilityNode(
                role: "AXTabGroup", description: "video thumbnail",
                children: [tile("Sam Sample", "Computer audio muted")]
            ),
        ]
    )

    static let galleryView = window(
        title: "Zoom Meeting  40-minutes",
        [
            AccessibilityNode(
                role: "AXTabGroup", description: "Gallery view",
                children: [tile("Sam Sample"), tile("Avery Example"), tile("Riley Test", "Phone audio muted")]
            ),
            AccessibilityNode(role: "AXButton", identifier: "leave", description: "Leave"),
        ]
    )

    /// A shared screen hides the tiles, and with the pointer away so are the
    /// controls: nothing in the window says "meeting" any more.
    static let tilesHidden = window(title: "Zoom Meeting", [AccessibilityNode(role: "AXGroup")])
}

@Suite("ZoomMeetingWindow")
struct ZoomMeetingWindowTests {
    @Test("no meeting window is no meeting")
    func noMeetingWindow() {
        let observation = ZoomMeetingWindow.observe(windows: [ZoomTree.home])
        #expect(!observation.hasMeetingWindow && !observation.isInMeeting)
        #expect(observation.hasOtherReadableWindows, "Zoom's home window reads fine")
        #expect(ZoomMeetingWindow.observe(windows: []) == .noWindow)
    }

    @Test("the join preview names the meeting but is not the meeting")
    func preview() {
        let observation = ZoomMeetingWindow.observe(windows: [ZoomTree.preview, ZoomTree.home])
        #expect(observation.hasMeetingWindow)
        #expect(!observation.isInMeeting)
        #expect(observation.topic == "Quarterly planning")
        #expect(observation.tiles.isEmpty)
    }

    @Test("the waiting room's window has no title, so its first line names the meeting")
    func waitingRoom() {
        let observation = ZoomMeetingWindow.observe(windows: [ZoomTree.waitingRoom])
        #expect(!observation.isInMeeting)
        #expect(observation.topic == "Quarterly planning")
    }

    @Test("speaker view's tiles are the meeting, thumbnails included")
    func speakerView() {
        let observation = ZoomMeetingWindow.observe(windows: [ZoomTree.speakerView])
        #expect(observation.isInMeeting)
        #expect(observation.topic == nil)
        #expect(
            observation.tiles == [
                MeetingWindowTile(id: "zoom-name:avery example", displayName: "Avery Example", isMuted: false),
                MeetingWindowTile(id: "zoom-name:sam sample", displayName: "Sam Sample", isMuted: true),
            ])
    }

    @Test("gallery view reads every tile and Zoom's title is not the meeting's name")
    func galleryView() {
        let observation = ZoomMeetingWindow.observe(windows: [ZoomTree.galleryView])
        #expect(observation.isInMeeting)
        #expect(observation.topic == nil)
        #expect(observation.tiles.map(\.displayName) == ["Sam Sample", "Avery Example", "Riley Test"])
        #expect(observation.tiles.map(\.isMuted) == [false, false, true])
    }

    @Test("a tile's audio state is read only where Zoom says it in English")
    func muteWording() {
        #expect(ZoomMeetingWindow.isMuted(tileDescription: "Sam, Computer audio muted, Video off") == true)
        #expect(ZoomMeetingWindow.isMuted(tileDescription: "Sam, Computer audio unmuted") == false)
        #expect(ZoomMeetingWindow.isMuted(tileDescription: "Sam, Audio des Computers stummgeschaltet") == nil)
        // A name that happens to read like a state is not one.
        #expect(ZoomMeetingWindow.isMuted(tileDescription: "Muted, Video off") == nil)
    }

    @Test("a meeting control alone is the meeting")
    func controlsAlone() {
        let window = ZoomTree.window(
            title: "Zoom Meeting", [AccessibilityNode(role: "AXButton", identifier: "participant")]
        )
        #expect(ZoomMeetingWindow.observe(windows: [window]).isInMeeting)
    }
}

@Suite("MeetingWindowDetector with Zoom")
struct MeetingWindowDetectorZoomTests {
    /// Configured as the detection engine configures Zoom's.
    private static func zoomDetector() -> MeetingWindowDetector {
        MeetingWindowDetector(configuration: .init(windowFallbackPromotionSeconds: 60))
    }

    private func observe(_ window: AccessibilityNode) -> MeetingWindowObservation {
        ZoomMeetingWindow.observe(windows: [window, ZoomTree.home])
    }

    @Test("the waiting room holds the microphone but is not the meeting")
    func waitingRoomIsNotJoined() {
        var detector = MeetingWindowDetector()
        detector.update(
            observation: observe(ZoomTree.preview), holdsMicrophone: false, producesOutput: false, at: 0)
        #expect(detector.state == .candidate)
        for second in 1...30 {
            detector.update(
                observation: observe(ZoomTree.waitingRoom), holdsMicrophone: true, producesOutput: true,
                at: Double(second)
            )
        }
        #expect(detector.state == .candidate)
    }

    @Test("being let in joins, keeping the name the preview showed")
    func joinKeepsTopic() {
        var detector = MeetingWindowDetector()
        detector.update(
            observation: observe(ZoomTree.preview), holdsMicrophone: false, producesOutput: false, at: 0)
        detector.update(
            observation: observe(ZoomTree.waitingRoom), holdsMicrophone: true, producesOutput: true, at: 1)
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 5)
        #expect(detector.state == .joined)
        #expect(detector.topic == "Quarterly planning")
    }

    /// Being let in rebuilds Zoom's window, and for a moment there is neither
    /// a window nor the microphone. Forgetting the waiting room there lost the
    /// meeting's name and dropped the armed capture.
    @Test("being let in survives the moment Zoom rebuilds its window")
    func admissionGap() {
        var detector = MeetingWindowDetector()
        detector.update(
            observation: observe(ZoomTree.waitingRoom), holdsMicrophone: true, producesOutput: true, at: 0)
        #expect(detector.isWaiting)
        detector.update(
            observation: observe(ZoomTree.home), holdsMicrophone: false, producesOutput: false, at: 0.5)
        #expect(detector.state == .candidate)
        #expect(detector.isWaiting)
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 1.5)
        #expect(detector.state == .joined)
        #expect(detector.topic == "Quarterly planning")
    }

    @Test("leaving the waiting room forgets it once the grace has passed")
    func waitingRoomAbandoned() {
        var detector = MeetingWindowDetector()
        detector.update(
            observation: observe(ZoomTree.waitingRoom), holdsMicrophone: true, producesOutput: false, at: 0)
        detector.update(
            observation: observe(ZoomTree.home), holdsMicrophone: false, producesOutput: false, at: 1)
        detector.update(
            observation: observe(ZoomTree.home), holdsMicrophone: false, producesOutput: false, at: 3)
        #expect(detector.state == .idle)
        #expect(!detector.isWaiting)
        #expect(detector.topic == nil)
    }

    @Test("the preview alone is not waiting, so it does not arm capture")
    func previewIsNotWaiting() {
        var detector = MeetingWindowDetector()
        detector.update(
            observation: observe(ZoomTree.preview), holdsMicrophone: false, producesOutput: false, at: 0)
        #expect(detector.state == .candidate)
        #expect(!detector.isWaiting)
    }

    @Test("a meeting joined with no preview or waiting room has no name")
    func noTopicWithoutPreview() {
        var detector = MeetingWindowDetector()
        detector.update(
            observation: observe(ZoomTree.speakerView), holdsMicrophone: true, producesOutput: true, at: 0)
        #expect(detector.state == .joined)
        #expect(detector.topic == nil)
    }

    @Test("a window that stops showing tiles mid-meeting is still the meeting")
    func tilesHiddenStaysJoined() {
        var detector = MeetingWindowDetector()
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 0)
        for second in 1...20 {
            detector.update(
                observation: observe(ZoomTree.tilesHidden), holdsMicrophone: false, producesOutput: false,
                at: Double(second)
            )
        }
        #expect(detector.state == .joined)
    }

    @Test("the meeting window closing ends the meeting after the grace, not on one missed read")
    func windowClosingEnds() {
        var detector = MeetingWindowDetector()
        detector.update(
            observation: observe(ZoomTree.preview), holdsMicrophone: false, producesOutput: false, at: 0)
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 1)
        detector.update(
            observation: observe(ZoomTree.home), holdsMicrophone: false, producesOutput: false, at: 2)
        #expect(detector.state == .leaving)
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 2.5)
        #expect(detector.state == .joined)
        detector.update(
            observation: observe(ZoomTree.home), holdsMicrophone: false, producesOutput: false, at: 3)
        detector.update(
            observation: observe(ZoomTree.home), holdsMicrophone: false, producesOutput: false, at: 5)
        #expect(detector.state == .idle)
        // The next meeting does not inherit this one's name.
        #expect(detector.topic == nil)
    }

    @Test("without accessibility, two-way audio joins and its end leaves")
    func audioOnly() {
        var detector = MeetingWindowDetector()
        detector.update(observation: .unavailable, holdsMicrophone: true, producesOutput: false, at: 0)
        #expect(detector.state == .candidate)
        detector.update(observation: .unavailable, holdsMicrophone: true, producesOutput: true, at: 1)
        detector.update(observation: .unavailable, holdsMicrophone: true, producesOutput: true, at: 8)
        #expect(detector.state == .candidate)
        detector.update(observation: .unavailable, holdsMicrophone: true, producesOutput: true, at: 9)
        #expect(detector.state == .joined)
        detector.update(observation: .unavailable, holdsMicrophone: false, producesOutput: false, at: 20)
        detector.update(observation: .unavailable, holdsMicrophone: false, producesOutput: false, at: 23)
        #expect(detector.state == .idle)
    }

    /// A Zoom update that renames its meeting window must not lose the call:
    /// the generic detector no longer covers Zoom. Zoom's other windows read
    /// fine there, which is also what Settings' speaker and microphone test
    /// looks like, so the audio has to last a minute first.
    @Test("with accessibility, two-way audio and no meeting window Pipit can read joins after a minute")
    func audioJoinsWhenTheWindowIsNotFound() {
        var detector = Self.zoomDetector()
        let home = observe(ZoomTree.home)
        #expect(!home.hasMeetingWindow && !home.accessibilityUnavailable)
        detector.update(observation: home, holdsMicrophone: true, producesOutput: true, at: 0)
        #expect(detector.state == .candidate)
        detector.update(observation: home, holdsMicrophone: true, producesOutput: true, at: 30)
        #expect(detector.state == .candidate, "Settings' audio test is not a meeting")
        detector.update(observation: home, holdsMicrophone: true, producesOutput: true, at: 61)
        #expect(detector.state == .joined)
        detector.update(observation: home, holdsMicrophone: false, producesOutput: false, at: 70)
        detector.update(observation: home, holdsMicrophone: false, producesOutput: false, at: 73)
        #expect(detector.state == .idle)
    }

    @Test("with no Zoom window readable at all, two-way audio joins quickly")
    func audioJoinsQuicklyWhenNothingIsReadable() {
        var detector = Self.zoomDetector()
        detector.update(observation: .noWindow, holdsMicrophone: true, producesOutput: true, at: 0)
        detector.update(observation: .noWindow, holdsMicrophone: true, producesOutput: true, at: 9)
        #expect(detector.state == .joined)
    }

    /// Measured on Zoom 7.2.5: the waiting room holds the microphone and keeps
    /// the speaker running, so two-way audio says nothing there. Its toolbar's
    /// Audio and Video buttons say it is a stage before the meeting.
    @Test("any length of two-way audio in the waiting room is not the meeting")
    func longTwoWayAudioInTheWaitingRoomDoesNotJoin() {
        var detector = Self.zoomDetector()
        #expect(observe(ZoomTree.waitingRoom).isBeforeMeeting)
        for second in 0...180 {
            detector.update(
                observation: observe(ZoomTree.waitingRoom), holdsMicrophone: true, producesOutput: true,
                at: Double(second)
            )
        }
        #expect(detector.state == .candidate)
    }

    /// A window Pipit can read that shows neither a stage before the meeting
    /// nor the meeting is one whose tiles a Zoom update changed.
    @Test("a minute of two-way audio joins in a meeting window Pipit no longer recognises")
    func longTwoWayAudioJoinsAnUnrecognisedWindow() {
        var detector = Self.zoomDetector()
        let unrecognised = observe(ZoomTree.window(title: "Zoom Meeting", [AccessibilityNode(role: "AXGroup")]))
        #expect(unrecognised.hasMeetingWindow && !unrecognised.isInMeeting && !unrecognised.isBeforeMeeting)
        for second in 0...59 {
            detector.update(
                observation: unrecognised, holdsMicrophone: true, producesOutput: true, at: Double(second))
        }
        #expect(detector.state == .candidate)
        detector.update(observation: unrecognised, holdsMicrophone: true, producesOutput: true, at: 61)
        #expect(detector.state == .joined)
    }

    /// Joined straight into someone's shared screen: no tiles, the controls
    /// hidden, and the first text is the sharing banner, which names whoever
    /// shares. Only a stage before the meeting names it from its text.
    @Test("a sharing banner does not name a meeting joined straight into a share")
    func sharingBannerBeforeAnyTileIsNotAName() {
        let share = ZoomTree.window(
            title: "Zoom Meeting",
            [AccessibilityNode(role: "AXStaticText", value: "Avery Example's screen")]
        )
        #expect(observe(share).topic == nil)
        #expect(observe(ZoomTree.waitingRoom).topic == "Quarterly planning")
    }

    /// Starting or stopping a share rebuilds Zoom's window, and for a moment
    /// there is no meeting window while Zoom keeps the microphone.
    @Test("the meeting window gone for a moment while Zoom keeps the microphone is the same meeting")
    func windowFlapKeepsTheMeeting() {
        var detector = Self.zoomDetector()
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 0)
        #expect(detector.state == .joined && detector.joinCount == 1)
        for second in 1...10 {
            detector.update(
                observation: observe(ZoomTree.home), holdsMicrophone: true, producesOutput: true, at: Double(second))
        }
        #expect(detector.state != .idle)
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 11)
        #expect(detector.state == .joined && detector.joinCount == 1)
    }

    /// Leaving one meeting and opening the next one's waiting room while Zoom
    /// keeps the microphone: the first meeting is over, not still going.
    @Test("a waiting room after a meeting ends that meeting")
    func waitingRoomAfterAMeetingEndsIt() {
        var detector = Self.zoomDetector()
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 0)
        detector.update(observation: observe(ZoomTree.home), holdsMicrophone: true, producesOutput: true, at: 5)
        detector.update(
            observation: observe(ZoomTree.waitingRoom), holdsMicrophone: true, producesOutput: true, at: 10)
        detector.update(
            observation: observe(ZoomTree.waitingRoom), holdsMicrophone: true, producesOutput: true, at: 13)
        #expect(detector.state == .candidate)
        #expect(detector.topic == "Quarterly planning")
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 20)
        #expect(detector.state == .joined && detector.joinCount == 2)
    }

    /// Being let in rebuilds Zoom's window; one poll that still shows the
    /// waiting room's toolbar is not the next meeting.
    @Test("one poll of a waiting room mid-meeting does not end the meeting")
    func oneWaitingRoomPollKeepsTheMeeting() {
        var detector = Self.zoomDetector()
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 0)
        detector.update(
            observation: observe(ZoomTree.waitingRoom), holdsMicrophone: true, producesOutput: true, at: 0.5)
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 1)
        #expect(detector.state == .joined && detector.joinCount == 1)
    }

    @Test("each new meeting counts as its own join")
    func joinsAreCounted() {
        var detector = Self.zoomDetector()
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 0)
        detector.update(observation: observe(ZoomTree.home), holdsMicrophone: false, producesOutput: false, at: 1)
        detector.update(observation: observe(ZoomTree.home), holdsMicrophone: false, producesOutput: false, at: 4)
        #expect(detector.state == .idle)
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 5)
        #expect(detector.joinCount == 2)
    }

    @Test("the first name Zoom shows is kept, and its free plan's label is not a name")
    func keepsTheFirstName() {
        #expect(observe(ZoomTree.window(title: "Zoom Meeting  40-minutes", [])).topic == nil)
        var detector = Self.zoomDetector()
        detector.update(
            observation: observe(ZoomTree.preview), holdsMicrophone: false, producesOutput: false, at: 0)
        let named = detector.topic
        #expect(named != nil)
        detector.update(
            observation: observe(ZoomTree.window(title: "Somebody else's meeting", [])),
            holdsMicrophone: true, producesOutput: false, at: 1
        )
        #expect(detector.topic == named)
    }

    /// Joined straight from a link, so no stage before the meeting named it.
    /// Mid-meeting a shared screen hides the tiles, and the reader falls back
    /// to the window's first line of text, which is the sharing banner and
    /// names whoever shares.
    @Test("a sharing banner mid-meeting does not name a meeting joined from a link")
    func sharingBannerIsNotAName() {
        var detector = Self.zoomDetector()
        detector.update(
            observation: observe(ZoomTree.galleryView), holdsMicrophone: true, producesOutput: true, at: 0)
        #expect(detector.state == .joined)
        #expect(detector.topic == nil)
        let sharing = ZoomTree.window(
            title: "Zoom Meeting",
            [AccessibilityNode(role: "AXStaticText", value: "Riley Test's screen")]
        )
        #expect(observe(sharing).topic == nil, "the reader does not take a sharing banner as a name")
        detector.update(observation: observe(sharing), holdsMicrophone: true, producesOutput: true, at: 1)
        #expect(detector.state == .joined)
        #expect(detector.topic == nil)
    }

    @Test("closing the preview without joining leaves nothing behind")
    func previewClosed() {
        var detector = MeetingWindowDetector()
        detector.update(
            observation: observe(ZoomTree.preview), holdsMicrophone: false, producesOutput: false, at: 0)
        detector.update(
            observation: observe(ZoomTree.home), holdsMicrophone: false, producesOutput: false, at: 1)
        detector.update(
            observation: observe(ZoomTree.home), holdsMicrophone: false, producesOutput: false, at: 3)
        #expect(detector.state == .idle)
        #expect(detector.topic == nil)
    }
}
