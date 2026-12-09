import Foundation

extension MeetingApp {
    /// Every app Pipit has a definition for, in the order Settings lists them.
    public static let all: [MeetingApp] = [.slack, .googleMeet, .zoom, .teams, .discord, .faceTime]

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

    /// Found by the generic microphone detector, filed as Discord and recorded
    /// under its own policy. Discord's renderer helper holds the microphone
    /// exactly while you are in a voice channel or a call, muted and deafened
    /// included, and lets go as you leave, so holding it is the call. There is
    /// no window reader: the window shows whichever channel is open rather
    /// than the call, and its contents stop updating while another window
    /// covers it. The browser add-on reads Discord on the web.
    public static let discord = MeetingApp(
        provider: .discord,
        source: .discord,
        name: "Discord",
        symbolName: "gamecontroller.fill",
        tint: .pink,
        settingsKey: "discord",
        // The stable app, then its PTB and Canary test builds.
        desktopBundleIdentifiers: ["com.hnc.Discord", "com.hnc.DiscordPTB", "com.hnc.DiscordCanary"],
        desktopAudioBundlePrefixes: ["com.hnc.Discord", "com.hnc.DiscordPTB", "com.hnc.DiscordCanary"],
        browserExtensionID: "discord"
    )

    /// Found by the generic microphone detector and filed as FaceTime. The
    /// call's audio runs in the system's conferencing service, not in the
    /// FaceTime app: `avconferenced` takes the microphone and the output as a
    /// call starts and lets go as it ends, and Pipit taps it for the far side.
    /// Asks first by default, since FaceTime calls are often personal. A phone
    /// call relayed from an iPhone may run through the same service and then
    /// counts as FaceTime too; that has not been checked. The browser add-on
    /// reads FaceTime on the web, where a person without an Apple device joins
    /// a call from a link.
    public static let faceTime = MeetingApp(
        provider: .faceTime,
        source: .faceTime,
        name: "FaceTime",
        symbolName: "person.crop.rectangle.fill",
        tint: .mint,
        settingsKey: "faceTime",
        defaultPolicy: ProviderPolicy(autoStart: .ask),
        desktopBundleIdentifiers: ["com.apple.FaceTime"],
        desktopAudioBundlePrefixes: ["com.apple.avconferenced"],
        browserExtensionID: "facetime"
    )
}
