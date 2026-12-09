import AppKit
import ApplicationServices
import PipitCore
import os

/// Reads the Microsoft Teams desktop app's meeting windows.
///
/// Teams draws its interface in a web view hosted out of process, and the page
/// reaches accessibility only once a client sets `AXEnhancedUserInterface` on
/// the app, the flag VoiceOver sets. Teams 26 refuses `AXManualAccessibility`,
/// which is what Slack takes, and its window shows no web content until the
/// other flag is set, however long it is left. The set itself reports an error
/// and works anyway, so what it did is judged by the page appearing.
///
/// The flag makes the app animate window moves and resizes that other tools
/// make through accessibility, so it is on only while a meeting may be: from
/// when Teams takes the microphone, which it does on its join screen, until
/// its detector is idle again.
public struct TeamsAccessibilityReader: Sendable {
    private let bundleIdentifiers: [String]

    public init(bundleIdentifiers: [String] = MeetingApp.teams.desktopBundleIdentifiers) {
        self.bundleIdentifiers = bundleIdentifiers
    }

    /// Teams 26 puts its meeting controls about 45 levels below the window.
    static let maxDepth = 70
    /// A meeting window measured about 700 elements, menus included.
    static let nodeBudget = 5_000
    /// Roles whose label or page id the reading uses.
    static let labelledRoles: Set<String> = ["AXButton", "AXImage", "AXMenuItem"]
    static let enhancedInterface = "AXEnhancedUserInterface"

    private static let flag = EnhancedInterfaceFlag(
        isOn: { pid in
            (AccessibilityBridge.attribute(AXUIElement.forApplication(pid: pid), enhancedInterface) as? Bool) == true
        },
        apply: { pid, on in
            AXUIElementSetAttributeValue(
                AXUIElement.forApplication(pid: pid), enhancedInterface as CFString,
                (on ? kCFBooleanTrue : kCFBooleanFalse) as CFBoolean
            ).rawValue
        }
    )

    /// Clears the flag on every Teams process Pipit set it on. Called when
    /// detection stops, which includes Pipit quitting, so Teams is not left
    /// animating and exposing its page for other assistive software.
    public static func clearEnhancedInterface() { flag.clearAll() }
    /// Lets the reader turn the flag on again when detection starts.
    public static func resumeEnhancedInterface() { flag.resume() }
    /// The last summary logged, so a read is logged only when what it found
    /// changes.
    private static let lastSummary = OSAllocatedUnfairLock<String>(initialState: "")

    /// - Parameter mayBeInMeeting: Teams holds the microphone, or its detector
    ///   is not idle.
    public func read(mayBeInMeeting: Bool) -> MeetingWindowObservation {
        guard AccessibilityBridge.isTrusted else { return mayBeInMeeting ? .unavailable : .noWindow }
        guard
            let pid = bundleIdentifiers.lazy.compactMap({ AccessibilityBridge.processID(forBundleIdentifier: $0) })
                .first
        else { return .noWindow }
        let application = AXUIElement.forApplication(pid: pid)
        guard mayBeInMeeting else {
            Self.flag.set(false, pid: pid)
            return .noWindow
        }
        Self.flag.set(true, pid: pid)

        let windows =
            (AccessibilityBridge.attribute(application, kAXWindowsAttribute as String) as? [AXUIElement]) ?? []
        var copies: [AccessibilityNode] = []
        var sawWebContent = false
        for window in windows {
            var budget = Self.nodeBudget
            var found: [AccessibilityNode] = []
            collect(window, depth: 0, budget: &budget, into: &found, sawWebContent: &sawWebContent)
            copies.append(
                AccessibilityNode(
                    role: kAXWindowRole as String,
                    title: AccessibilityBridge.string(window, kAXTitleAttribute as String) ?? "",
                    children: found
                ))
        }
        // A web view that has not built its page yet shows only the window's
        // own buttons. That says nothing about the meeting either way.
        let observation =
            sawWebContent
            ? TeamsMeetingWindow.observe(windows: copies) : windows.isEmpty ? .noWindow : .unreadable
        Self.logIfChanged(
            "teams read: windows=\(windows.count) web=\(sawWebContent) "
                + "meetingWindow=\(observation.hasMeetingWindow) inMeeting=\(observation.isInMeeting) "
                + "tiles=\(observation.tiles.count)"
        )
        return observation
    }

    /// Collects the labelled elements below `element` as a flat list, which is
    /// all the reading needs, reading each field only where it is used: every
    /// read is a synchronous call into Teams.
    private func collect(
        _ element: AXUIElement, depth: Int, budget: inout Int, into found: inout [AccessibilityNode],
        sawWebContent: inout Bool
    ) {
        guard budget > 0 else { return }
        budget -= 1
        let role = AccessibilityBridge.string(element, kAXRoleAttribute as String) ?? ""
        let dom = AccessibilityBridge.string(element, "AXDOMIdentifier") ?? ""
        if !dom.isEmpty { sawWebContent = true }
        if Self.labelledRoles.contains(role) {
            found.append(
                AccessibilityNode(
                    role: role, domIdentifier: dom,
                    description: AccessibilityBridge.string(element, kAXDescriptionAttribute as String) ?? ""
                ))
        }
        guard depth < Self.maxDepth else { return }
        for child in AccessibilityBridge.children(element) {
            collect(child, depth: depth + 1, budget: &budget, into: &found, sawWebContent: &sawWebContent)
        }
    }

    /// Counts and flags only: what was read, never anything the call contains.
    private static func logIfChanged(_ summary: String) {
        let changed = lastSummary.withLock { last in
            guard last != summary else { return false }
            last = summary
            return true
        }
        if changed { Log.detection.notice("\(summary, privacy: .public)") }
    }
}
