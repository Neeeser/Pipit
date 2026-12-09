import AppKit
import Foundation
import PipitCore
import PipitServices
import Testing

@testable import PipitUI

/// The two searches of the meetings window, apart from where the keys land,
/// which `MeetingsWindowRenderTests` checks with the window drawn.
@Suite("Transcript find")
@MainActor
struct TranscriptFindTests {
    /// Command-F on a meeting still being processed opened nothing, then the
    /// find field appeared with the transcript and took the keys from
    /// whatever was being typed, such as the notes.
    @Test("finding in a meeting with no transcript yet does nothing")
    func noTranscriptNoSearch() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent("Meetings")
        let started = Date(timeIntervalSince1970: 1_787_070_000)
        let created = try MeetingRepository(root: archive).createMeeting(
            source: .slackHuddle, provider: .slack, startedAt: started,
            titles: TitleCandidates(provider: "Planning", timestampFallback: "f"), now: started
        )
        let runtime = PipitRuntime(settingsDirectory: root)
        var settings = runtime.settings
        settings.storageRootPath = archive.path
        runtime.update(settings: settings)
        let detail = MeetingReviewModel(runtime: runtime, meetingID: created.metadata.id)
        #expect(detail.combinedLines.isEmpty)

        detail.beginSearch()

        #expect(!detail.isSearching)
        #expect(detail.findFieldFocusRequests == 0)
    }

    /// Caps Lock is a modifier flag too, so comparing the flags whole missed
    /// both shortcuts while it was on.
    @Test("the find shortcuts are recognised with Caps Lock on, and not with other modifiers")
    func shortcutsIgnoreCapsLock() throws {
        func key(_ flags: NSEvent.ModifierFlags, _ characters: String = "f") throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                    context: nil, characters: characters, charactersIgnoringModifiers: characters,
                    isARepeat: false, keyCode: 3))
        }
        #expect(WindowManager.findShortcut(for: try key(.command)) == .findInTranscript)
        #expect(WindowManager.findShortcut(for: try key([.command, .capsLock], "F")) == .findInTranscript)
        #expect(WindowManager.findShortcut(for: try key([.command, .option])) == .searchMeetings)
        #expect(WindowManager.findShortcut(for: try key([.command, .option, .capsLock], "F")) == .searchMeetings)
        #expect(WindowManager.findShortcut(for: try key([.command, .shift], "F")) == nil)
        #expect(WindowManager.findShortcut(for: try key([.command, .control])) == nil)
        #expect(WindowManager.findShortcut(for: try key([])) == nil)
        #expect(WindowManager.findShortcut(for: try key(.command, "g")) == nil)
    }
}
