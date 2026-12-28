import Foundation
import PipitCore
import Testing

@Suite("SessionController")
struct SessionControllerTests {
    private static func slackEvidence(confidence: MeetingConfidence) -> ProviderEvidence {
        ProviderEvidence(
            provider: .slack, confidence: confidence, source: .accessibility,
            title: "Engineering", applicationBundleID: "com.tinyspeck.slackmacgap",
            audioBundlePrefixes: ["com.tinyspeck.slackmacgap"]
        )
    }

    private static func genericEvidence(
        confidence: MeetingConfidence, bundleIdentifier: String = "com.example.videochat"
    ) -> ProviderEvidence {
        ProviderEvidence(
            provider: .unknown, confidence: confidence, source: .native,
            meetingID: nil, url: nil, title: "Team call", browser: nil,
            applicationBundleID: bundleIdentifier,
            audioBundlePrefixes: [bundleIdentifier]
        )
    }

    /// Runs a confirmed meeting and then withholds all evidence, returning how
    /// many seconds passed before the meeting was finished.
    private static func secondsUntilFinish(
        _ controller: inout SessionController, step: Double = 0.5, limit: Double = 400
    ) -> Double? {
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let start = 100.0
        _ = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: start, wallClock: wall
        )
        var now = start
        while now - start < limit {
            now += step
            let actions = controller.update(evidence: [], now: now, wallClock: wall)
            if actions.contains(where: { if case .finishRecording = $0 { true } else { false } }) {
                return now - start
            }
        }
        return nil
    }

    @Test("a candidate arms capture before anything reaches disk")
    func aCandidateArmsCaptureBeforeAnythingReachesDisk() async throws {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let actions = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .candidate)], now: 100, wallClock: wall
        )
        #expect(controller.snapshot.state == .candidate)
        guard case .armCapture(let scope, let capturesRemote) = actions.first else {
            Issue.record("expected capture to be armed, got \(actions)")
            return
        }
        #expect(scope == .bundlePrefixes(["org.mozilla.firefox"]))
        #expect(capturesRemote)
        #expect(
            !(actions.contains { if case .commitRecording = $0 { true } else { false } }),
            "a candidate must not create a meeting directory"
        )
    }

    @Test("a provider change between candidate and confirm retargets the tap")
    func aProviderChangeBetweenCandidateAndConfirmRetargetsTheTap() async throws {
        // A generic call arms the tap on the unknown application. When the
        // call turns out to be Meet in Firefox, the tap has to follow, or
        // the meeting records the wrong process for its whole length.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let generic = ProviderEvidence(
            provider: .unknown, confidence: .candidate, source: .native,
            meetingID: nil, url: nil, title: nil, browser: nil,
            applicationBundleID: "com.example.videochat",
            audioBundlePrefixes: ["com.example.videochat"]
        )
        _ = controller.update(evidence: [generic], now: 100, wallClock: wall)
        #expect(controller.snapshot.state == .candidate)

        let actions = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: 104, wallClock: wall
        )
        let retargetIndex = actions.firstIndex { action in
            if case .retargetCapture(let scope) = action {
                return scope == .bundlePrefixes(["org.mozilla.firefox"])
            }
            return false
        }
        let commitIndex = actions.firstIndex {
            if case .commitRecording = $0 { true } else { false }
        }
        guard let retargetIndex, let commitIndex else {
            Issue.record("expected a retarget and a commit, got \(actions)")
            return
        }
        #expect(
            retargetIndex < commitIndex,
            "the tap must follow the provider before the meeting is committed"
        )
    }

    @Test("starting a recording by hand during a candidate keeps the pre-roll")
    func startingARecordingByHandDuringACandidateKeepsThePreRoll() async throws {
        // Slack opens the microphone about twelve seconds before the user
        // joins, so the menu item is often pressed while a candidate is
        // armed. Arming again would throw away the ring.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .candidate)], now: 100, wallClock: wall
        )
        #expect(controller.snapshot.state == .candidate)

        let actions = controller.startManual(
            source: .manual, scope: .anyApplication,
            titles: TitleCandidates(timestampFallback: "manual"),
            now: 104, wallClock: wall
        )
        #expect(controller.snapshot.state == .recording)
        #expect(controller.snapshot.isManual)
        #expect(
            !(actions.contains { if case .armCapture = $0 { true } else { false } }),
            "arming again discards the pre-roll: \(actions)"
        )
        #expect(
            actions.contains { if case .commitRecording = $0 { true } else { false } },
            "the recording still starts: \(actions)"
        )
        // The candidate's process is not named, because it may be outside any
        // list the menu item could carry. The tap follows every application.
        #expect(
            actions.contains { $0 == .retargetCapture(scope: .anyApplication) },
            "the tap must widen to the whole machine, not narrow to a provider: \(actions)"
        )
    }

    @Test("a manual recording arms the remote tap on every application")
    func aManualRecordingArmsTheRemoteTapOnEveryApplication() async throws {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let actions = controller.startManual(
            source: .manual, scope: .anyApplication,
            titles: TitleCandidates(timestampFallback: "manual"),
            now: 100, wallClock: wall
        )
        #expect(actions.first == .armCapture(scope: .anyApplication, capturesRemote: true))
    }

    @Test("confirmation commits the recording and flushes the pre-roll")
    func confirmationCommitsTheRecordingAndFlushesThePreRoll() async throws {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .candidate)], now: 100, wallClock: wall
        )
        let actions = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: 101.5,
            wallClock: wall.addingTimeInterval(1.5)
        )
        #expect(controller.snapshot.state == .recording)
        guard
            let commit = actions.compactMap({ action -> CommitRequest? in
                if case .commitRecording(let request) = action { return request }
                return nil
            }).first
        else {
            Issue.record("expected a commit, got \(actions)")
            return
        }
        #expect(commit.source == .googleMeet)
        #expect(commit.providerMeetingID == "abc-defg-hij")
        #expect(!commit.isProvisional)
    }

    @Test("a call named only by its meeting number takes the calendar's title")
    func aCallNamedOnlyByItsMeetingNumberTakesTheCalendarsTitle() async throws {
        // Zoom's web client titles its tab "Zoom Meeting on Web", so the only
        // thing to name the call by at join is the number in its address.
        func zoom(_ confidence: MeetingConfidence) -> ProviderEvidence {
            ProviderEvidence(
                provider: .zoom, confidence: confidence, source: .browserSensor,
                meetingID: "91234567890", url: "https://app.zoom.us/wc/91234567890/join",
                title: nil, browser: .firefox, applicationBundleID: "org.mozilla.firefox",
                audioBundlePrefixes: ["org.mozilla.firefox"]
            )
        }
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(evidence: [zoom(.candidate)], now: 100, wallClock: wall)
        let commit = controller.update(evidence: [zoom(.confirmed)], now: 101, wallClock: wall)
            .compactMap { action -> CommitRequest? in
                if case .commitRecording(let request) = action { return request }
                return nil
            }.first
        var titles = try #require(commit?.titles)
        #expect(titles.resolved == "Zoom 91234567890")

        // A generated title differs every week, and the number keeps a call
        // with no calendar event under one name.
        titles.ai = "Quarterly planning"
        #expect(titles.resolved == "Zoom 91234567890")
        titles.calendar = "Planning sync"
        #expect(titles.resolved == "Planning sync")
        // The slot a page title fills is still empty, so a name the call
        // reports later is taken.
        titles.applyProvider(title: "Design review", origin: .provider)
        #expect(titles.resolved == "Design review")
    }

    @Test("an abandoned prejoin discards its buffered audio")
    func anAbandonedPrejoinDiscardsItsBufferedAudio() async throws {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .candidate)], now: 100, wallClock: wall
        )
        var actions: [SessionAction] = []
        var now = 100.0
        for _ in 0..<40 {
            now += 30
            actions = controller.update(evidence: [], now: now, wallClock: wall)
            if !actions.isEmpty { break }
        }
        #expect(controller.snapshot.state == .idle)
        guard case .discardCapture = actions.first else {
            Issue.record("expected the candidate to be discarded, got \(actions)")
            return
        }
    }

    @Test("losing the extension mid-meeting does not end the recording")
    func losingTheExtensionMidMeetingDoesNotEndTheRecording() async throws {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: 100, wallClock: wall
        )
        #expect(controller.snapshot.state == .recording)

        // The extension disconnects, and the native path keeps reporting a
        // confirmed meeting from the window title plus microphone state.
        var now = 100.0
        for _ in 0..<60 {
            now += 0.5
            let actions = controller.update(
                evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed, source: .native)],
                now: now, wallClock: wall
            )
            #expect(
                !(actions.contains { if case .finishRecording = $0 { true } else { false } }),
                "native fallback must keep the recording alive"
            )
        }
        #expect(controller.snapshot.state == .recording)
    }

    @Test("a disconnect and rejoin stays one meeting with two runs")
    func aDisconnectAndRejoinStaysOneMeetingWithTwoRuns() async throws {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: 100, wallClock: wall
        )

        // Firefox quits. Evidence disappears entirely.
        var now = 100.0
        var sawReconnecting = false
        var sawPause = false
        for _ in 0..<30 {
            now += 0.5
            let actions = controller.update(evidence: [], now: now, wallClock: wall)
            if actions.contains(where: { $0 == .notify(.reconnecting(provider: .googleMeet)) }) {
                sawReconnecting = true
            }
            if actions.contains(where: { if case .pauseCapture = $0 { true } else { false } }) {
                sawPause = true
            }
            #expect(
                !(actions.contains { if case .finishRecording = $0 { true } else { false } }),
                "must not finish inside the reconnect window"
            )
        }
        #expect(sawReconnecting)
        #expect(sawPause, "the reconnect window is waiting, not meeting, so writing must pause")
        #expect(controller.snapshot.state == .reconnecting)

        // Firefox comes back and rejoins the same meeting.
        now += 1
        let resumed = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: now, wallClock: wall
        )
        #expect(controller.snapshot.state == .recording)
        #expect(controller.snapshot.runCount == 2)
        #expect(
            resumed.contains { if case .beginRun = $0 { true } else { false } },
            "the rejoin should append a run, not start a meeting"
        )
        #expect(
            !(resumed.contains { if case .commitRecording = $0 { true } else { false } }),
            "a rejoin must not create a second meeting"
        )
    }

    @Test("a lost call pauses writing at once and counts down the rejoin window")
    func aLostCallPausesWritingAtOnce() async throws {
        var controller = SessionController(configuration: .init(reconnectWindowSeconds: 30))
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: 100, wallClock: wall
        )
        #expect(controller.endDeadline == nil)

        // The rejoin window is the only wait: the first poll without the call
        // stops writing, and the 15-second pre-roll covers a call that comes
        // straight back.
        let lost = controller.update(evidence: [], now: 101, wallClock: wall)
        #expect(controller.snapshot.state == .reconnecting)
        #expect(lost.contains { if case .pauseCapture = $0 { true } else { false } })
        #expect(controller.endDeadline == 131)

        _ = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: 110, wallClock: wall
        )
        #expect(controller.snapshot.state == .recording)
        #expect(controller.endDeadline == nil)
    }

    @Test("another provider's candidate evidence cannot hold a meeting open")
    func anotherProviderSCandidateEvidenceCannotHoldAMeetingOpen() async throws {
        // After leaving a Meet, Slack idling with the microphone (or any
        // other app producing candidate-level evidence) used to reset the
        // end clock forever, so the recording never finished.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: 100, wallClock: wall
        )
        #expect(controller.snapshot.state == .recording)

        let slackCandidate = ProviderEvidence(
            provider: .slack, confidence: .candidate, source: .native,
            applicationBundleID: "com.tinyspeck.slackmacgap",
            audioBundlePrefixes: ["com.tinyspeck.slackmacgap"]
        )
        var now = 100.0
        var finished = false
        for _ in 0..<400 {
            now += 0.5
            let actions = controller.update(evidence: [slackCandidate], now: now, wallClock: wall)
            if actions.contains(where: { if case .finishRecording = $0 { true } else { false } }) {
                finished = true
                break
            }
        }
        #expect(finished, "the Meet recording must end despite Slack's idle microphone")
    }

    @Test("a meeting that does not come back is finished after the window")
    func aMeetingThatDoesNotComeBackIsFinishedAfterTheWindow() async throws {
        let configuration = SessionController.Configuration()
        var controller = SessionController(configuration: configuration)
        let elapsed = try #require(
            Self.secondsUntilFinish(&controller),
            "the meeting should end once the reconnect window expires"
        )
        #expect(controller.snapshot.state == .idle)
        let waited = configuration.reconnectWindowSeconds
        #expect(elapsed >= waited, "ended too early: \(elapsed)s, expected \(waited)s")
        #expect(elapsed < waited + 1, "ended too late: \(elapsed)s, expected \(waited)s")
    }

    @Test("a shorter configured wait ends the meeting sooner")
    func aShorterConfiguredWaitEndsTheMeetingSooner() async throws {
        // The two waits are settings, so the lifecycle has to read them
        // rather than the numbers it was written against.
        var controller = SessionController(
            configuration: SessionController.Configuration(
                reconnectWindowSeconds: 10
            )
        )
        let elapsed = try #require(
            Self.secondsUntilFinish(&controller),
            "the meeting should end once the configured wait expires"
        )
        #expect(elapsed >= 10, "ended before the configured wait: \(elapsed)s")
        #expect(elapsed < 11, "ignored the configured wait: \(elapsed)s")
    }

    @Test("provider state never stops a manually started recording")
    func providerStateNeverStopsAManuallyStartedRecording() async throws {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.startManual(
            source: .manual, scope: .bundlePrefixes(["org.mozilla.firefox"]),
            titles: TitleCandidates(human: "Ad-hoc call", timestampFallback: "f"),
            now: 100, wallClock: wall
        )
        #expect(controller.snapshot.state == .recording)
        #expect(controller.snapshot.isManual)

        var now = 100.0
        for _ in 0..<600 {
            now += 0.5
            let actions = controller.update(evidence: [], now: now, wallClock: wall)
            #expect(
                !(actions.contains { if case .finishRecording = $0 { true } else { false } }),
                "a manual recording only ends when the user says so"
            )
        }
        #expect(controller.snapshot.state == .recording)

        let stopped = controller.stop(reason: "user_stopped", now: 400)
        #expect(stopped.contains { if case .finishRecording = $0 { true } else { false } })
        #expect(controller.snapshot.state == .idle)
    }

    @Test("an in-person recording captures the microphone only")
    func anInPersonRecordingCapturesTheMicrophoneOnly() async throws {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let actions = controller.startManual(
            source: .inPerson, scope: .bundlePrefixes([]),
            titles: TitleCandidates(timestampFallback: "f"), now: 100, wallClock: wall
        )
        guard case .armCapture(let scope, let capturesRemote) = actions.first else {
            Issue.record("expected capture to be armed, got \(actions)")
            return
        }
        #expect(!capturesRemote)
        #expect(scope.isEmpty)
        #expect(controller.snapshot.source == .inPerson)
    }

    @Test("a provisional unknown call records first and asks after")
    func aProvisionalUnknownCallRecordsFirstAndAsksAfter() async throws {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let actions = controller.startManual(
            source: .genericCall, scope: .bundlePrefixes(["com.example.videochat"]),
            titles: TitleCandidates(window: "Team call", timestampFallback: "f"),
            now: 100, wallClock: wall, isProvisional: true,
            applicationBundleID: "com.example.videochat"
        )
        let commitIndex = try #require(
            actions.firstIndex {
                if case .commitRecording = $0 { return true } else { return false }
            }
        )
        let askIndex = try #require(
            actions.firstIndex {
                if case .askToKeepProvisional = $0 { return true } else { return false }
            }
        )
        #expect(commitIndex < askIndex, "capture must already be running when we ask")

        let discarded = controller.resolveProvisional(
            keep: false, reason: "user_discarded", now: 101
        )
        guard case .discardCapture = discarded.first else {
            Issue.record("declining should discard, got \(discarded)")
            return
        }
    }

    @Test("keeping a provisional recording leaves it running")
    func keepingAProvisionalRecordingLeavesItRunning() async throws {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.startManual(
            source: .genericCall, scope: .bundlePrefixes(["com.example.videochat"]),
            titles: TitleCandidates(timestampFallback: "f"), now: 100, wallClock: wall,
            isProvisional: true, applicationBundleID: "com.example.videochat"
        )
        #expect(controller.resolveProvisional(keep: true, reason: "kept", now: 101) == [])
        #expect(controller.snapshot.state == .recording)
        #expect(!controller.snapshot.isProvisional)
    }

    @Test("paused detection ignores providers but keeps manual recording")
    func pausedDetectionIgnoresProvidersButKeepsManualRecording() async throws {
        var controller = SessionController(policies: ProviderPolicies(detectionPaused: true))
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        #expect(
            controller.update(
                evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: 100, wallClock: wall
            ) == []
        )
        #expect(controller.snapshot.state == .idle)

        let manual = controller.startManual(
            source: .manual, scope: .bundlePrefixes([]),
            titles: TitleCandidates(timestampFallback: "f"), now: 100, wallClock: wall
        )
        #expect(!manual.isEmpty)
    }

    @Test("a discarded provisional is not asked about again during the call")
    func aDiscardedProvisionalIsNotAskedAboutAgainDuringTheCall() async throws {
        // The prompt is raised from evidence, and evidence is reasserted
        // on every poll. With the answer forgotten the session went idle,
        // read the same evidence half a second later and asked again, so
        // the user had to answer once per poll for the length of the call.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let call = Self.genericEvidence(confidence: .confirmed)
        let first = controller.update(evidence: [call], now: 100, wallClock: wall)
        #expect(
            first.contains { if case .askToKeepProvisional = $0 { true } else { false } },
            "an unrecognised call asks"
        )

        let discarded = controller.resolveProvisional(
            keep: false, reason: "user_discarded", now: 101
        )
        guard case .discardCapture = discarded.first else {
            Issue.record("declining should discard, got \(discarded)")
            return
        }

        var now = 101.0
        for _ in 0..<120 {
            now += 0.5
            #expect(
                controller.update(evidence: [call], now: now, wallClock: wall) == [],
                "the answer holds while the application keeps the microphone"
            )
        }
        #expect(controller.snapshot.state == .idle)
    }

    @Test("a later call in the same application asks again")
    func aLaterCallInTheSameApplicationAsksAgain() async throws {
        // The answer is scoped to the call it was asked about, not to the
        // application forever. That is what Never Record This App is for.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let call = Self.genericEvidence(confidence: .confirmed)
        _ = controller.update(evidence: [call], now: 100, wallClock: wall)
        _ = controller.resolveProvisional(keep: false, reason: "user_discarded", now: 101)

        // The call ends: no evidence at all for longer than the grace.
        _ = controller.update(evidence: [], now: 102, wallClock: wall)
        _ = controller.update(evidence: [], now: 110, wallClock: wall)

        let second = controller.update(evidence: [call], now: 400, wallClock: wall)
        #expect(
            second.contains { if case .askToKeepProvisional = $0 { true } else { false } },
            "a new call in the same application is a new question"
        )
    }

    @Test("the answer is about the call the prompt named")
    func theAnswerIsAboutTheCallThePromptNamed() async throws {
        // While the prompt is open, another unrecognised microphone
        // holder can become the strongest evidence. Reading the answer
        // from whatever the evidence had drifted to asked again about the
        // call the user had just answered, and suppressed a call they
        // were never offered for as long as it ran.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let asked = Self.genericEvidence(
            confidence: .confirmed, bundleIdentifier: "com.hnc.Discord.helper"
        )
        let other = Self.genericEvidence(
            confidence: .confirmed, bundleIdentifier: "com.example.videochat"
        )
        _ = controller.update(evidence: [asked], now: 100, wallClock: wall)
        _ = controller.update(evidence: [other, asked], now: 100.5, wallClock: wall)
        _ = controller.resolveProvisional(keep: false, reason: "user_discarded", now: 101)

        #expect(
            controller.update(evidence: [asked], now: 101.5, wallClock: wall) == [],
            "the call the prompt named stays answered"
        )
        let untouched = controller.update(evidence: [other], now: 102, wallClock: wall)
        #expect(
            untouched.contains { if case .commitRecording = $0 { true } else { false } },
            "a call nobody was asked about is still recorded"
        )
    }

    @Test("a helper rotating under the call does not undo the answer")
    func aHelperRotatingUnderTheCallDoesNotUndoTheAnswer() async throws {
        // The same application opens the microphone from .helper on one
        // poll and .helper.Renderer on the next. Compared as raw process
        // identifiers, the answer stopped applying the moment it rotated.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let asked = Self.genericEvidence(
            confidence: .confirmed, bundleIdentifier: "com.hnc.Discord.helper"
        )
        let rotated = Self.genericEvidence(
            confidence: .confirmed, bundleIdentifier: "com.hnc.Discord.helper.Renderer"
        )
        _ = controller.update(evidence: [asked], now: 100, wallClock: wall)
        _ = controller.resolveProvisional(keep: false, reason: "user_discarded", now: 101)
        #expect(
            controller.update(evidence: [rotated], now: 101.5, wallClock: wall) == [],
            "the same application under a different helper is the same answer"
        )
    }

    @Test("declining one call does not suppress another in the same application")
    func decliningOneCallDoesNotSuppressAnotherInTheSameApplication() async throws {
        // Anything running in a tab reports the browser as its
        // application, so an answer scoped to the application alone would
        // stop every meeting in that browser from recording.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let call = Self.genericEvidence(confidence: .confirmed, bundleIdentifier: "org.mozilla.firefox")
        _ = controller.update(evidence: [call], now: 100, wallClock: wall)
        _ = controller.resolveProvisional(keep: false, reason: "user_discarded", now: 101)

        let meet = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: 102, wallClock: wall
        )
        #expect(
            meet.contains { if case .commitRecording = $0 { true } else { false } },
            "a Meet call in the same browser still records"
        )
    }

    @Test("stopping by hand does not start the same call again")
    func stoppingByHandDoesNotStartTheSameCallAgain() async throws {
        // Slack holds the microphone either side of a huddle, and
        // evidence is reasserted on every poll. Stopping left the session
        // idle in front of that evidence, so half a second later it
        // recorded the same call again and the user threw away a
        // one-second meeting after every huddle.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let huddle = Self.slackEvidence(confidence: .confirmed)
        let started = controller.update(evidence: [huddle], now: 100, wallClock: wall)
        #expect(
            started.contains { if case .commitRecording = $0 { true } else { false } },
            "the huddle records"
        )

        let stopped = controller.stop(reason: "user_stopped", now: 200)
        #expect(stopped.contains { if case .finishRecording = $0 { true } else { false } })

        var now = 200.0
        for _ in 0..<120 {
            now += 0.5
            #expect(
                controller.update(evidence: [huddle], now: now, wallClock: wall) == [],
                "the call the user stopped stays stopped while it is still there"
            )
        }
        #expect(controller.snapshot.state == .idle)
    }

    @Test("a later call records after a hand stop")
    func aLaterCallRecordsAfterAHandStop() async throws {
        // The stop is about the call the user stopped, not about the
        // application for the rest of the day.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let huddle = Self.slackEvidence(confidence: .confirmed)
        _ = controller.update(evidence: [huddle], now: 100, wallClock: wall)
        _ = controller.stop(reason: "user_stopped", now: 200)

        // The huddle ends: no evidence at all for longer than the grace.
        _ = controller.update(evidence: [], now: 201, wallClock: wall)
        _ = controller.update(evidence: [], now: 210, wallClock: wall)

        let second = controller.update(evidence: [huddle], now: 400, wallClock: wall)
        #expect(
            second.contains { if case .commitRecording = $0 { true } else { false } },
            "a later huddle is a new meeting"
        )
    }

    @Test("the huddle after the one the user stopped records")
    func theHuddleAfterTheOneTheUserStoppedRecords() async throws {
        // Slack idles on the microphone between huddles, so waiting for
        // the application to go quiet would hold the stop over the next
        // huddle as well: the user leaves one call, joins another, and
        // nothing records. The huddle dropping out of confirmed is what
        // says it is over.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(
            evidence: [Self.slackEvidence(confidence: .confirmed)], now: 100, wallClock: wall
        )
        _ = controller.stop(reason: "user_stopped", now: 200)

        let idling = Self.slackEvidence(confidence: .candidate)
        var now = 200.0
        for _ in 0..<20 {
            now += 0.5
            _ = controller.update(evidence: [idling], now: now, wallClock: wall)
        }
        #expect(controller.snapshot.state == .candidate, "the idle microphone only arms")

        let next = controller.update(
            evidence: [Self.slackEvidence(confidence: .confirmed)], now: now + 0.5,
            wallClock: wall
        )
        #expect(
            next.contains { if case .commitRecording = $0 { true } else { false } },
            "the next huddle is a new meeting"
        )
    }

    @Test(
        "a browser call stopped by hand does not open the microphone again as it ends",
        arguments: [0.0, 180.0]
    )
    func aStoppedBrowserCallDoesNotOpenTheMicrophoneAsItEnds(stayedSeconds: Double) async throws {
        // The detector holds a browser call as a candidate for 12 seconds
        // after the microphone is let go, in case the page is only being
        // refreshed. After a stop by hand that candidate armed capture, and
        // the microphone ran for about half a minute more.
        var detector = BrowserMeetingDetector()
        var controller = SessionController()
        var now = 100.0
        var actions: [SessionAction] = []
        func poll(microphone: Bool, title: String, for seconds: Double) {
            let native = BrowserMeetingDetector.NativeSignals(
                browserHoldsMicrophone: microphone, browserProducesOutput: microphone, windowTitles: [title]
            )
            let end = now + seconds
            while now < end {
                now += 0.5
                let evidence = detector.update(native: native, at: now)
                actions += controller.update(
                    evidence: [evidence], now: now, wallClock: Date(timeIntervalSince1970: 1_787_070_000)
                )
            }
        }
        poll(microphone: true, title: "Meet - jfp-btbt-owm", for: 60)
        #expect(controller.snapshot.state == .recording)
        _ = controller.stop(reason: "user_stopped", now: now)

        actions = []
        poll(microphone: true, title: "Meet - jfp-btbt-owm", for: stayedSeconds)
        poll(microphone: false, title: "Meet - jfp-btbt-owm", for: 6)
        #expect(actions == [], "nothing is armed while the stopped call ends")

        // The next call arms the moment it opens the microphone, so its first
        // seconds are kept.
        poll(microphone: true, title: "Meet - abc-defg-hij", for: 0.5)
        #expect(actions.contains { if case .armCapture = $0 { true } else { false } })
        poll(microphone: true, title: "Meet - abc-defg-hij", for: 30)
        #expect(actions.contains { if case .commitRecording = $0 { true } else { false } })
    }

    @Test("a page refresh during a recorded browser call does not interrupt it")
    func aPageRefreshDuringARecordedBrowserCallDoesNotInterruptIt() async throws {
        var detector = BrowserMeetingDetector()
        var controller = SessionController()
        var now = 100.0
        var actions: [SessionAction] = []
        for (microphone, seconds) in [(true, 60.0), (false, 1.5), (true, 30.0)] {
            let native = BrowserMeetingDetector.NativeSignals(
                browserHoldsMicrophone: microphone, browserProducesOutput: microphone,
                windowTitles: ["Meet - jfp-btbt-owm"]
            )
            let end = now + seconds
            while now < end {
                now += 0.5
                actions += controller.update(
                    evidence: [detector.update(native: native, at: now)], now: now,
                    wallClock: Date(timeIntervalSince1970: 1_787_070_000)
                )
            }
        }
        #expect(controller.snapshot.state == .recording)
        #expect(!actions.contains { if case .pauseCapture = $0 { true } else { false } })
        #expect(controller.snapshot.runCount == 1)
    }

    @Test("stopping one meeting does not stop the next one recording")
    func stoppingOneMeetingDoesNotStopTheNextOneRecording() async throws {
        // Both meetings run in the same browser, so an identity built
        // from the application alone would swallow the second one.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: 100, wallClock: wall
        )
        _ = controller.stop(reason: "user_stopped", now: 200)

        let next = controller.update(
            evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed, meetingID: "zzz-yyyy-xxx")],
            now: 201, wallClock: wall
        )
        #expect(
            next.contains { if case .commitRecording = $0 { true } else { false } },
            "a different meeting in the same browser records"
        )
    }

    @Test("a provider set to never record is left alone")
    func aProviderSetToNeverRecordIsLeftAlone() async throws {
        var policies = ProviderPolicies()
        policies[.googleMeet] = ProviderPolicy(autoStart: .never, autoStop: true)
        var controller = SessionController(policies: policies)
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        #expect(
            controller.update(
                evidence: [DetectionFixtures.meetEvidence(confidence: .confirmed)], now: 100, wallClock: wall
            ) == []
        )
        #expect(controller.snapshot.state == .idle)
    }
    @Test("a candidate that times out is not armed again by the same page")
    func aCandidateThatTimesOutIsNotArmedAgainByTheSamePage() async throws {
        // A browser tab on a provider's home page reported a candidate for
        // two and a half hours. Every ten minutes the candidate timed out,
        // the same evidence armed capture again half a second later, and
        // the microphone and the tap ran all afternoon on a page nobody
        // was meeting in.
        let configuration = SessionController.Configuration()
        var controller = SessionController(configuration: configuration)
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let page = ProviderEvidence(
            provider: .zoom, confidence: .candidate, source: .browserSensor,
            meetingID: nil, url: "https://app.zoom.us/wc", title: nil, browser: .firefox,
            applicationBundleID: "org.mozilla.firefox", audioBundlePrefixes: ["org.mozilla.firefox"]
        )
        var now = 100.0
        var actions = controller.update(evidence: [page], now: now, wallClock: wall)
        #expect(actions.contains { if case .armCapture = $0 { true } else { false } })

        var discarded = false
        while now - 100 <= configuration.candidateTimeoutSeconds + 1 {
            now += 0.5
            actions = controller.update(evidence: [page], now: now, wallClock: wall)
            if actions.contains(where: {
                if case .discardCapture(let reason) = $0 { reason == "candidate_timeout" } else { false }
            }) {
                discarded = true
                break
            }
        }
        #expect(discarded, "a candidate that never confirms is given up")

        var rearmed = false
        for _ in 0..<120 {
            now += 0.5
            actions = controller.update(evidence: [page], now: now, wallClock: wall)
            rearmed = rearmed || actions.contains { if case .armCapture = $0 { true } else { false } }
        }
        #expect(!rearmed, "the page that already timed out must not arm capture again")
        #expect(controller.snapshot.state == .idle)

        // Joining from that page is a meeting, and it records.
        var joined = page
        joined.confidence = .confirmed
        joined.meetingID = "81771591841"
        now += 0.5
        actions = controller.update(evidence: [joined], now: now, wallClock: wall)
        #expect(actions.contains { if case .commitRecording = $0 { true } else { false } })
    }
    // MARK: - a browser call that loses its provider

    private static func zoomInSafari() -> ProviderEvidence {
        ProviderEvidence(
            provider: .zoom, confidence: .confirmed, source: .native,
            title: "Zoom meeting", browser: .safari, applicationBundleID: "com.apple.Safari",
            audioBundlePrefixes: BrowserKind.safari.audioBundlePrefixes
        )
    }

    private static func isFinish(_ action: SessionAction) -> Bool {
        if case .finishRecording = action { true } else { false }
    }

    private static func isCommit(_ action: SessionAction) -> Bool {
        if case .commitRecording = action { true } else { false }
    }

    @Test("a browser call that loses its title but keeps its audio stays one meeting")
    func aBrowserCallThatLosesItsTitleStaysOneMeeting() async throws {
        // The Zoom title can leave Safari's window while the call goes on, for
        // example when the person switches tabs. What is left is Safari's GPU
        // process holding the microphone, which the generic detector reports
        // as an unnamed call. Treating that as a different meeting ended the
        // Zoom recording after two minutes and started a second one.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(evidence: [Self.zoomInSafari()], now: 100, wallClock: wall)
        #expect(controller.snapshot.state == .recording)

        var now = 100.0
        var actions: [SessionAction] = []
        for step in 0..<60 {
            now += 0.5
            let confidence: MeetingConfidence = step < 16 ? .candidate : .confirmed
            let call = Self.genericEvidence(confidence: confidence, bundleIdentifier: "com.apple.WebKit.GPU")
            actions += controller.update(evidence: [call], now: now, wallClock: wall)
        }
        #expect(!actions.contains(where: Self.isFinish), "the Zoom recording must not end")
        #expect(!actions.contains(where: Self.isCommit), "no second recording starts")
        #expect(
            !actions.contains { if case .pauseCapture = $0 { true } else { false } },
            "the call is still going, so writing must not pause"
        )
        #expect(controller.snapshot.state == .recording)
        #expect(controller.snapshot.provider == .zoom)
    }

    @Test("an unnamed call in the same browser resumes a paused meeting")
    func anUnnamedCallInTheSameBrowserResumesAPausedMeeting() async throws {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(evidence: [Self.zoomInSafari()], now: 100, wallClock: wall)
        var now = 100.0
        for _ in 0..<20 {
            now += 0.5
            _ = controller.update(evidence: [], now: now, wallClock: wall)
        }
        #expect(controller.snapshot.state == .reconnecting)

        now += 0.5
        let call = Self.genericEvidence(confidence: .confirmed, bundleIdentifier: "com.apple.WebKit.GPU")
        let actions = controller.update(evidence: [call], now: now, wallClock: wall)
        #expect(!actions.contains(where: Self.isFinish))
        #expect(!actions.contains(where: Self.isCommit))
        #expect(actions.contains(.beginRun(reason: "reconnected")))
        #expect(controller.snapshot.state == .recording)
        #expect(controller.snapshot.provider == .zoom)
    }

    @Test("a call in another application still ends a paused browser meeting")
    func aCallInAnotherApplicationStillEndsAPausedBrowserMeeting() async throws {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(evidence: [Self.zoomInSafari()], now: 100, wallClock: wall)
        var now = 100.0
        for _ in 0..<20 {
            now += 0.5
            _ = controller.update(evidence: [], now: now, wallClock: wall)
        }
        #expect(controller.snapshot.state == .reconnecting)

        now += 0.5
        let actions = controller.update(
            evidence: [Self.genericEvidence(confidence: .confirmed)], now: now, wallClock: wall)
        #expect(actions.contains(where: Self.isFinish))
        #expect(actions.contains(where: Self.isCommit))
    }
}

@Suite("SessionController back-to-back desktop meetings")
struct BackToBackMeetingTests {
    private static func zoomDesktop(join: Int) -> ProviderEvidence {
        ProviderEvidence(
            provider: .zoom, confidence: .confirmed, source: .accessibility,
            applicationBundleID: "us.zoom.xos", audioBundlePrefixes: ["us.zoom.xos"], joinID: join
        )
    }

    @Test("a desktop meeting joined seconds after a stopped one records")
    func aDesktopMeetingJoinedSecondsAfterAStoppedOneRecords() async throws {
        // Desktop meetings carry no code, so the stopped one's answer also
        // matched the next meeting in the app. If that one was joined within
        // the few seconds the answer outlives its call, it was refused for as
        // long as it ran and nothing of it was recorded.
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(evidence: [Self.zoomDesktop(join: 1)], now: 100, wallClock: wall)
        _ = controller.stop(reason: "user_stopped", now: 200)
        #expect(controller.update(evidence: [Self.zoomDesktop(join: 1)], now: 201, wallClock: wall) == [])
        _ = controller.update(evidence: [], now: 202, wallClock: wall)

        let next = controller.update(evidence: [Self.zoomDesktop(join: 2)], now: 203, wallClock: wall)
        #expect(next.contains { if case .commitRecording = $0 { true } else { false } })
    }

    @Test("the window detector's numbers let the meeting after a stopped one record")
    func theWindowDetectorsNumbersLetTheNextMeetingRecord() async throws {
        var detector = MeetingWindowDetector()
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        var now = 100.0
        var actions: [SessionAction] = []
        func poll(_ observation: MeetingWindowObservation, for seconds: Double) {
            let end = now + seconds
            while now < end {
                now += 0.5
                detector.update(
                    observation: observation, holdsMicrophone: observation.hasMeetingWindow,
                    producesOutput: observation.hasMeetingWindow, at: now
                )
                let inMeeting = detector.state == .joined || detector.state == .leaving
                actions += controller.update(
                    evidence: inMeeting ? [Self.zoomDesktop(join: detector.joinCount)] : [], now: now, wallClock: wall
                )
            }
        }
        let meeting = MeetingWindowObservation(hasMeetingWindow: true, isInMeeting: true)
        poll(meeting, for: 30)
        #expect(controller.snapshot.state == .recording)
        _ = controller.stop(reason: "user_stopped", now: now)
        actions = []
        poll(meeting, for: 30)
        #expect(actions == [], "the stopped meeting stays stopped")
        poll(.noWindow, for: 3)
        poll(meeting, for: 2)
        #expect(actions.contains { if case .commitRecording = $0 { true } else { false } })
    }

    private static func isFinish(_ action: SessionAction) -> Bool {
        if case .finishRecording = action { true } else { false }
    }

    private static func isCommit(_ action: SessionAction) -> Bool {
        if case .commitRecording = action { true } else { false }
    }

    /// Zoom's evidence carries no meeting code, so without the join number a
    /// second meeting started within the reconnect window was taken for the
    /// first and renamed it.
    @Test("a second Zoom meeting joined inside the reconnect window is a new recording")
    func aSecondJoinIsANewMeeting() {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(evidence: [Self.zoomDesktop(join: 1)], now: 100, wallClock: wall)
        #expect(controller.snapshot.state == .recording)
        var now = 100.0
        for _ in 0..<20 {
            now += 0.5
            _ = controller.update(evidence: [], now: now, wallClock: wall)
        }
        #expect(controller.snapshot.state == .reconnecting)
        now += 0.5
        let actions = controller.update(evidence: [Self.zoomDesktop(join: 2)], now: now, wallClock: wall)
        #expect(actions.contains(where: Self.isFinish))
        #expect(actions.contains(where: Self.isCommit))
    }

    /// The next meeting's waiting room is reported while the first is still
    /// recording; its name belongs to the next meeting.
    @Test("a waiting room for the next join does not rename the meeting being recorded")
    func nextJoinDoesNotRename() {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        var first = Self.zoomDesktop(join: 1)
        first.title = "Standup"
        _ = controller.update(evidence: [first], now: 100, wallClock: wall)
        var next = Self.zoomDesktop(join: 2)
        next.confidence = .candidate
        next.title = "Design review"
        _ = controller.update(evidence: [next], now: 100.5, wallClock: wall)
        #expect(controller.snapshot.title == "Standup")
    }

    @Test("the same Zoom join coming back inside the reconnect window resumes the recording")
    func theSameJoinResumes() {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(evidence: [Self.zoomDesktop(join: 1)], now: 100, wallClock: wall)
        var now = 100.0
        for _ in 0..<20 {
            now += 0.5
            _ = controller.update(evidence: [], now: now, wallClock: wall)
        }
        now += 0.5
        let actions = controller.update(evidence: [Self.zoomDesktop(join: 1)], now: now, wallClock: wall)
        #expect(!actions.contains(where: Self.isFinish))
        #expect(!actions.contains(where: Self.isCommit))
        #expect(controller.snapshot.state == .recording)
    }
}

@Suite("SessionController one missed poll")
struct OneMissedPollTests {
    private static let zoom = ProviderEvidence(
        provider: .zoom, confidence: .confirmed, source: .accessibility,
        applicationBundleID: "us.zoom.xos", audioBundlePrefixes: ["us.zoom.xos"], joinID: 1
    )
    private static let discord = ProviderEvidence(
        provider: .discord, confidence: .confirmed, source: .native,
        applicationBundleID: "com.hnc.Discord", audioBundlePrefixes: ["com.hnc.Discord"]
    )

    private static func isFinish(_ action: SessionAction) -> Bool {
        if case .finishRecording = action { true } else { false }
    }

    /// Zoom outranks an open Discord channel. A single poll where Zoom's
    /// evidence is missing used to hand the recording to Discord at once.
    @Test("one poll without the recorded meeting's evidence does not hand the recording to another call")
    func oneMissedPollKeepsTheMeeting() {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(evidence: [Self.zoom, Self.discord], now: 100, wallClock: wall)
        #expect(controller.snapshot.provider == .zoom)
        let missed = controller.update(evidence: [Self.discord], now: 100.5, wallClock: wall)
        #expect(!missed.contains(where: Self.isFinish))
        let back = controller.update(evidence: [Self.zoom, Self.discord], now: 101, wallClock: wall)
        #expect(!back.contains(where: Self.isFinish))
        #expect(controller.snapshot.provider == .zoom)
        #expect(controller.snapshot.state == .recording)
    }

    @Test("the recorded meeting gone past the grace lets the other call take over")
    func goneForGoodHandsOver() {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        _ = controller.update(evidence: [Self.zoom, Self.discord], now: 100, wallClock: wall)
        var finished = false
        var now = 100.0
        for _ in 0..<20 {
            now += 0.5
            if controller.update(evidence: [Self.discord], now: now, wallClock: wall).contains(where: Self.isFinish) {
                finished = true
            }
        }
        #expect(finished)
        #expect(controller.snapshot.provider == .discord)
    }
}

@Suite("SessionController start notice")
struct StartNoticeTests {
    /// A Slack huddle on the web is first reported by Slack's main window,
    /// named after whichever conversation is open there, and that name is
    /// provisional until the huddle's own window reports.
    @Test("the start notice leaves out a name that is only provisional")
    func provisionalNameIsNotAnnounced() {
        var controller = SessionController()
        let huddle = ProviderEvidence(
            provider: .slack, confidence: .confirmed, source: .browserSensor, title: "general",
            titleOrigin: .provisional, browser: .chrome, applicationBundleID: "com.google.Chrome",
            audioBundlePrefixes: ["com.google.Chrome"]
        )
        let actions = controller.update(
            evidence: [huddle], now: 100, wallClock: Date(timeIntervalSince1970: 1_787_070_000))
        #expect(actions.contains(.notify(.startedRecording(provider: .slack, title: nil))))
    }
}

@Suite("ReconnectMatcher")
struct ReconnectMatcherTests {
    @Test("the same meeting ID resumed quickly merges automatically")
    func theSameMeetingIDResumedQuicklyMergesAutomatically() async throws {
        let matcher = ReconnectMatcher()
        let start = Date(timeIntervalSince1970: 1_787_070_000)
        let earlier = ReconnectMatcher.Candidate(
            meetingID: "a", provider: .googleMeet, providerMeetingID: "abc-defg-hij",
            url: "https://meet.google.com/abc-defg-hij",
            startedAt: start, endedAt: start.addingTimeInterval(600)
        )
        let later = ReconnectMatcher.Candidate(
            meetingID: "b", provider: .googleMeet, providerMeetingID: "abc-defg-hij",
            url: "https://meet.google.com/abc-defg-hij?authuser=0",
            startedAt: start.addingTimeInterval(690)
        )
        guard case .sameMeeting = matcher.compare(earlier, later) else {
            Issue.record("expected an automatic merge, got \(matcher.compare(earlier, later))")
            return
        }
    }

    @Test("a weak match is offered to the user instead of guessed")
    func aWeakMatchIsOfferedToTheUserInsteadOfGuessed() async throws {
        let matcher = ReconnectMatcher()
        let start = Date(timeIntervalSince1970: 1_787_070_000)
        let earlier = ReconnectMatcher.Candidate(
            meetingID: "a", provider: .slack, title: "Engineering",
            startedAt: start, endedAt: start.addingTimeInterval(300)
        )
        let later = ReconnectMatcher.Candidate(
            meetingID: "b", provider: .slack, title: "Engineering",
            startedAt: start.addingTimeInterval(420)
        )
        guard case .possible = matcher.compare(earlier, later) else {
            Issue.record("expected a suggestion, got \(matcher.compare(earlier, later))")
            return
        }
    }

    @Test("different meeting IDs are never merged")
    func differentMeetingIDsAreNeverMerged() async throws {
        let matcher = ReconnectMatcher()
        let start = Date(timeIntervalSince1970: 1_787_070_000)
        let earlier = ReconnectMatcher.Candidate(
            meetingID: "a", provider: .googleMeet, providerMeetingID: "abc-defg-hij",
            startedAt: start, endedAt: start.addingTimeInterval(60)
        )
        let later = ReconnectMatcher.Candidate(
            meetingID: "b", provider: .googleMeet, providerMeetingID: "zzz-zzzz-zzz",
            startedAt: start.addingTimeInterval(90)
        )
        #expect(matcher.compare(earlier, later) == .unrelated)
    }

    @Test("a long gap is a new meeting whatever the evidence says")
    func aLongGapIsANewMeetingWhateverTheEvidenceSays() async throws {
        let matcher = ReconnectMatcher()
        let start = Date(timeIntervalSince1970: 1_787_070_000)
        let earlier = ReconnectMatcher.Candidate(
            meetingID: "a", provider: .zoom, providerMeetingID: "81771591841",
            startedAt: start, endedAt: start.addingTimeInterval(600)
        )
        let later = ReconnectMatcher.Candidate(
            meetingID: "b", provider: .zoom, providerMeetingID: "81771591841",
            startedAt: start.addingTimeInterval(600 + 3_600)
        )
        #expect(matcher.compare(earlier, later) == .unrelated)
    }
}

@Suite("MeetingContinuation")
struct MeetingContinuationTests {
    @Test("a rejoined meeting links to the earlier one without moving audio")
    func aRejoinedMeetingLinksToTheEarlierOneWithoutMovingAudio() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = MeetingRepository(root: root)
        let start = Date(timeIntervalSince1970: 1_787_070_000)

        let first = try repository.createMeeting(
            source: .googleMeet, provider: .googleMeet, startedAt: start,
            titles: TitleCandidates(provider: "Weekly sync", timestampFallback: "f"), now: start
        )
        _ = try first.store.updateMetadata { metadata in
            metadata.providerMeetingID = "abc-defg-hij"
            metadata.endedAt = start.addingTimeInterval(600)
            metadata.durationSeconds = 600
        }
        let second = try repository.createMeeting(
            source: .googleMeet, provider: .googleMeet,
            startedAt: start.addingTimeInterval(690),
            titles: TitleCandidates(provider: "Weekly sync", timestampFallback: "f"),
            now: start.addingTimeInterval(690)
        )
        _ = try second.store.updateMetadata { $0.providerMeetingID = "abc-defg-hij" }

        let matcher = ReconnectMatcher()
        let earlier = ReconnectMatcher.Candidate(
            meetingID: first.metadata.id, provider: .googleMeet,
            providerMeetingID: "abc-defg-hij",
            startedAt: start, endedAt: start.addingTimeInterval(600)
        )
        let later = ReconnectMatcher.Candidate(
            meetingID: second.metadata.id, provider: .googleMeet,
            providerMeetingID: "abc-defg-hij",
            startedAt: start.addingTimeInterval(690)
        )
        guard case .sameMeeting = matcher.compare(earlier, later) else {
            Issue.record("a rejoin with the same meeting ID should merge")
            return
        }

        // Both directories survive a merge: combining is a link, not a copy.
        #expect(FileManager.default.fileExists(atPath: first.store.layout.root.path))
        #expect(FileManager.default.fileExists(atPath: second.store.layout.root.path))
    }
}

@Suite("Discord yields to other meetings")
struct DiscordYieldsTests {
    /// People stay connected to a Discord voice channel for hours. The add-on's
    /// evidence outranks a desktop app's at equal confidence, which kept such a
    /// channel recording when a Zoom meeting started in the app.
    @Test("a meeting in another app wins over a Discord channel connected in the browser")
    func otherMeetingWins() {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let discord = ProviderEvidence(
            provider: .discord, confidence: .confirmed, source: .browserSensor, title: "General / Northwind",
            browser: .chrome, applicationBundleID: "com.google.Chrome", audioBundlePrefixes: ["com.google.Chrome"]
        )
        let zoom = ProviderEvidence(
            provider: .zoom, confidence: .confirmed, source: .accessibility,
            applicationBundleID: "us.zoom.xos", audioBundlePrefixes: ["us.zoom.xos"]
        )
        _ = controller.update(evidence: [discord, zoom], now: 100, wallClock: wall)
        #expect(controller.snapshot.provider == .zoom)
    }
}

@Suite("Discord ranks above an unrecognised call")
struct DiscordAboveUnknownTests {
    /// An app Pipit does not recognise holding the microphone past the generic
    /// dwell (a noise filter, a virtual device, a game's voice chat) is not a
    /// reason to end a Discord call and ask about a "Call" instead.
    @Test("a Discord call keeps recording when an unrecognised app holds the microphone")
    func discordBeatsUnknown() {
        var controller = SessionController()
        let wall = Date(timeIntervalSince1970: 1_787_070_000)
        let discord = ProviderEvidence(
            provider: .discord, confidence: .confirmed, source: .browserSensor, title: "General / Northwind",
            browser: .chrome, applicationBundleID: "com.google.Chrome", audioBundlePrefixes: ["com.google.Chrome"]
        )
        let other = ProviderEvidence(
            provider: .unknown, confidence: .confirmed, source: .native,
            applicationBundleID: "com.example.voice", audioBundlePrefixes: ["com.example.voice"]
        )
        _ = controller.update(evidence: [discord, other], now: 100, wallClock: wall)
        #expect(controller.snapshot.provider == .discord)

        var desktop = SessionController()
        let app = ProviderEvidence(
            provider: .discord, confidence: .confirmed, source: .native,
            applicationBundleID: "com.hnc.Discord", audioBundlePrefixes: ["com.hnc.Discord"]
        )
        _ = desktop.update(evidence: [other, app], now: 100, wallClock: wall)
        #expect(desktop.snapshot.provider == .discord)
    }
}

@Suite("Newer call wins between Discord and an unrecognised call")
struct NewerCallWinsTests {
    private static let wall = Date(timeIntervalSince1970: 1_787_070_000)
    private static let discord = ProviderEvidence(
        provider: .discord, confidence: .confirmed, source: .browserSensor, title: "General / Northwind",
        browser: .chrome, applicationBundleID: "com.google.Chrome", audioBundlePrefixes: ["com.google.Chrome"]
    )

    private static func call(_ app: String, _ confidence: MeetingConfidence = .confirmed) -> ProviderEvidence {
        ProviderEvidence(
            provider: .unknown, confidence: confidence, source: .native,
            applicationBundleID: app, audioBundlePrefixes: [app]
        )
    }

    /// Connected to a Discord channel all day, someone takes a call in an app
    /// Pipit does not recognise: the call they just picked up is the one to
    /// record.
    @Test("a call that starts while a Discord channel is open is recorded")
    func callAfterDiscordWins() {
        var controller = SessionController()
        _ = controller.update(evidence: [Self.discord], now: 100, wallClock: Self.wall)
        #expect(controller.snapshot.provider == .discord)
        _ = controller.update(evidence: [Self.discord, Self.call("com.example.phone")], now: 200, wallClock: Self.wall)
        #expect(controller.snapshot.provider == .unknown)
    }

    /// An app that holds the microphone all day, such as a noise filter, was
    /// there before the Discord call and does not interrupt it.
    @Test("a Discord call that starts while an unrecognised app holds the microphone is recorded")
    func discordAfterCallWins() {
        var controller = SessionController()
        _ = controller.update(evidence: [Self.call("com.example.filter")], now: 100, wallClock: Self.wall)
        _ = controller.update(
            evidence: [Self.call("com.example.filter"), Self.discord], now: 200, wallClock: Self.wall)
        #expect(controller.snapshot.provider == .discord)
    }

    /// A noise filter opens the real microphone as the browser opens its
    /// virtual one, so the generic detector first sees it a poll or two after
    /// the add-on reports Discord, and confirms it after its dwell. Seen that
    /// close together, the two started together and Discord keeps recording.
    @Test("an unrecognised app that starts with the Discord call does not take over")
    func startedTogetherKeepsDiscord() {
        var controller = SessionController()
        _ = controller.update(evidence: [Self.discord], now: 100, wallClock: Self.wall)
        let filter = "com.example.filter"
        _ = controller.update(
            evidence: [Self.discord, Self.call(filter, .candidate)], now: 101, wallClock: Self.wall)
        _ = controller.update(evidence: [Self.discord, Self.call(filter)], now: 125, wallClock: Self.wall)
        #expect(controller.snapshot.provider == .discord)
    }

    /// An always-on filter, an older Discord channel and a new call, reported
    /// in the generic detector's order (by bundle identifier): the new call is
    /// recorded whatever order the evidence arrives in.
    @Test("with a filter, a Discord channel and a new call, the new call is recorded in any order")
    func threeCallsAreOrderedTotally() {
        let filter = Self.call("ai.example.filter")
        let phone = Self.call("com.example.phone")
        for order in [[filter, phone, Self.discord], [Self.discord, phone, filter], [phone, filter, Self.discord]] {
            var controller = SessionController()
            _ = controller.update(evidence: [filter], now: 100, wallClock: Self.wall)
            _ = controller.update(evidence: [filter, Self.discord], now: 110, wallClock: Self.wall)
            #expect(controller.snapshot.provider == .discord)
            let actions = controller.update(evidence: order, now: 300, wallClock: Self.wall)
            #expect(controller.snapshot.provider == .unknown)
            #expect(String(describing: actions).contains("com.example.phone"))
            #expect(!String(describing: actions).contains("ai.example.filter"))
        }
    }
}
