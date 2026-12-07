import AppKit
import SwiftUI
import Testing

@testable import PipitServices
@testable import PipitUI

/// Counts the layout passes SwiftUI asks of its host. A running animation asks
/// for one on every frame; a still view asks for none.
@MainActor
private final class CountingHost<Content: View>: NSHostingView<Content> {
    var layouts = 0

    override func layout() {
        layouts += 1
        super.layout()
    }
}

@MainActor
@Suite("RecordingDot")
struct RecordingDotTests {
    @Test("the dot stops animating once recording stops, so a hidden live window costs no CPU")
    func stopsPulsingWhenNotLive() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let host = CountingHost(rootView: RecordingDot(isLive: true))
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.contentView = host
        WindowRender.orderInOutOfSight(panel)
        defer { panel.orderOut(nil) }

        // The pulse has to be running for the check below to mean anything.
        // A hosted macOS 15 runner does not drive the animation of a window
        // placed off screen at all: three layout passes in five seconds, the
        // same three it draws in half a second. There is nothing to measure
        // on such a machine, so the test ends there rather than failing; it
        // runs in full where windows animate, which includes pull request CI.
        let deadline = ContinuousClock.now + .seconds(5)
        while host.layouts <= 5, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let whileLive = host.layouts
        guard whileLive > 5 else { return }

        host.rootView = RecordingDot(isLive: false)
        panel.orderOut(nil)
        try await Task.sleep(for: .milliseconds(300))
        let settled = host.layouts
        try await Task.sleep(for: .seconds(1))

        #expect(host.layouts - settled < 3)
    }

    @Test("closing the live window during a call tells its view that nobody can see it")
    func panelReportsWhenHidden() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let model = LiveTranscriptModel()
        model.setState(.live)
        let panel = LiveTranscriptPanel(model: model) { _ in }
        #expect(!panel.presence.isShown)

        WindowRender.orderInOutOfSight(panel)
        #expect(panel.presence.isShown)

        panel.orderOut(nil)
        #expect(!panel.presence.isShown)
    }
}
