import Foundation
import PipitCore
import Testing

@Suite("BrowserMeetingDetector Teams lobby")
struct BrowserTeamsLobbyTests {
    @Test("a Teams lobby the add-on reports is not confirmed by the window title, whatever the address")
    func teamsLobbyIsNotConfirmedByTheTitle() async throws {
        var detector = BrowserMeetingDetector()
        var now = 100.0
        detector.sensorConnected(at: now)
        var evidence = ProviderEvidence.idle(provider: .unknown, source: .native)
        // The calendar join and the /v2/ app carry no meeting number, so the
        // add-on reports the lobby with no meeting ID.
        while now <= 200 {
            detector.receive(
                BrowserMeetingEvent(
                    browser: .chrome, provider: .teams, state: .waiting, timestamp: now,
                    meetingID: nil, tabID: 5
                ),
                at: now
            )
            evidence = detector.update(
                native: .init(
                    browserHoldsMicrophone: true, browserProducesOutput: true,
                    windowTitles: ["Meet | Weekly planning | Microsoft Teams"]),
                at: now
            )
            now += 5
        }
        #expect(evidence.confidence != .confirmed)
    }
}
