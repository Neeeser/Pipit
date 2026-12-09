import Foundation
import PipitCore
import Testing

/// The window-title fallback ties the browser's open microphone to a provider
/// page it can see. These are pages it must not tie it to: the microphone was
/// opened by something else.
@Suite("BrowserMeetingDetector fallback stray calls")
struct BrowserFallbackStrayCallTests {
    private static func holding(_ titles: [String]) -> BrowserMeetingDetector.NativeSignals {
        .init(browserHoldsMicrophone: true, browserProducesOutput: true, windowTitles: titles)
    }

    @Test("a Zoom page that is not a meeting page is not a call, even with the microphone open")
    func aZoomSignInPageIsNotACall() async throws {
        var detector = BrowserMeetingDetector()
        var now = 100.0
        var evidence = ProviderEvidence.idle(provider: .unknown, source: .native)
        // A Meet tab left waiting in the background keeps the microphone open
        // while the front tab is Zoom's sign-in page.
        while now <= 160 {
            evidence = detector.update(native: Self.holding(["Sign In | Zoom"]), at: now)
            now += 5
        }
        #expect(evidence.confidence != .confirmed)
    }

    @Test("a Meet page the add-on reports as left is not a call when the microphone opens for something else")
    func aLeftMeetPageIsNotACall() async throws {
        var detector = BrowserMeetingDetector()
        var now = 100.0
        detector.sensorConnected(at: now)
        var evidence = ProviderEvidence.idle(provider: .unknown, source: .native)
        // The meeting is over: Meet's "You left the meeting" screen keeps the
        // meeting's title, and the add-on reports that tab as ended. Another
        // tab then opens the microphone.
        while now <= 160 {
            detector.receive(
                BrowserMeetingEvent(
                    browser: .chrome, provider: .googleMeet, state: .ended, timestamp: now,
                    meetingID: "abc-defg-hij", tabID: 5, leftCall: true
                ),
                at: now
            )
            evidence = detector.update(native: Self.holding(["Meet - abc-defg-hij"]), at: now)
            now += 5
        }
        #expect(evidence.confidence != .confirmed)
    }

    @Test("a Meet meeting the add-on saw end stays over after its page moves on")
    func aLeftMeetingStaysOverAfterThePageMovesOn() async throws {
        var detector = BrowserMeetingDetector()
        var now = 100.0
        detector.sensorConnected(at: now)
        func report(_ state: BrowserMeetingState) {
            detector.receive(
                BrowserMeetingEvent(
                    browser: .chrome, provider: .googleMeet, state: state, timestamp: now,
                    meetingID: "abc-defg-hij", tabID: 5, leftCall: state == .ended
                ),
                at: now
            )
        }
        // Left: Meet keeps the microphone open for a while after the call.
        for _ in 0..<12 {
            report(.ended)
            _ = detector.update(native: Self.holding(["Meet - abc-defg-hij"]), at: now)
            now += 5
        }
        // The page moves on and reads as browsing; the microphone is still open.
        var evidence = ProviderEvidence.idle(provider: .unknown, source: .native)
        for _ in 0..<12 {
            report(.browsing)
            evidence = detector.update(native: Self.holding(["Meet - abc-defg-hij"]), at: now)
            now += 5
        }
        #expect(evidence.confidence != .confirmed)

        // Rejoining the same meeting is a call again.
        for _ in 0..<6 {
            report(.inCall)
            evidence = detector.update(native: Self.holding(["Meet - abc-defg-hij"]), at: now)
            now += 5
        }
        #expect(evidence.provider == .googleMeet)
        #expect(evidence.confidence == .confirmed)
    }

    @Test("a page unload is not leaving the call, so the title still records a rejoin the add-on misses")
    func anUnloadIsNotLeaving() async throws {
        var detector = BrowserMeetingDetector()
        var now = 100.0
        detector.sensorConnected(at: now)
        // A refresh sends ended without the page having shown the left screen.
        detector.receive(
            BrowserMeetingEvent(
                browser: .chrome, provider: .googleMeet, state: .ended, timestamp: now,
                meetingID: "abc-defg-hij", tabID: 5
            ),
            at: now
        )
        var evidence = ProviderEvidence.idle(provider: .unknown, source: .native)
        while now <= 160 {
            evidence = detector.update(native: Self.holding(["Meet - abc-defg-hij"]), at: now)
            now += 5
        }
        #expect(evidence.provider == .googleMeet)
        #expect(evidence.confidence == .confirmed)
    }

    @Test("a Meet call titled by its name stays over once the add-on saw it end")
    func aNamedMeetingStaysOver() async throws {
        var detector = BrowserMeetingDetector()
        var now = 100.0
        detector.sensorConnected(at: now)
        var evidence = ProviderEvidence.idle(provider: .unknown, source: .native)
        while now <= 160 {
            detector.receive(
                BrowserMeetingEvent(
                    browser: .chrome, provider: .googleMeet, state: .ended, timestamp: now,
                    meetingID: "abc-defg-hij", title: "Meet - Northwind Daily", tabID: 5, leftCall: true
                ),
                at: now
            )
            evidence = detector.update(native: Self.holding(["Meet - Northwind Daily"]), at: now)
            now += 5
        }
        #expect(evidence.confidence != .confirmed)
    }

    @Test("a bare Zoom Meeting title is a meeting page")
    func aBareZoomMeetingTitleIsAMeetingPage() {
        let parsed = BrowserWindowTitle.parse("Zoom Meeting")
        #expect(parsed?.provider == .zoom)
        #expect(parsed?.isLanding == false)
        #expect(parsed?.isMeetingPage == true)
        #expect(BrowserWindowTitle.parse("Sign In | Zoom")?.isLanding == true)
    }

    @Test("a Meet page with no word from the add-on is still a call on the microphone alone")
    func aMeetPageWithoutTheAddOnIsStillACall() async throws {
        var detector = BrowserMeetingDetector()
        var now = 100.0
        var evidence = ProviderEvidence.idle(provider: .unknown, source: .native)
        while now <= 160 {
            evidence = detector.update(native: Self.holding(["Meet - abc-defg-hij"]), at: now)
            now += 5
        }
        #expect(evidence.provider == .googleMeet)
        #expect(evidence.confidence == .confirmed)
    }
}
