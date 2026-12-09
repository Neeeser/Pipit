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
        #expect(ZoomMeetingWindow.observe(windows: [ZoomTree.home]) == .noWindow)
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
                ZoomMeetingTile(displayName: "Avery Example", isMuted: false),
                ZoomMeetingTile(displayName: "Sam Sample", isMuted: true),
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

@Suite("ZoomMeetingDetector")
struct ZoomMeetingDetectorTests {
    private func observe(_ window: AccessibilityNode) -> ZoomMeetingObservation {
        ZoomMeetingWindow.observe(windows: [window, ZoomTree.home])
    }

    @Test("the waiting room holds the microphone but is not the meeting")
    func waitingRoomIsNotJoined() {
        var detector = ZoomMeetingDetector()
        detector.update(
            observation: observe(ZoomTree.preview), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 0)
        #expect(detector.state == .candidate)
        for second in 1...30 {
            detector.update(
                observation: observe(ZoomTree.waitingRoom), zoomHoldsMicrophone: true, zoomProducesOutput: true,
                at: Double(second)
            )
        }
        #expect(detector.state == .candidate)
    }

    @Test("being let in joins, keeping the name the preview showed")
    func joinKeepsTopic() {
        var detector = ZoomMeetingDetector()
        detector.update(
            observation: observe(ZoomTree.preview), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 0)
        detector.update(
            observation: observe(ZoomTree.waitingRoom), zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 1)
        detector.update(
            observation: observe(ZoomTree.galleryView), zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 5)
        #expect(detector.state == .joined)
        #expect(detector.topic == "Quarterly planning")
    }

    /// Being let in rebuilds Zoom's window, and for a moment there is neither
    /// a window nor the microphone. Forgetting the waiting room there lost the
    /// meeting's name and dropped the armed capture.
    @Test("being let in survives the moment Zoom rebuilds its window")
    func admissionGap() {
        var detector = ZoomMeetingDetector()
        detector.update(
            observation: observe(ZoomTree.waitingRoom), zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 0)
        #expect(detector.isWaiting)
        detector.update(
            observation: observe(ZoomTree.home), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 0.5)
        #expect(detector.state == .candidate)
        #expect(detector.isWaiting)
        detector.update(
            observation: observe(ZoomTree.galleryView), zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 1.5)
        #expect(detector.state == .joined)
        #expect(detector.topic == "Quarterly planning")
    }

    @Test("leaving the waiting room forgets it once the grace has passed")
    func waitingRoomAbandoned() {
        var detector = ZoomMeetingDetector()
        detector.update(
            observation: observe(ZoomTree.waitingRoom), zoomHoldsMicrophone: true, zoomProducesOutput: false, at: 0)
        detector.update(
            observation: observe(ZoomTree.home), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 1)
        detector.update(
            observation: observe(ZoomTree.home), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 3)
        #expect(detector.state == .idle)
        #expect(!detector.isWaiting)
        #expect(detector.topic == nil)
    }

    @Test("the preview alone is not waiting, so it does not arm capture")
    func previewIsNotWaiting() {
        var detector = ZoomMeetingDetector()
        detector.update(
            observation: observe(ZoomTree.preview), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 0)
        #expect(detector.state == .candidate)
        #expect(!detector.isWaiting)
    }

    @Test("a meeting joined with no preview or waiting room has no name")
    func noTopicWithoutPreview() {
        var detector = ZoomMeetingDetector()
        detector.update(
            observation: observe(ZoomTree.speakerView), zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 0)
        #expect(detector.state == .joined)
        #expect(detector.topic == nil)
    }

    @Test("a window that stops showing tiles mid-meeting is still the meeting")
    func tilesHiddenStaysJoined() {
        var detector = ZoomMeetingDetector()
        detector.update(
            observation: observe(ZoomTree.galleryView), zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 0)
        for second in 1...20 {
            detector.update(
                observation: observe(ZoomTree.tilesHidden), zoomHoldsMicrophone: false, zoomProducesOutput: false,
                at: Double(second)
            )
        }
        #expect(detector.state == .joined)
    }

    @Test("the meeting window closing ends the meeting after the grace, not on one missed read")
    func windowClosingEnds() {
        var detector = ZoomMeetingDetector()
        detector.update(
            observation: observe(ZoomTree.preview), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 0)
        detector.update(
            observation: observe(ZoomTree.galleryView), zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 1)
        detector.update(
            observation: observe(ZoomTree.home), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 2)
        #expect(detector.state == .leaving)
        detector.update(
            observation: observe(ZoomTree.galleryView), zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 2.5)
        #expect(detector.state == .joined)
        detector.update(
            observation: observe(ZoomTree.home), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 3)
        detector.update(
            observation: observe(ZoomTree.home), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 5)
        #expect(detector.state == .idle)
        // The next meeting does not inherit this one's name.
        #expect(detector.topic == nil)
    }

    @Test("without accessibility, two-way audio joins and its end leaves")
    func audioOnly() {
        var detector = ZoomMeetingDetector()
        detector.update(observation: .unavailable, zoomHoldsMicrophone: true, zoomProducesOutput: false, at: 0)
        #expect(detector.state == .candidate)
        detector.update(observation: .unavailable, zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 1)
        detector.update(observation: .unavailable, zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 8)
        #expect(detector.state == .candidate)
        detector.update(observation: .unavailable, zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 9)
        #expect(detector.state == .joined)
        detector.update(observation: .unavailable, zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 20)
        detector.update(observation: .unavailable, zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 23)
        #expect(detector.state == .idle)
    }

    /// A Zoom update that renames its meeting window must not lose the call:
    /// the generic detector no longer covers Zoom.
    @Test("with accessibility, two-way audio and no meeting window Pipit can read still joins")
    func audioJoinsWhenTheWindowIsNotFound() {
        var detector = ZoomMeetingDetector()
        let home = observe(ZoomTree.home)
        #expect(!home.hasMeetingWindow && !home.accessibilityUnavailable)
        detector.update(observation: home, zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 0)
        #expect(detector.state == .candidate)
        detector.update(observation: home, zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 9)
        #expect(detector.state == .joined)
        detector.update(observation: home, zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 20)
        detector.update(observation: home, zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 23)
        #expect(detector.state == .idle)
    }

    /// Zoom plays nothing in a real waiting room, so a minute of two-way audio
    /// in a window that reads as one is a meeting whose tiles Pipit no longer
    /// recognises.
    @Test("a minute of two-way audio joins even where the window reads as a waiting room")
    func longTwoWayAudioJoins() {
        var detector = ZoomMeetingDetector()
        for second in 0...59 {
            detector.update(
                observation: observe(ZoomTree.waitingRoom), zoomHoldsMicrophone: true, zoomProducesOutput: true,
                at: Double(second)
            )
        }
        #expect(detector.state == .candidate)
        detector.update(
            observation: observe(ZoomTree.waitingRoom), zoomHoldsMicrophone: true, zoomProducesOutput: true, at: 61)
        #expect(detector.state == .joined)
    }

    @Test("the first name Zoom shows is kept, and its free plan's label is not a name")
    func keepsTheFirstName() {
        #expect(observe(ZoomTree.window(title: "Zoom Meeting  40-minutes", [])).topic == nil)
        var detector = ZoomMeetingDetector()
        detector.update(
            observation: observe(ZoomTree.preview), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 0)
        let named = detector.topic
        #expect(named != nil)
        detector.update(
            observation: observe(ZoomTree.window(title: "Somebody else's meeting", [])),
            zoomHoldsMicrophone: true, zoomProducesOutput: false, at: 1
        )
        #expect(detector.topic == named)
    }

    @Test("closing the preview without joining leaves nothing behind")
    func previewClosed() {
        var detector = ZoomMeetingDetector()
        detector.update(
            observation: observe(ZoomTree.preview), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 0)
        detector.update(
            observation: observe(ZoomTree.home), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 1)
        detector.update(
            observation: observe(ZoomTree.home), zoomHoldsMicrophone: false, zoomProducesOutput: false, at: 3)
        #expect(detector.state == .idle)
        #expect(detector.topic == nil)
    }
}
