import Testing

@testable import PipitCore

/// Windows shaped like the ones Teams 26 exposes, flattened the way the reader
/// copies them, with made-up names.
private enum TeamsTree {
    static func window(_ title: String, _ children: [AccessibilityNode]) -> AccessibilityNode {
        AccessibilityNode(role: "AXWindow", title: title, children: children)
    }

    static func button(_ label: String, dom: String = "") -> AccessibilityNode {
        AccessibilityNode(role: "AXButton", domIdentifier: dom, description: label)
    }

    static let chat = window(
        "Chat | Avery Example | Microsoft Teams", [button("Meet now"), button("New message")]
    )

    static let joinScreen = window(
        "Meeting join | Microsoft Teams meeting",
        [button("Cancel"), button("Join now", dom: "prejoin-join-button")]
    )

    static let signedInJoinScreen = window(
        "Meet | Meeting join | Weekly planning | Microsoft Teams",
        [button("Join now", dom: "prejoin-join-button")]
    )

    static let meeting = window(
        "Microsoft Teams meeting",
        [
            button("Chat", dom: "chat-button"),
            button("Mute mic", dom: "microphone-button"),
            button("Leave", dom: "hangup-button"),
            AccessibilityNode(role: "AXImage", description: "Myself video, Sam Sample, Unmuted, Has context menu"),
            AccessibilityNode(role: "AXMenuItem", description: "Avery Example, Context menu is available"),
            AccessibilityNode(role: "AXMenuItem", description: "Riley Test (Guest), Context menu is available"),
            AccessibilityNode(role: "AXMenuItem", description: "Unknown user, Context menu is available"),
        ]
    )

    static let afterLeaving = window(
        "Microsoft Teams meeting", [button("Learn about Teams"), button("Sign in")]
    )
}

@Suite("TeamsMeetingWindow")
struct TeamsMeetingWindowTests {
    @Test("Teams without a meeting on screen is no meeting")
    func noMeeting() {
        #expect(TeamsMeetingWindow.observe(windows: [TeamsTree.chat]) == .noWindow)
    }

    @Test("the join screen and the lobby are a meeting window, not the meeting")
    func joinScreen() {
        let observation = TeamsMeetingWindow.observe(windows: [TeamsTree.chat, TeamsTree.joinScreen])
        #expect(observation.hasMeetingWindow)
        #expect(!observation.isInMeeting)
        // A guest's window is titled with Teams' own words only.
        #expect(observation.topic == nil)
        #expect(observation.tiles.isEmpty)
    }

    @Test("a signed-in join screen's title names the meeting")
    func signedInTitle() {
        #expect(TeamsMeetingWindow.observe(windows: [TeamsTree.signedInJoinScreen]).topic == "Weekly planning")
    }

    @Test("a chat window's title is not taken for the meeting's")
    func chatTitleIgnored() {
        let observation = TeamsMeetingWindow.observe(windows: [TeamsTree.chat, TeamsTree.meeting])
        #expect(observation.topic == nil)
    }

    @Test("the leave button is the meeting, and the tiles name everyone Teams can name")
    func meeting() {
        let observation = TeamsMeetingWindow.observe(windows: [TeamsTree.meeting])
        #expect(observation.isInMeeting)
        #expect(
            observation.tiles == [
                MeetingWindowTile(
                    id: "teams-name:sam sample", displayName: "Sam Sample", isMuted: false, isSelf: true
                ),
                MeetingWindowTile(id: "teams-name:avery example", displayName: "Avery Example", isMuted: nil),
                MeetingWindowTile(id: "teams-name:riley test", displayName: "Riley Test", isMuted: nil),
            ])
    }

    @Test("menu items in another Teams window do not join the roster")
    func tilesOnlyFromTheMeetingWindow() {
        let chatWithMenuItems = TeamsTree.window(
            "Chat | Microsoft Teams",
            [AccessibilityNode(role: "AXMenuItem", description: "Casey Other, Context menu is available")]
        )
        let observation = TeamsMeetingWindow.observe(windows: [chatWithMenuItems, TeamsTree.meeting])
        #expect(!observation.tiles.contains { $0.displayName == "Casey Other" })
        #expect(observation.tiles.count == 3)
    }

    @Test("after leaving, the window is no meeting")
    func afterLeaving() {
        #expect(!TeamsMeetingWindow.observe(windows: [TeamsTree.afterLeaving]).hasMeetingWindow)
    }

    @Test("titles are split on Teams' separator, keeping a name that contains other words")
    func titleParts() {
        #expect(
            TeamsMeetingWindow.meetingName(windowTitle: "Meet | Chat with the team | Microsoft Teams")
                == "Chat with the team")
        #expect(TeamsMeetingWindow.meetingName(windowTitle: "Meeting compact view | Microsoft Teams") == nil)
    }

    @Test("a signed-in app's titles end with the account, which is not the meeting's name")
    func signedInTitles() {
        #expect(
            TeamsMeetingWindow.meetingName(
                windowTitle: "Meeting join | Microsoft Teams meeting | Personal | someone@example.com") == nil)
        #expect(
            TeamsMeetingWindow.meetingName(windowTitle: "Weekly planning | Personal | someone@example.com")
                == "Weekly planning")
        #expect(
            TeamsMeetingWindow.meetingName(windowTitle: "Weekly planning | Example Corp | someone@example.com")
                == "Weekly planning")
        #expect(TeamsMeetingWindow.meetingName(windowTitle: "Meet | Personal | someone@example.com") == nil)
    }

    @Test("an @ in a meeting's name does not cut the name")
    func atSignInName() {
        #expect(TeamsMeetingWindow.meetingName(windowTitle: "Standup @ 10 | Microsoft Teams") == "Standup @ 10")
        #expect(
            TeamsMeetingWindow.meetingName(windowTitle: "Standup @ 10 | Personal | someone@example.com")
                == "Standup @ 10")
    }
}

@Suite("MeetingWindowDetector with Teams")
struct MeetingWindowDetectorTeamsTests {
    private func observe(_ window: AccessibilityNode) -> MeetingWindowObservation {
        TeamsMeetingWindow.observe(windows: [TeamsTree.chat, window])
    }

    @Test("the join screen holds the microphone for its level meter but is not the meeting")
    func joinScreenIsNotJoined() {
        var detector = MeetingWindowDetector()
        for second in 0...30 {
            detector.update(
                observation: observe(TeamsTree.joinScreen), holdsMicrophone: true, producesOutput: false,
                at: Double(second)
            )
        }
        #expect(detector.state == .candidate)
    }

    /// Teams keeps a silent speaker running on the join screen and in the
    /// lobby, so its output has been on for as long as the person waited. A
    /// single read where the window comes back empty must not count that
    /// wait as eight seconds of a call nobody can see.
    @Test("one unreadable read on the join screen does not join, however long Teams has played")
    func unreadableBlipOnTheJoinScreen() {
        var detector = MeetingWindowDetector()
        for second in 0...20 {
            detector.update(
                observation: observe(TeamsTree.joinScreen), holdsMicrophone: true, producesOutput: true,
                at: Double(second)
            )
        }
        #expect(detector.state == .candidate)
        detector.update(observation: .unreadable, holdsMicrophone: true, producesOutput: true, at: 21)
        #expect(detector.state == .candidate)
        detector.update(
            observation: observe(TeamsTree.joinScreen), holdsMicrophone: true, producesOutput: true, at: 22)
        #expect(detector.state == .candidate)
    }

    /// Eight seconds of a window that cannot be read while Teams holds two-way
    /// audio is a call; the join screen coming back readable says it was not.
    @Test("a join on audio alone is dropped when the window reads as the join screen again")
    func audioJoinDroppedByTheJoinScreen() {
        var detector = MeetingWindowDetector()
        detector.update(
            observation: observe(TeamsTree.joinScreen), holdsMicrophone: true, producesOutput: true, at: 0)
        for second in 1...9 {
            detector.update(observation: .unreadable, holdsMicrophone: true, producesOutput: true, at: Double(second))
        }
        #expect(detector.state == .joined)
        #expect(detector.joinedByAudio)
        detector.update(
            observation: observe(TeamsTree.joinScreen), holdsMicrophone: true, producesOutput: true, at: 10)
        #expect(detector.state == .candidate)
        #expect(!detector.joinedByAudio)
    }

    @Test("being let in joins, keeping the name the join screen showed")
    func joins() {
        var detector = MeetingWindowDetector()
        detector.update(
            observation: observe(TeamsTree.signedInJoinScreen), holdsMicrophone: true, producesOutput: false, at: 0)
        detector.update(observation: observe(TeamsTree.meeting), holdsMicrophone: true, producesOutput: true, at: 5)
        #expect(detector.state == .joined)
        #expect(detector.topic == "Weekly planning")
    }

    @Test("an unreadable window mid-meeting keeps the meeting while Teams holds the microphone")
    func unreadable() {
        var detector = MeetingWindowDetector()
        detector.update(observation: observe(TeamsTree.meeting), holdsMicrophone: true, producesOutput: true, at: 0)
        for second in 1...10 {
            detector.update(observation: .unreadable, holdsMicrophone: true, producesOutput: true, at: Double(second))
        }
        #expect(detector.state == .joined)
        detector.update(observation: .unreadable, holdsMicrophone: false, producesOutput: false, at: 11)
        detector.update(observation: .unreadable, holdsMicrophone: false, producesOutput: false, at: 14)
        #expect(detector.state == .idle)
    }

    @Test("leaving ends the meeting after the grace, though the window stays open")
    func leaving() {
        var detector = MeetingWindowDetector()
        detector.update(observation: observe(TeamsTree.meeting), holdsMicrophone: true, producesOutput: true, at: 0)
        detector.update(
            observation: observe(TeamsTree.afterLeaving), holdsMicrophone: false, producesOutput: false, at: 1)
        #expect(detector.state == .leaving)
        detector.update(
            observation: observe(TeamsTree.afterLeaving), holdsMicrophone: false, producesOutput: false, at: 3)
        #expect(detector.state == .idle)
    }
}

@Suite("Teams tab titles")
struct TeamsTabTitleTests {
    @Test("a Teams meeting tab is Teams, named by the meeting")
    func meetingTab() {
        let parsed = BrowserWindowTitle.parse("Meet | Weekly planning | Microsoft Teams - Google Chrome")
        #expect(parsed?.provider == .teams)
        #expect(parsed?.title == "Weekly planning")
        #expect(parsed?.isLanding == false)
    }

    @Test("Teams' own pages name nothing, and a Teams meeting named after Zoom stays Teams")
    func ownPages() {
        #expect(BrowserWindowTitle.parse("Microsoft Teams")?.isLanding == true)
        #expect(BrowserWindowTitle.parse("Meet | Microsoft Teams")?.title == nil)
        #expect(BrowserWindowTitle.parse("Meet | Zoom migration | Microsoft Teams")?.provider == .teams)
        #expect(BrowserWindowTitle.meetingName("Meet | Weekly planning | Microsoft Teams") == "Weekly planning")
    }
}

@Suite("Slack tab titles")
struct SlackTabTitleTests {
    @Test("a huddle window is named by its conversation, without Slack's decorations")
    func huddleNames() {
        #expect(BrowserWindowTitle.meetingName("Marlow Fenn - Northwind - Slack", provider: .slack) == "Marlow Fenn")
        #expect(
            BrowserWindowTitle.meetingName("Marlow Fenn (DM) - Northwind - Slack 🎤", provider: .slack) == "Marlow Fenn")
        #expect(
            BrowserWindowTitle.meetingName("launch-room (Channel) - Northwind - Slack [Main] 🏠", provider: .slack)
                == "launch-room")
    }

    /// Slack's rules are for Slack's tabs. A Meet titled after a project
    /// whose name ends in "- Slack" is a Meet.
    @Test("another provider's title is not read by Slack's rules")
    func slackRulesStayWithSlack() {
        #expect(BrowserWindowTitle.meetingName("Meet - Roadmap - Slack", provider: .googleMeet) == "Roadmap - Slack")
    }

    /// The tab reporting first is often Slack's main window, titled after
    /// whichever conversation is open there, not the huddle. Only the huddle's
    /// own window lists the people in it.
    @Test("a Slack huddle's name is provisional until the huddle's own window reports")
    func provisionalUntilTheHuddleWindowReports() {
        func evidence(people: [BrowserParticipant]?) -> ProviderEvidence {
            var detector = BrowserMeetingDetector()
            detector.sensorConnected(at: 100)
            detector.receive(
                BrowserMeetingEvent(
                    browser: .chrome, provider: .slack, state: .inCall, timestamp: 100,
                    title: "general (Channel) - Northwind - Slack", tabID: 1, people: people
                ),
                at: 100
            )
            return detector.update(
                native: .init(browserHoldsMicrophone: true, browserProducesOutput: true, windowTitles: []), at: 101
            )
        }
        #expect(evidence(people: nil).titleOrigin == .provisional)
        let person = BrowserParticipant(id: "U0SYNTH0001", displayName: "Marlow Fenn")
        #expect(evidence(people: [person]).titleOrigin == .provider)
    }

    @Test("the huddle window before the huddle starts names nothing")
    func previewNamesNothing() {
        #expect(BrowserWindowTitle.meetingName("- Northwind - Slack", provider: .slack) == nil)
    }
}

@Suite("Discord call names")
struct DiscordCallNameTests {
    /// The add-on reports a Discord call by its voice panel, "Channel /
    /// Server", rather than the tab's title, which is whichever channel is
    /// open. The name passes the other apps' title rules untouched.
    @Test("a Discord call in the browser is filed and named from the add-on")
    func evidenceFromTheAddOn() {
        var detector = BrowserMeetingDetector()
        detector.sensorConnected(at: 100)
        detector.receive(
            BrowserMeetingEvent(
                browser: .chrome, provider: .discord, state: .inCall, timestamp: 100,
                title: "Zoom alternatives / Northwind", tabID: 1
            ),
            at: 100
        )
        let evidence = detector.update(
            native: .init(
                browserHoldsMicrophone: true, browserProducesOutput: true,
                windowTitles: ["Discord | #general | Northwind - Google Chrome"]
            ),
            at: 101
        )
        #expect(evidence.provider == .discord)
        #expect(evidence.confidence == .confirmed)
        #expect(evidence.title == "Zoom alternatives / Northwind")
    }
}
