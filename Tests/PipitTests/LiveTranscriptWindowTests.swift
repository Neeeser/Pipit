import AppKit
import SwiftUI
import Testing

@testable import PipitCore
@testable import PipitServices
@testable import PipitUI

/// A settled line heard on a track.
private struct Said {
    let text: String
    let start: Double
    let end: Double
    let track: CaptureTrack

    init(_ text: String, _ start: Double, _ end: Double, _ track: CaptureTrack) {
        (self.text, self.start, self.end, self.track) = (text, start, end, track)
    }
}

/// The live window's chat rows, the speaker circles, and the window itself.
@MainActor
@Suite("Live transcript window")
struct LiveTranscriptWindowTests {
    private func model(_ lines: [Said]) -> LiveTranscriptModel {
        let model = LiveTranscriptModel()
        for line in lines { say(line, to: model) }
        return model
    }

    private func say(_ line: Said, to model: LiveTranscriptModel) {
        model.apply(.init(text: line.text, isFinal: true, start: line.start, end: line.end), track: line.track)
    }

    @Test("one speaker's lines a few seconds apart share a turn, and a long pause starts a new one")
    func turnsByPause() {
        let model = model([
            Said("First thought.", 1, 3, .mic),
            Said("Second thought.", 4, 6, .mic),
            Said("After a break.", 20, 22, .mic),
        ])
        #expect(LiveChatRow.rows(for: model).map(\.startsTurn) == [true, false, true])
    }

    @Test("call audio no speaker pass has covered yet is never merged into one turn")
    func unlabelledLinesStayApart() {
        let model = model([
            Said("One voice.", 1, 3, .remote),
            Said("Maybe another voice.", 3.5, 5, .remote),
        ])
        #expect(LiveChatRow.rows(for: model).map(\.startsTurn) == [true, true])
    }

    @Test("a note starts its own turn and ends the speaker's")
    func noteBreaksTurn() {
        let model = model([Said("Before the note.", 1, 3, .mic)])
        model.advance(to: 3.5)
        model.addNote("check pricing")
        model.apply(.init(text: "After the note.", isFinal: true, start: 4, end: 6), track: .mic)
        #expect(LiveChatRow.rows(for: model).map(\.startsTurn) == [true, true, true])
    }

    @Test("search keeps only the lines that contain the words, each under its own name")
    func searchFilters() {
        let model = model([
            Said("The pricing page is waiting.", 1, 3, .mic),
            Said("Docs are done.", 4, 6, .mic),
            Said("Pricing again.", 7, 9, .mic),
        ])
        let rows = LiveChatRow.rows(for: model, matching: "pricing")
        #expect(rows.map(\.line.text) == ["The pricing page is waiting.", "Pricing again."])
        #expect(rows.allSatisfy { $0.startsTurn })
    }

    @Test("a speaker's circle shows initials, a numbered speaker's number, or nothing")
    func initials() {
        #expect(LiveChatRow.initials(of: "Ada Park") == "AP")
        #expect(LiveChatRow.initials(of: "me") == "M")
        #expect(LiveChatRow.initials(of: "Speaker 2") == "2")
        #expect(LiveChatRow.initials(of: "Speaker") == "")
    }

    @Test("the live window is a standard window people can move, resize, minimize and close")
    func standardWindow() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window = LiveTranscriptWindow.make(
            model: LiveTranscriptModel(), keepsOnTop: .constant(false), openMeeting: { _ in })
        #expect(window.styleMask.isSuperset(of: [.titled, .closable, .miniaturizable, .resizable]))
        #expect(!(window is NSPanel))
    }

    @Test("the title is the meeting's, over how long it has been recording, and follows both")
    func titleFollowsTheMeeting() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let model = LiveTranscriptModel()
        let window = LiveTranscriptWindow.make(model: model, keepsOnTop: .constant(false), openMeeting: { _ in })
        #expect(window.title == "Live Transcript")

        model.begin(title: "Weekly check-in", meetingID: "m1")
        model.setState(.live)
        model.advance(to: 65)
        try await Task.sleep(for: .milliseconds(50))
        #expect(window.title == "Weekly check-in")
        #expect(window.subtitle == "Recording \(Format.duration(65))")
    }

    @Test("pinned, the window stays above other apps and follows into a full-screen meeting")
    func keepOnTop() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window = LiveTranscriptWindow.make(
            model: LiveTranscriptModel(), keepsOnTop: .constant(false), openMeeting: { _ in })

        LiveTranscriptWindow.apply(keepsOnTop: true, hiddenFromSharing: true, to: window)
        #expect(window.level == .floating)
        #expect(window.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]))
        #expect(window.sharingType == .none)

        LiveTranscriptWindow.apply(keepsOnTop: false, hiddenFromSharing: false, to: window)
        #expect(window.level == .normal)
        #expect(!window.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(window.sharingType == .readOnly)
    }

    @Test("settings saved before the pin existed open with the window unpinned")
    func pinDefaultsOff() throws {
        let data = Data(#"{"isEnabled": true}"#.utf8)
        let settings = try JSONDecoder().decode(LiveTranscriptSettings.self, from: data)
        #expect(!settings.keepsWindowOnTop)
    }

    @Test("the window stops redrawing once new words have faded in, so an open window costs no CPU")
    func stillOnceWordsSettle() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let model = LiveTranscriptModel()
        model.begin(title: "Idle check", meetingID: "idle")
        model.setState(.live)
        let host = LayoutCountingHost(
            rootView: LiveTranscriptView(model: model, keepsOnTop: .constant(false), openMeeting: { _ in }))
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 400),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.contentView = host
        WindowRender.orderInOutOfSight(panel)
        defer { panel.orderOut(nil) }

        for words in ["One", "One two", "One two three", "One two three four."] {
            model.apply(.init(text: words, isFinal: words.hasSuffix("."), start: 1, end: 3), track: .mic)
            try await Task.sleep(for: .milliseconds(80))
        }
        try await Task.sleep(for: .seconds(1))
        let settled = host.layouts
        try await Task.sleep(for: .seconds(1))

        #expect(host.layouts - settled < 3)
    }

}

/// The live window drawn during a call, for a person to look at.
@MainActor
@Suite("Live transcript window drawing", .tags(.slow))
struct LiveTranscriptWindowRenderTests {
    /// A call in progress, drawn in both appearances for a person to look at
    /// with `PIPIT_RENDER_DIR` set. Synthetic lines only.
    @Test("the window lays out during a call")
    func drawsDuringACall() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let model = LiveTranscriptModel()
        model.localUserName = "Sam Rivera"
        model.begin(title: "Weekly launch check-in", meetingID: "render")
        model.setState(.live)
        let said: [Said] = [
            Said("Okay, let's start with where the launch checklist stands.", 1, 4, .mic),
            Said("Docs are done. The pricing page is still waiting on legal.", 5, 9, .remote),
            Said("When did legal say they would get back to us?", 10, 13, .mic),
            Said("Friday at the latest. I'll chase them tomorrow morning.", 14, 18, .remote),
            Said("The beta group sent forty-two bug reports last week, most of them about sync.", 19, 25, .remote),
        ]
        for line in said {
            model.apply(.init(text: line.text, isFinal: true, start: line.start, end: line.end), track: line.track)
        }
        model.label(
            turns: [.init(start: 4.5, end: 18.5, speaker: "live-1"), .init(start: 18.5, end: 26, speaker: "live-2")],
            names: ["live-1": "Ada Park"]
        )
        model.advance(to: 27)
        model.addNote("Ask about the waitlist")
        model.apply(.init(text: "Three of them are blocking the", isFinal: false, start: 28, end: 30), track: .remote)
        model.advance(to: 31)

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let window = LiveTranscriptWindow.make(model: model, keepsOnTop: .constant(true), openMeeting: { _ in })
            window.appearance = NSAppearance(named: appearance)
            let name = "live-window-" + (appearance == .aqua ? "light" : "dark")
            try await WindowRender.capture(window, name: name)
        }
    }
}

/// Counts the layout passes SwiftUI asks of its host. A running animation asks
/// for one on every frame; a still view asks for none.
@MainActor
private final class LayoutCountingHost<Content: View>: NSHostingView<Content> {
    var layouts = 0

    override func layout() {
        layouts += 1
        super.layout()
    }
}
