import Foundation

extension MeetingApp {
    /// Every app Pipit has a definition for, in the order Settings lists them.
    public static let all: [MeetingApp] = [.slack, .googleMeet, .zoom, .teams, .faceTime]

    /// The desktop app's detector reads the huddle from accessibility, and the
    /// browser add-on reads Slack on the web.
    public static let slack = MeetingApp(
        provider: .slack,
        source: .slackHuddle,
        name: "Slack Huddle",
        symbolName: "headphones",
        tint: .purple,
        settingsLabel: "Slack Huddles",
        settingsKey: "slack",
        desktopBundleIdentifiers: ["com.tinyspeck.slackmacgap"],
        desktopAudioBundlePrefixes: ["com.tinyspeck.slackmacgap"],
        hasOwnDesktopDetector: true,
        browserExtensionID: "slack"
    )

    /// Browser only: Meet has no desktop app.
    public static let googleMeet = MeetingApp(
        provider: .googleMeet,
        source: .googleMeet,
        name: "Google Meet",
        symbolName: "video.fill",
        tint: .green,
        settingsKey: "googleMeet",
        browserExtensionID: "meet"
    )

    /// The desktop app's own process holds the microphone and plays the call;
    /// its helpers capture the screen. Its detector reads the meeting window.
    public static let zoom = MeetingApp(
        provider: .zoom,
        source: .zoom,
        name: "Zoom",
        symbolName: "square.grid.2x2.fill",
        tint: .blue,
        settingsKey: "zoom",
        desktopBundleIdentifiers: ["us.zoom.xos"],
        desktopAudioBundlePrefixes: ["us.zoom.xos"],
        hasOwnDesktopDetector: true,
        browserExtensionID: "zoom"
    )

    /// The new Teams (`com.microsoft.teams2`) and the classic app it replaced.
    /// The new app holds the microphone and plays the call from its main
    /// process or from its `ModuleHost` helper, depending on the launch, and
    /// the prefix covers both. Its detector reads the meeting window, and the
    /// browser add-on reads Teams on the web.
    public static let teams = MeetingApp(
        provider: .teams,
        source: .teams,
        name: "Microsoft Teams",
        listName: "Teams",
        symbolName: "person.2.square.stack.fill",
        tint: .cyan,
        settingsKey: "teams",
        desktopBundleIdentifiers: ["com.microsoft.teams2", "com.microsoft.teams"],
        desktopAudioBundlePrefixes: ["com.microsoft.teams2", "com.microsoft.teams"],
        hasOwnDesktopDetector: true,
        browserExtensionID: "teams"
    )

    /// Not detected yet: a FaceTime call is found by the generic detector, as
    /// "Call". Asks first by default, like any unrecognised call.
    public static let faceTime = MeetingApp(
        provider: .faceTime,
        source: .faceTime,
        name: "FaceTime",
        symbolName: "person.crop.rectangle.fill",
        tint: .mint,
        settingsKey: "faceTime",
        defaultPolicy: ProviderPolicy(autoStart: .ask)
    )
}
