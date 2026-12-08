import Foundation
import PipitCore
import Testing

@Suite("Never record")
struct NeverRecordTests {
    private static func evidence(
        _ provider: MeetingProvider, app: String, browser: BrowserKind? = nil
    ) -> ProviderEvidence {
        ProviderEvidence(
            provider: provider, confidence: .confirmed, source: browser == nil ? .accessibility : .browserSensor,
            browser: browser, applicationBundleID: app, audioBundlePrefixes: [app]
        )
    }

    /// "Is this a meeting?" saves Never under the app's main identifier. Apps
    /// that now have a detector of their own used to reach that prompt through
    /// the generic one, so a person who answered Never for one has it listed
    /// and must not be recorded by the new detector after an update.
    @Test("an app on the never list is not recorded, whichever detector found the call")
    func neverListedAppIsDropped() {
        let zoom = Self.evidence(.zoom, app: "us.zoom.xos")
        #expect(zoom.isNeverRecorded(neverRecord: ["us.zoom.xos"]))
        #expect(!zoom.isNeverRecorded(neverRecord: ["com.example.other"]))
        // The list names the app; the evidence may name the helper holding
        // the microphone.
        let helper = Self.evidence(.zoom, app: "us.zoom.xos.helper.Audio")
        #expect(helper.isNeverRecorded(neverRecord: ["us.zoom.xos"]))
        // The old prompt saved whichever process held the microphone, which
        // can be a helper under the app's audio prefix.
        let zoom2 = Self.evidence(.zoom, app: "us.zoom.xos")
        #expect(zoom2.isNeverRecorded(neverRecord: ["us.zoom.xos.audiohost"]))
        #expect(!zoom2.isNeverRecorded(neverRecord: ["us.zoom.xosother"]))
        // Any of the app's identifiers counts: Teams has a classic app too.
        let teams = Self.evidence(.teams, app: "com.microsoft.teams2")
        #expect(teams.isNeverRecorded(neverRecord: ["com.microsoft.teams"]))
        // Teams' helper, saved by the old prompt when it held the microphone.
        #expect(teams.isNeverRecorded(neverRecord: ["com.microsoft.teams2.modulehost"]))
    }

    /// A browser on the list was a call on some site the add-on does not read.
    /// It says nothing about a meeting site the add-on reports in that browser.
    @Test("a browser on the never list does not stop a meeting the add-on reports")
    func browserEvidenceIsKept() {
        let meet = Self.evidence(.googleMeet, app: "com.google.Chrome", browser: .chrome)
        #expect(!meet.isNeverRecorded(neverRecord: ["com.google.Chrome"]))
    }
}
