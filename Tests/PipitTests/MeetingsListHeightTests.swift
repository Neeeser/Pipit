import AppKit
import Foundation
import PipitCore
import SwiftUI
import Testing

@testable import PipitServices
@testable import PipitUI

/// The sidebar list gives every row one height so it can add up the whole
/// list's height before drawing. A row taller than that would be cut off, so
/// the height has to be at least the tallest a row can come out.
@MainActor
@Suite("Meetings list heights")
struct MeetingsListHeightTests {
    private func row(
        speakers: Int = 0, state: ProcessingState = .complete, interrupted: Bool = false,
        title: String = "Weekly planning", source: MeetingSource = .googleMeet
    ) -> MeetingRow {
        MeetingRow(
            summary: MeetingSummary(
                id: UUID().uuidString, directory: URL(fileURLWithPath: "/tmp/m"), title: title,
                startedAt: Date(timeIntervalSince1970: 1_700_000_000), durationSeconds: 1_800,
                source: source, provider: .unknown, processingState: state, wasInterrupted: interrupted,
                hasTranscript: state == .complete
            ),
            speakers: (0..<speakers).map {
                MeetingRowSpeaker(
                    key: "speaker_\($0)", displayName: "Person \($0)", identityID: IdentityID(Int64($0 + 1)))
            },
            notes: ""
        )
    }

    /// The room above and below a row's line, as rows had before they had a set height.
    private let rowPadding: Double = 10

    private func height(of view: some View, width: CGFloat) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: width))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 10)
        return host.fittingSize.height
    }

    private var folder: FolderRow {
        FolderRow(
            folder: MeetingFolder(name: "Standup", tintIndex: 0), meetingCount: 3, newestAt: nil,
            totalDuration: 0, regulars: []
        )
    }

    @Test("no row comes out taller than the height every row is given")
    func noRowComesOutTallerThanTheFixedHeight() {
        let long = String(repeating: "A very long meeting title ", count: 8)
        let cases: [(String, MeetingRow, FolderRow?)] = [
            ("plain", row(), nil),
            ("three faces", row(speakers: 3), nil),
            ("three faces and a folder", row(speakers: 3), folder),
            ("still processing", row(state: .transcribing), folder),
            ("needs attention", row(state: .failed, interrupted: true), nil),
            ("a long title", row(speakers: 3, title: long), folder),
        ]
        for (name, meeting, tag) in cases {
            let natural = height(
                of: MeetingRowLine(row: meeting, subtitle: "Wed 10:30 AM · 1h 4m · Recording", folder: tag),
                width: 240
            )
            #expect(
                natural <= MeetingsListMetrics.rowHeight - rowPadding,
                "\(name) came out \(natural) points tall in a row \(MeetingsListMetrics.rowHeight) points tall"
            )
        }
    }

    @Test("a heading with a very long title stays on one line")
    func aLongHeadingStaysOnOneLine() {
        let title = String(repeating: "Weekly planning with the whole team ", count: 6)
        let natural = height(of: MeetingsSectionHeading(title: title).label, width: 240)
        // The room above the text is what is left of the heading's height.
        #expect(
            natural <= MeetingsListMetrics.headingHeight - 10,
            "the heading's text came out \(natural) points tall, which is more than one line")
    }
}

/// What the person saw: a scroll bar that started short and kept changing size
/// as they scrolled, because the list only knew the height of the rows it had
/// drawn.
@MainActor
@Suite("Meetings list scroll bar")
struct MeetingsListScrollBarTests {
    private func meetings(_ count: Int) -> [MeetingRow] {
        (0..<count).map { index in
            MeetingRow(
                summary: MeetingSummary(
                    id: "meeting-\(index)", directory: URL(fileURLWithPath: "/tmp/meeting-\(index)"),
                    title: "Meeting \(index)",
                    startedAt: Date(timeIntervalSince1970: 1_700_000_000 - Double(index) * 20_000),
                    durationSeconds: 600, source: .googleMeet, provider: .unknown,
                    processingState: .complete, wasInterrupted: false, hasTranscript: true
                ),
                // Faces on some rows and not others, which is what made row
                // heights differ.
                speakers: (0..<(index % 4)).map {
                    MeetingRowSpeaker(
                        key: "speaker_\($0)", displayName: "Person \($0)", identityID: IdentityID(Int64($0 + 1)))
                },
                notes: ""
            )
        }
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let found = scrollView(in: child) { return found }
        }
        return nil
    }

    @Test("the scroll bar is the same size at the top, the middle and the bottom")
    func theScrollBarDoesNotChangeSize() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = MeetingsWindowModel(runtime: RuntimeFixtures.makeRuntime(root: root))
        model.rows = meetings(2_000)
        let sections = model.sections
        let layout = MeetingsListLayout(
            rowCounts: sections.map(\.rows.count),
            headingHeight: MeetingsListMetrics.headingHeight,
            rowHeight: MeetingsListMetrics.rowHeight,
            bottomInset: MeetingsListMetrics.bottomInset
        )

        let host = NSHostingView(rootView: MeetingsSidebarList(model: model, sections: sections))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 700), styleMask: [.titled],
            backing: .buffered, defer: false
        )
        // The test owns the window; closing it must not release it a second time.
        window.isReleasedWhenClosed = false
        window.contentView = host
        WindowRender.orderInOutOfSight(window)
        defer { window.close() }
        func settle() async { try? await Task.sleep(for: .milliseconds(150)) }
        await settle()
        host.layoutSubtreeIfNeeded()

        let scroll = try #require(scrollView(in: host))
        var heights: [Double] = []
        for fraction in [0.0, 0.25, 0.5, 0.9, 1.0, 0.1, 0.6] {
            let maxOffset = max(0, Double(scroll.documentView?.frame.height ?? 0) - 700)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: maxOffset * fraction))
            scroll.reflectScrolledClipView(scroll.contentView)
            await settle()
            heights.append(Double(scroll.documentView?.frame.height ?? 0))
        }
        #expect(
            heights.allSatisfy { abs($0 - layout.totalHeight) < 0.5 },
            "the list was \(heights) points tall while scrolling, and \(layout.totalHeight) in all"
        )
    }
}

/// A list that is already at the top does not report a new scroll position when
/// it starts over, so the window it restarts with has to cover the screen on
/// its own.
@MainActor
@Suite("Meetings list restart")
struct MeetingsListRestartTests {
    @Test("a tall window still has every row drawn after the list starts over")
    func aTallWindowStillHasEveryRowDrawn() {
        let tall = MeetingsSidebarList.Span(top: 0, bottom: 3_400)
        let restarted = MeetingsSidebarList.restartedSpan(after: tall)
        #expect(restarted.top == 0)
        #expect(restarted.bottom >= tall.bottom, "rows below \(restarted.bottom) were left blank")
    }

    @Test("a short window restarts with the usual first screenful")
    func aShortWindowRestartsWithTheFirstScreenful() {
        let short = MeetingsSidebarList.Span(top: 700, bottom: 1_500)
        let restarted = MeetingsSidebarList.restartedSpan(after: short)
        #expect(restarted == MeetingsSidebarList.firstSpan)
    }
}
