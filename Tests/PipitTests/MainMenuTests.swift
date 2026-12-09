import AppKit
import Testing

@testable import PipitUI

/// The menu bar's commands, which are also how their keys are found.
@Suite("Main menu")
@MainActor
struct MainMenuTests {
    /// Command-F finds in the open transcript and Option-Command-F goes to
    /// the meetings search, the split Mail makes between Find and Mailbox
    /// Search. Both are listed under Edit > Find so the second key can be
    /// discovered.
    @Test("Edit > Find lists finding in the transcript and searching meetings, with their keys")
    func findCommandsAreListed() throws {
        let app = NSApplication.shared
        let saved = app.mainMenu
        defer { app.mainMenu = saved }
        let target = NSObject()
        MainMenu.install(
            target: target, showAbout: Selector(("about:")), showSettings: Selector(("settings:")),
            reportProblem: Selector(("report:")), findInTranscript: Selector(("findInTranscript:")),
            searchMeetings: Selector(("searchMeetings:"))
        )
        let edit = try #require(app.mainMenu?.items.first { $0.submenu?.title == "Edit" }?.submenu)
        let find = try #require(edit.items.first { $0.title == "Find" }?.submenu)
        let items = find.items.map { ($0.title, $0.keyEquivalent, $0.keyEquivalentModifierMask, $0.action) }
        #expect(items.count == 2)
        #expect(items.first?.0 == "Find in Transcript")
        #expect(items.first?.1 == "f")
        #expect(items.first?.2 == [.command])
        #expect(items.first?.3 == Selector(("findInTranscript:")))
        #expect(items.last?.0 == "Search Meetings")
        #expect(items.last?.1 == "f")
        #expect(items.last?.2 == [.command, .option])
        #expect(items.last?.3 == Selector(("searchMeetings:")))
    }
}
