import AppKit
import Foundation
import PipitCore
import PipitServices
import SwiftUI
import Testing

@testable import PipitUI

/// An invented archive and a way to draw a window over it, shared by the
/// suites below and the processing steps drawings.
///
/// Set `PIPIT_RENDER_DIR` to a folder to keep the drawings as PNG files.
@MainActor
enum WindowRender {
    private static let summary = GeneratedSummary(
        overview: "The team checked whether the beta can open to the waitlist on Thursday. Sign-up and "
            + "payments are ready; the offline sync bug is the one blocker, with a fix expected Wednesday.",
        topics: [
            GeneratedSummary.Topic(
                title: "Offline sync bug", at: 20,
                points: [
                    "Edits made offline on two devices are lost when both reconnect",
                    "The merge step replaces the record instead of merging fields",
                ],
                actionItems: [
                    GeneratedSummary.ActionItem(
                        task: "Ship the fix for lost offline edits", owner: "Marcus Lee", due: "Wed, Nov 4", at: 37)
                ]
            ),
            GeneratedSummary.Topic(
                title: "Waitlist invites", at: 60,
                points: ["2,140 people are on the waitlist", "Two waves keep support load manageable"],
                actionItems: [
                    GeneratedSummary.ActionItem(
                        task: "Send the first 500 invites", owner: "Priya Shah", due: "Thu, Nov 5", at: 80)
                ]
            ),
        ]
    )

    private static let turns: [(key: String, track: CaptureTrack, text: String)] = [
        (SpeakerLabel.localUser, .mic, "Hey"),
        ("remote-001_speaker_00", .remote, "Hi, can you hear me all right? I just switched headsets."),
        (SpeakerLabel.localUser, .mic, "Loud and clear. Shall we start with the sync bug?"),
        (
            "remote-001_speaker_01", .remote,
            "Sure. The short version is that edits made offline on two devices get lost when both of them "
                + "reconnect, because the merge step replaces the whole record instead of merging fields."
        ),
        ("remote-001_speaker_00", .remote, "Do we have a fix in review yet, or is that still being written?"),
        (
            "remote-001_speaker_01", .remote,
            "It is in review now. I expect to ship it on Wednesday if the tests on the web app pass."
        ),
        ("remote-001_speaker_02", .remote, "Then the waitlist invites can go out Thursday as planned."),
        (SpeakerLabel.localUser, .mic, "Good. Let's send the first five hundred and watch support email."),
    ]

    static func makeArchive(root: URL) throws -> (runtime: PipitRuntime, open: String, others: [String]) {
        let archive = root.appendingPathComponent("Meetings")
        let made = try PipelineFixtures.makeRecordedMeeting(root: archive, source: .slackHuddle, seconds: 100)
        let started = made.metadata.startedAt
        let utterances = Self.turns.enumerated().map { index, turn in
            Utterance(
                id: "u\(index)", start: Double(index) * 12, end: Double(index) * 12 + 10,
                track: turn.track, rawSpeakerLabel: turn.key, speakerKey: turn.key,
                text: turn.text, chunkID: "c1", model: "m"
            )
        }
        try made.store.writeCanonicalTranscript(CanonicalTranscript(generatedAt: started, utterances: utterances))
        var map = SpeakerMap()
        map.assign("Priya Shah", to: "remote-001_speaker_00")
        map.assign("Marcus Lee", to: "remote-001_speaker_01")
        try made.store.writeSpeakerMap(map)
        _ = try made.store.updateMetadata {
            $0.titles = TitleCandidates(provider: "Beta check-in", timestampFallback: "f")
            $0.processing = ProcessingStatus(state: .complete, updatedAt: started)
        }
        let document = SummaryDocument(
            summary: Self.summary.summaryMarkdown, generatedNotes: Self.summary.notesMarkdown
        )
        try made.store.writeSummary(document.markdown, structure: Self.summary)
        _ = try AudioCompactor().compact(store: made.store)

        var others: [String] = []
        let extra: [(String, MeetingSource, Double)] = [
            ("Design review", .googleMeet, -3_600),
            ("Hiring sync", .zoom, -86_400),
            ("Roadmap planning", .googleMeet, -90_000),
            ("Customer call", .slackHuddle, -200_000),
        ]
        for (title, source, offset) in extra {
            let meeting = try RuntimeFixtures.makeMeeting(
                root: root, clusters: ["remote-001_speaker_00", "remote-001_speaker_01"], source: source,
                title: title, startedAt: started.addingTimeInterval(offset)
            )
            others.append(meeting.id)
        }

        let runtime = PipitRuntime(settingsDirectory: root)
        var settings = runtime.settings
        settings.storageRootPath = archive.path
        settings.localUserName = "Sam Rivera"
        runtime.update(settings: settings)
        return (runtime, made.metadata.id, others)
    }

    static let looks: [(String, NSAppearance.Name)] = [("dark", .darkAqua), ("light", .aqua)]

    /// Lays a view out in a window built the way the app builds its
    /// split-view windows, and writes it to `PIPIT_RENDER_DIR` when that is
    /// set, or else to `folder` when one is given. Returns the file written.
    ///
    /// A window rather than a bare hosting view: a split view's panes draw
    /// nothing offscreen without one.
    @discardableResult
    static func render(
        _ content: some View, size: CGSize, appearance: NSAppearance.Name, name: String, folder: URL? = nil
    ) async throws -> URL? {
        let window = WindowManager.makeSplitWindow(
            title: "Render", size: size, content: content, autosaveName: "PipitRenderTest"
        )
        window.appearance = NSAppearance(named: appearance)
        window.setContentSize(size)
        // Ordered in but out of sight: a split view built by SwiftUI lays out
        // and draws its columns only once its window is ordered in.
        return try await capture(window, name: name, folder: folder)
    }

    /// Draws a window the app built, out of sight, and writes it as
    /// `render` does. Closes the window.
    @discardableResult
    static func capture(_ window: NSWindow, name: String, folder: URL? = nil) async throws -> URL? {
        window.hasShadow = false
        orderInOutOfSight(window)
        defer { window.close() }
        guard let view = window.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        #expect(view.fittingSize.width > 0, "\(name) did not lay out")
        guard
            let output = ProcessInfo.processInfo.environment["PIPIT_RENDER_DIR"].map({ URL(fileURLWithPath: $0) })
                ?? folder
        else { return nil }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        // From the window server rather than `cacheDisplay`, which draws the
        // columns of a SwiftUI split view and its sidebar material as blank.
        // `-o` leaves out the shadow, so the file is the window alone.
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        let file = output.appendingPathComponent("\(name).png")
        capture.arguments = ["-x", "-o", "-l\(window.windowNumber)", file.path]
        try capture.run()
        capture.waitUntilExit()
        return file
    }

    /// Orders a window in behind the desktop.
    ///
    /// A split view built by SwiftUI lays out and draws its columns only once
    /// its window is ordered in. macOS keeps part of a titled window on a
    /// screen however far off it is placed, so an off-screen origin still drew
    /// a strip of the window over whatever the person running the tests was
    /// using. Below the desktop it is covered by everything, and the capture
    /// still reads it, because it asks the window server for this one window.
    static func orderInOutOfSight(_ window: NSWindow) {
        window.animationBehavior = .none
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
    }

}

/// The windows drawn whole, at a quarter of the screen and at full screen, in
/// both appearances, for a person to look at with `PIPIT_RENDER_DIR` set.
///
/// The check on each drawing is only that the window laid out, and the suite
/// draws dozens of full windows, about a minute of a pull request's test run.
/// It runs on the push to main, which still catches a window that no longer
/// lays out.
@Suite("Window drawings", .tags(.slow))
@MainActor
struct WindowDrawingTests {
    @Test("the window lays out with one meeting open and with several selected")
    func theWindowLaysOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let built = try WindowRender.makeArchive(root: root)
        let model = MeetingsWindowModel(runtime: built.runtime)
        await model.reload()

        let sizes: [(String, CGSize)] = [
            ("quarter", CGSize(width: 900, height: 640)), ("full", CGSize(width: 1_728, height: 1_080)),
        ]
        let states: [(String, () -> Void)] = [
            (
                "transcript",
                {
                    model.select(built.open, extending: false)
                    model.tab = .transcript
                }
            ),
            (
                "summary",
                {
                    model.select(built.open, extending: false)
                    model.tab = .summary
                }
            ),
            (
                "trim",
                {
                    model.select(built.open, extending: false)
                    model.tab = .transcript
                    model.detail?.beginTrimming()
                    model.detail?.moveTrimEdge(.start, to: 9)
                    model.detail?.moveTrimEdge(.end, to: 88)
                }
            ),
            (
                "multiselect",
                {
                    model.detail?.cancelTrimming()
                    model.select(built.open, extending: false)
                    for id in built.others.prefix(3) { model.select(id, extending: true) }
                }
            ),
            (
                // The filter button filled in and the tag above the list.
                "narrowed",
                {
                    model.select(built.open, extending: false)
                    model.filter = .unnamed
                    model.sourceFilter = .slackHuddle
                }
            ),
        ]
        for (state, apply) in states {
            apply()
            for _ in 0..<40 where model.detail?.combinedLines.isEmpty ?? false {
                try await Task.sleep(for: .milliseconds(50))
            }
            for (sizeName, size) in sizes {
                for (look, appearance) in WindowRender.looks {
                    try await WindowRender.render(
                        MeetingsWindowView(model: model), size: size, appearance: appearance,
                        name: "window-\(state)-\(sizeName)-\(look)")
                }
            }
        }
    }

    @Test("every Settings pane lays out, dark and light")
    func everySettingsPaneLaysOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let runtime = PipitRuntime(settingsDirectory: root)
        let model = SettingsModel(runtime: runtime, storedKeyLookup: { _ in false })
        for pane in SettingsPane.allCases {
            model.pane = pane
            for (look, appearance) in WindowRender.looks {
                try await WindowRender.render(
                    SettingsView(model: model), size: CGSize(width: 760, height: 600), appearance: appearance,
                    name: "settings-\(pane.rawValue)-\(look)")
            }
        }
    }

    @Test("the People window lays out with one person and with several selected, dark and light")
    func thePeopleWindowLaysOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let runtime = try WindowRender.makeArchive(root: root).runtime
        let store = try #require(runtime.speakerStore)
        var ids: [IdentityID] = []
        for (name, organization) in [
            ("Priya Shah", "Northwind"), ("Marcus Lee", "Northwind"), ("Jordan Ellis", nil), ("Avery Tran", nil),
        ] {
            ids.append(try await store.createPerson(name: name, organization: organization).id)
        }
        let model = PeopleDirectoryModel(runtime: runtime)
        await model.reload()
        for (state, selected) in [("one", Array(ids.prefix(1))), ("several", Array(ids.prefix(3)))] {
            model.select(selected[0], extending: false)
            for id in selected.dropFirst() { model.select(id, extending: true) }
            for (look, appearance) in WindowRender.looks {
                try await WindowRender.render(
                    PeopleDirectoryView(model: model), size: CGSize(width: 900, height: 600), appearance: appearance,
                    name: "people-\(state)-\(look)")
            }
        }
    }

    /// One step only: Setup chooses the step it opens on when it appears, so
    /// a step set beforehand does not survive into the drawing.
    @Test("Setup lays out, dark and light")
    func setupLaysOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let model = SetupModel(runtime: PipitRuntime(settingsDirectory: root), install: { _, _ in })
        for (look, appearance) in WindowRender.looks {
            try await WindowRender.render(
                SetupWizardView(model: model, onFinish: {}), size: CGSize(width: 760, height: 580),
                appearance: appearance, name: "setup-\(look)")
        }
    }

    @Test("Setup's model step lays out its engines in the shared model rows")
    func setupModelStepLaysOut() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let runtime = PipitRuntime(settingsDirectory: root)
        var settings = runtime.settings
        settings.processing.transcription = .local
        runtime.update(settings: settings)
        let model = SetupModel(runtime: runtime, install: { _, _ in })
        for (look, appearance) in WindowRender.looks {
            try await WindowRender.render(
                ModelsStep(model: model).padding(24), size: CGSize(width: 560, height: 520),
                appearance: appearance, name: "setup-models-\(look)")
        }
    }
}

/// Checks on the meetings window that need it drawn: where the keys go when it
/// opens, and what the player bar's fill covers.
@Suite("Meetings window render")
@MainActor
struct MeetingsWindowRenderTests {
    /// Typing in a freshly opened window renamed the meeting: the split view
    /// handed the first key view to the title field rather than the search
    /// field, and Space stopped playing because a field with text held it.
    @Test("opening the window gives the keys to the search field, not the meeting's title")
    func theSearchFieldHasTheKeys() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let built = try WindowRender.makeArchive(root: root)
        let model = MeetingsWindowModel(runtime: built.runtime)
        await model.reload()
        model.select(built.open, extending: false)
        let window = WindowManager.makeMeetingsWindow(
            content: MeetingsWindowView(model: model), autosaveName: "PipitRenderTest")
        WindowRender.orderInOutOfSight(window)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        let editor = window.firstResponder as? NSTextView
        #expect(editor?.string != "Beta check-in", "the title field holds the keys")
    }

    /// Command-F opened the find strip, but typing went on into the sidebar's
    /// search field: the strip asked SwiftUI for focus and the request was
    /// dropped.
    @Test("finding in the transcript gives the keys to the find field, not the sidebar's search")
    func findTakesTheKeys() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let built = try WindowRender.makeArchive(root: root)
        let model = MeetingsWindowModel(runtime: built.runtime)
        await model.reload()
        let window = WindowManager.makeMeetingsWindow(
            content: MeetingsWindowView(model: model), autosaveName: "PipitRenderTest")
        WindowRender.orderInOutOfSight(window)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        // Selected after the window is up, the order the app opens it in.
        model.select(built.open, extending: false)
        try await Task.sleep(for: .milliseconds(400))
        let detail = try #require(model.detail)
        #expect(
            Self.focusedPlaceholder(in: window) == "Search", "opening a meeting took the keys from the search field")

        detail.beginSearch()
        try await Task.sleep(for: .milliseconds(400))

        #expect(Self.focusedPlaceholder(in: window) == "Find in transcript")

        // A second press, with the strip already up and the keys elsewhere,
        // takes them back too.
        window.makeFirstResponder(nil)
        detail.beginSearch()
        try await Task.sleep(for: .milliseconds(200))
        #expect(Self.focusedPlaceholder(in: window) == "Find in transcript")
    }

    /// The first Command-F after launch opened the strip with the keys still
    /// in the sidebar: the field was asked to take them before SwiftUI had put
    /// it in the window, gave up, and did not try again once it was there.
    @Test("the find field takes the keys once it is in a window, when it was asked before")
    func findFieldWaitsForItsWindow() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let field = FocusableTextField.Field()
        field.placeholderString = "Find in transcript"
        field.takeFocus()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 40), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        WindowRender.orderInOutOfSight(window)
        defer { window.close() }
        window.contentView?.addSubview(field)

        #expect(Self.focusedPlaceholder(in: window) == "Find in transcript")
    }

    /// Command-F belongs to the transcript, so the sidebar's search needs a
    /// key of its own: Option-Command-F, as in Mail. It takes the keys back
    /// from the find field, and brings a hidden sidebar back to do it.
    @Test("searching meetings gives the keys to the sidebar's search, even from the find field or a hidden sidebar")
    func searchMeetingsTakesTheKeys() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let built = try WindowRender.makeArchive(root: root)
        for sidebar in [NavigationSplitViewVisibility.all, .detailOnly] {
            let model = MeetingsWindowModel(runtime: built.runtime)
            await model.reload()
            model.select(built.open, extending: false)
            let window = WindowManager.makeMeetingsWindow(
                content: MeetingsWindowView(model: model, sidebar: sidebar), autosaveName: "PipitRenderTest")
            WindowRender.orderInOutOfSight(window)
            defer { window.close() }
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(400))
            let detail = try #require(model.detail)
            detail.beginSearch()
            try await Task.sleep(for: .milliseconds(300))
            #expect(Self.focusedPlaceholder(in: window) == "Find in transcript")

            model.focusSearchField()
            try await Task.sleep(for: .milliseconds(600))

            #expect(Self.focusedPlaceholder(in: window) == "Search", "sidebar \(sidebar)")
        }
    }

    /// Option-Command-F did nothing once a click had put the keys in the find
    /// field or in the transcript's text: SwiftUI still counted the search
    /// field as focused, so asking for it again moved nothing.
    @Test("searching meetings takes the keys back after a click into the find field or the transcript")
    func searchMeetingsAfterAClick() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let built = try WindowRender.makeArchive(root: root)
        let model = MeetingsWindowModel(runtime: built.runtime)
        await model.reload()
        model.select(built.open, extending: false)
        let window = WindowManager.makeMeetingsWindow(
            content: MeetingsWindowView(model: model), autosaveName: "PipitRenderTest")
        WindowRender.orderInOutOfSight(window)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        let detail = try #require(model.detail)
        // The strip open, and the keys back in the search field.
        detail.beginSearch()
        try await Task.sleep(for: .milliseconds(300))
        model.focusSearchField()
        try await Task.sleep(for: .milliseconds(300))
        #expect(Self.focusedPlaceholder(in: window) == "Search")

        let content = try #require(window.contentView)
        let clicked: [(String, NSView?)] = [
            (
                "the find field",
                Self.descendants(of: content).first { ($0 as? NSTextField)?.placeholderString == "Find in transcript" }
            ),
            ("a transcript paragraph", Self.descendants(of: content).first { $0 is TranscriptTextView }),
        ]
        for (name, view) in clicked {
            let target = try #require(view, "no \(name) in the window")
            // What a click does: AppKit moves the first responder itself.
            window.makeFirstResponder(target)
            try await Task.sleep(for: .milliseconds(200))
            #expect(Self.focusedPlaceholder(in: window) != "Search", "the click into \(name) did not take the keys")

            model.focusSearchField()
            try await Task.sleep(for: .milliseconds(300))

            #expect(Self.focusedPlaceholder(in: window) == "Search", "after a click into \(name)")
        }
    }

    private static func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    /// The placeholder of the text field being typed into, if one is.
    private static func focusedPlaceholder(in window: NSWindow) -> String? {
        let editor = window.firstResponder as? NSTextView
        return (editor?.delegate as? NSTextField)?.placeholderString
    }

    /// The player bar's fill once reached under the floating sidebar and
    /// showed in the gap below it and beside it, so the sidebar looked laid
    /// on top of the bar. The gap should be the page colour all the way down.
    @Test("the player bar's fill stays out of the gap around the sidebar")
    func playerBarStaysBesideTheSidebar() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let built = try WindowRender.makeArchive(root: root)
        let model = MeetingsWindowModel(runtime: built.runtime)
        await model.reload()
        model.select(built.open, extending: false)
        for _ in 0..<40 where model.detail?.playback.hasAudio != true {
            try await Task.sleep(for: .milliseconds(50))
        }
        for (look, appearance) in WindowRender.looks {
            let file = try await WindowRender.render(
                MeetingsWindowView(model: model), size: CGSize(width: 900, height: 640), appearance: appearance,
                name: "gap-\(look)", folder: root)
            let image = try #require(file.flatMap { NSImage(contentsOf: $0) })
            let bitmap = try #require(image.representations.first as? NSBitmapImageRep)
            let scale = CGFloat(bitmap.pixelsWide) / 900
            // Half way into the gap left of the sidebar: once beside the
            // transcript, once beside the player bar, clear of the corner.
            let x = Int(4 * scale)
            let besideTranscript = try #require(bitmap.colorAt(x: x, y: Int(320 * scale)))
            let besideBar = try #require(bitmap.colorAt(x: x, y: Int((640 - 40) * scale)))
            #expect(
                besideBar.isClose(to: besideTranscript),
                "\(look): the gap beside the bar is \(besideBar), beside the transcript \(besideTranscript)")
        }
    }

    /// macOS 26 rounds a window with a toolbar much more than one without,
    /// and the split-view windows looked rounder than the windows beside them.
    @Test("the split-view windows keep the corner of a window without a toolbar")
    func splitWindowsUseTheSmallCorner() throws {
        guard #available(macOS 26.0, *) else { return }
        let window = WindowManager.makeSplitWindow(
            title: "Corner", size: NSSize(width: 400, height: 300), content: Text("")
        )
        defer { window.close() }
        #expect(window is SmallCornerWindow)
        #expect(window.value(forKey: "_cornerRadius") as? CGFloat == SmallCornerWindow.cornerRadius)
    }

    /// On screen, macOS 26 filled the toolbar strip above the content with
    /// the titlebar's own grey, so the top of each window showed a band the
    /// content's background did not reach. The test process never draws that
    /// band, so this checks the setting that keeps it away.
    @Test("the split-view windows draw no titlebar band above the content")
    func splitWindowsHaveNoTitlebarBand() throws {
        guard #available(macOS 26.0, *) else { return }
        let window = WindowManager.makeSplitWindow(
            title: "Band", size: NSSize(width: 400, height: 300), content: Text("")
        )
        defer { window.close() }
        #expect(window.titlebarAppearsTransparent)
    }
}

extension NSColor {
    /// Equal to within a step of each channel, which the window server's
    /// colour matching can move.
    fileprivate func isClose(to other: NSColor) -> Bool {
        guard let mine = usingColorSpace(.sRGB), let theirs = other.usingColorSpace(.sRGB) else { return false }
        let step: CGFloat = 1.5 / 255
        return abs(mine.redComponent - theirs.redComponent) <= step
            && abs(mine.greenComponent - theirs.greenComponent) <= step
            && abs(mine.blueComponent - theirs.blueComponent) <= step
    }
}
