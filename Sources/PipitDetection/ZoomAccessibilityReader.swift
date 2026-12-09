import AppKit
import ApplicationServices
import PipitCore

/// Reads the Zoom desktop app's meeting window.
///
/// Zoom's interface is native, so unlike Slack's there is no web tree to build
/// first. Only the meeting window is copied: the home window and the menus are
/// most of Zoom's tree and say nothing about a meeting.
public struct ZoomAccessibilityReader: Sendable {
    private let bundleIdentifier: String

    public init(bundleIdentifier: String = MeetingApp.zoom.desktopBundleIdentifiers[0]) {
        self.bundleIdentifier = bundleIdentifier
    }

    /// A tile is three nodes and the window's own controls about twenty, so
    /// this covers a gallery page of 49 people with room to spare while
    /// bounding a poll that runs twice a second.
    static let nodeBudget = 600
    /// Zoom 7.2 puts a gallery tile's name three levels below the window.
    static let maxDepth = 8

    public func read() -> MeetingWindowObservation {
        guard let pid = AccessibilityBridge.processID(forBundleIdentifier: bundleIdentifier) else {
            return .noWindow
        }
        guard AccessibilityBridge.isTrusted else { return .unavailable }
        let app = AXUIElement.forApplication(pid: pid)
        let windows =
            (AccessibilityBridge.attribute(app, kAXWindowsAttribute as String) as? [AXUIElement]) ?? []
        // The identifier is read first, so only the meeting window is copied.
        guard
            let meeting = windows.first(where: {
                AccessibilityBridge.string($0, "AXIdentifier") == ZoomMeetingWindow.identifier
            })
        else {
            // Zoom's other windows read fine, so it shows something else, such
            // as its settings, rather than a meeting Pipit cannot read.
            return ZoomMeetingWindow.observe(windows: windows.map { _ in AccessibilityNode(role: "AXWindow") })
        }
        var budget = Self.nodeBudget
        let node = copy(meeting, depth: 0, budget: &budget)
        return ZoomMeetingWindow.observe(windows: [node])
    }

    /// Copies the fields the reading uses, and only where they can matter:
    /// every field is a synchronous call into Zoom.
    private func copy(_ element: AXUIElement, depth: Int, budget: inout Int) -> AccessibilityNode {
        budget -= 1
        let role = AccessibilityBridge.string(element, kAXRoleAttribute as String) ?? ""
        var node = AccessibilityNode(
            role: role,
            identifier: AccessibilityBridge.string(element, "AXIdentifier") ?? "",
            title: role == (kAXWindowRole as String)
                ? (AccessibilityBridge.string(element, kAXTitleAttribute as String) ?? "") : "",
            description: AccessibilityBridge.string(element, kAXDescriptionAttribute as String) ?? "",
            value: role == (kAXStaticTextRole as String)
                ? (AccessibilityBridge.string(element, kAXValueAttribute as String) ?? "") : ""
        )
        guard depth < Self.maxDepth else { return node }
        for child in AccessibilityBridge.children(element) {
            guard budget > 0 else { break }
            node.children.append(copy(child, depth: depth + 1, budget: &budget))
        }
        return node
    }
}
