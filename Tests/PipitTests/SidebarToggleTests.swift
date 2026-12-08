import AppKit
import PipitServices
import SwiftUI
import Testing

@testable import PipitUI

/// Dragging a split-view window's sidebar narrower than its minimum hides it.
/// The windows are AppKit windows around SwiftUI, and the system's own sidebar
/// button never reaches their toolbar, so a sidebar dragged shut stayed gone
/// until the window was opened again.
@Suite("Sidebar toggle")
@MainActor
struct SidebarToggleTests {
    @Test("a hidden sidebar leaves a button in the toolbar that brings it back")
    func hiddenSidebarCanComeBack() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let runtime = RuntimeFixtures.makeRuntime(root: root)
        for hidden in [true, false] {
            let sidebar: NavigationSplitViewVisibility = hidden ? .detailOnly : .all
            let windows: [(String, AnyView)] = [
                (
                    "Meetings",
                    AnyView(MeetingsWindowView(model: MeetingsWindowModel(runtime: runtime), sidebar: sidebar))
                ),
                (
                    "People",
                    AnyView(PeopleDirectoryView(model: PeopleDirectoryModel(runtime: runtime), sidebar: sidebar))
                ),
                (
                    "Settings",
                    AnyView(
                        SettingsView(
                            model: SettingsModel(runtime: runtime, storedKeyLookup: { _ in false }), sidebar: sidebar))
                ),
            ]
            for (name, content) in windows {
                let labels = try await toolbarLabels(content, showingButton: hidden)
                #expect(
                    labels.contains("Show Sidebar") == hidden,
                    "\(name) with the sidebar \(hidden ? "hidden" : "shown") has toolbar items \(labels)")
            }
        }
    }

    /// The same, reached the way a person reaches it: the divider dragged to
    /// the window's leading edge.
    @Test("dragging the Meetings sidebar shut leaves a button that brings it back")
    func draggedShutSidebarCanComeBack() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let model = MeetingsWindowModel(runtime: RuntimeFixtures.makeRuntime(root: root))
        let window = WindowManager.makeMeetingsWindow(
            content: MeetingsWindowView(model: model), autosaveName: "PipitRenderTest")
        WindowRender.orderInOutOfSight(window)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        let before = try await Self.labels(of: window) { !$0.isEmpty }
        let split = try #require(window.contentView.flatMap(Self.splitView(in:)))
        #expect(!before.contains("Show Sidebar"), "before the drag, toolbar items \(before)")
        split.setPosition(0, ofDividerAt: 0)
        let after = try await Self.labels(of: window) { $0.contains("Show Sidebar") }
        #expect(after.contains("Show Sidebar"), "after the drag, toolbar items \(after)")
    }

    private static func splitView(in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView { return split }
        for child in view.subviews {
            if let found = splitView(in: child) { return found }
        }
        return nil
    }

    /// The window's toolbar labels once SwiftUI has filled the toolbar and
    /// `ready` holds, or as they stand after ten seconds. A fixed wait read an
    /// empty toolbar on a slow machine.
    private static func labels(of window: NSWindow, until ready: ([String]) -> Bool) async throws -> [String] {
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            let labels = window.toolbar?.items.map(\.label) ?? []
            if (!labels.isEmpty && ready(labels)) || ContinuousClock.now >= deadline { return labels }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The labels of a split window around `content`. With `showingButton`
    /// they are read once the button is there; without it, once the toolbar
    /// has its other items, which arrive together with the button.
    private func toolbarLabels(_ content: AnyView, showingButton: Bool) async throws -> [String] {
        let window = WindowManager.makeSplitWindow(
            title: "Sidebar", size: NSSize(width: 1_000, height: 640), content: content)
        WindowRender.orderInOutOfSight(window)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        return try await Self.labels(of: window) { !showingButton || $0.contains("Show Sidebar") }
    }
}
