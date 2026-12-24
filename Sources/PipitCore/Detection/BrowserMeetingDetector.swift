import Foundation

/// How strongly the evidence says a meeting is happening.
public enum MeetingConfidence: Int, Sendable, Comparable, Codable {
    case none = 0
    /// Something meeting-shaped is happening. Capture starts here, into memory.
    case candidate = 1
    /// The user is in the meeting. Capture becomes files here.
    case confirmed = 2

    public static func < (lhs: MeetingConfidence, rhs: MeetingConfidence) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum EvidenceSource: String, Sendable, Codable {
    case browserSensor = "browser_sensor"
    case native
    case accessibility
    case manual
}

/// Where a provider's title was read from. A title taken from the people in a
/// meeting may be corrected when the people change, and so may a guess made
/// before anyone was known. One a window or meeting client stated may not.
public enum ProviderTitleOrigin: String, Sendable, Codable {
    case provider
    case participants
    case provisional
}

/// What one detector currently believes.
public struct ProviderEvidence: Sendable, Equatable {
    public var provider: MeetingProvider
    public var confidence: MeetingConfidence
    public var source: EvidenceSource
    public var meetingID: String?
    public var url: String?
    public var title: String?
    public var titleOrigin: ProviderTitleOrigin
    public var muted: Bool?
    public var otherAudibleTabs: Int?
    public var browser: BrowserKind?
    public var applicationBundleID: String?
    /// Bundle-identifier prefixes whose audio belongs to this meeting.
    public var audioBundlePrefixes: [String]
    /// Which of the detector's joins this is, for desktop apps whose evidence
    /// carries no meeting code. Two different numbers are two meetings.
    public var joinID: Int?
    /// A browser let go of the microphone moments ago. Its call is either over
    /// or coming back from a page refresh, so this keeps a recording going and
    /// is no reason to start one.
    public var microphoneJustReleased = false

    public init(
        provider: MeetingProvider,
        confidence: MeetingConfidence,
        source: EvidenceSource,
        meetingID: String? = nil,
        url: String? = nil,
        title: String? = nil,
        titleOrigin: ProviderTitleOrigin = .provider,
        muted: Bool? = nil,
        otherAudibleTabs: Int? = nil,
        browser: BrowserKind? = nil,
        applicationBundleID: String? = nil,
        audioBundlePrefixes: [String] = [],
        joinID: Int? = nil
    ) {
        self.provider = provider
        self.confidence = confidence
        self.source = source
        self.meetingID = meetingID
        self.url = url
        self.title = title
        self.titleOrigin = titleOrigin
        self.muted = muted
        self.otherAudibleTabs = otherAudibleTabs
        self.browser = browser
        self.applicationBundleID = applicationBundleID
        self.audioBundlePrefixes = audioBundlePrefixes
        self.joinID = joinID
    }

    /// Ordering between sources at equal confidence. A browser sensor knows more
    /// than a window title, and an explicit user action outranks both.
    public var sourceRank: Int {
        switch source {
        case .manual: 3
        case .browserSensor: 2
        case .accessibility: 1
        case .native: 0
        }
    }

    public static func idle(provider: MeetingProvider, source: EvidenceSource) -> ProviderEvidence {
        ProviderEvidence(provider: provider, confidence: .none, source: source)
    }
}

/// Meeting identity read out of a browser window title.
///
/// Native detection gives the Meet code but not Zoom's numeric ID, which lives
/// only in the URL. Ordering differs by provider too: Zoom changes its title five
/// seconds before acquiring the microphone, Meet the other way around, so nothing
/// here assumes a sequence.
public enum BrowserWindowTitle {
    public struct Parsed: Sendable, Equatable {
        public let provider: MeetingProvider
        public let meetingID: String?
        public let title: String?
        /// The page is a landing or interstitial screen rather than a meeting.
        public let isLanding: Bool
        /// The title has the shape of a page for one meeting, as opposed to any
        /// page that mentions the provider. Only such a title lets the open
        /// microphone keep the meeting after the title has left the screen.
        public var isMeetingPage = false
    }

    public static func parse(_ rawTitle: String) -> Parsed? {
        let title = strippingSoundIndicator(rawTitle).trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }

        if title == "Google Meet" || title == "Meet" {
            return Parsed(provider: .googleMeet, meetingID: nil, title: nil, isLanding: true)
        }
        if title.hasPrefix("Meet - ") {
            let code = strippingBrowserSuffix(String(title.dropFirst("Meet - ".count)))
                .trimmingCharacters(in: .whitespaces)
            let isCode = code.range(of: "^[a-z]{3}-[a-z]{4}-[a-z]{3}$", options: [.regularExpression]) != nil
            return Parsed(
                provider: .googleMeet, meetingID: isCode ? code : nil,
                title: isCode ? nil : code, isLanding: false, isMeetingPage: true
            )
        }
        // Before Zoom's check, which a Teams meeting named after Zoom would pass.
        if let teams = teamsTitle(title) { return teams }
        if title.localizedCaseInsensitiveContains("zoom") {
            if title.localizedCaseInsensitiveContains("Join from Zoom") {
                return Parsed(provider: .zoom, meetingID: nil, title: nil, isLanding: true)
            }
            // The web client titles a call with a fixed label instead of the
            // meeting's name. It is a meeting page, so the open microphone keeps
            // the call once the person switches tabs, but the label is not a name.
            if strippingBrowserSuffix(title) == "Zoom Meeting on Web" {
                return Parsed(provider: .zoom, meetingID: nil, title: nil, isLanding: false, isMeetingPage: true)
            }
            // Zoom's browser title carries the meeting name, not the numeric ID.
            let ending = title.range(
                of: #"( - Zoom|(^| )Zoom Meeting)("# + browserSuffixPattern + #")?$"#, options: .regularExpression
            )
            let name: String
            if let ending {
                // Cut at the Zoom label so what the browser adds after it stays out.
                let isLabelSuffix = title[ending].hasPrefix(" - Zoom")
                let labelEnd = title.range(of: "Zoom Meeting", range: ending)?.upperBound ?? title.endIndex
                name = (isLabelSuffix ? String(title[..<ending.lowerBound]) : String(title[..<labelEnd]))
                    .trimmingCharacters(in: .whitespaces)
            } else {
                name = title.replacingOccurrences(of: " - Zoom", with: "").trimmingCharacters(in: .whitespaces)
            }
            // The web client's titles in this repo's tests end in "Zoom" or
            // "Zoom Meeting", optionally followed by what the browser adds (a
            // private-browsing label, a profile name). A title that mentions
            // Zoom some other way ("Sign In | Zoom", a mail about Zoom) is
            // Zoom's site or a page about it, not a call: with the microphone
            // open it arms capture but records nothing, since the microphone
            // may belong to a call in another tab.
            let endsLikeMeetingPage = ending != nil
            let isLanding = name.isEmpty || name == "Zoom" || !endsLikeMeetingPage
            return Parsed(
                provider: .zoom, meetingID: nil, title: isLanding ? nil : name, isLanding: isLanding,
                isMeetingPage: !isLanding && endsLikeMeetingPage
            )
        }
        return nil
    }

    /// Teams on the web titles its tab "Section | Name | Microsoft Teams", the
    /// same way as its desktop app: "Meet | Weekly planning | Microsoft Teams"
    /// in a meeting, "Chat | Avery Example | Microsoft Teams" in a chat, where
    /// a one-to-one call is held. A tab that names nothing is Teams' own page.
    private static func teamsTitle(_ title: String) -> Parsed? {
        let stripped = strippingBrowserSuffix(title)
        guard stripped == "Microsoft Teams" || stripped.hasSuffix(" | Microsoft Teams") else { return nil }
        let name = TeamsMeetingWindow.meetingName(windowTitle: stripped)
        return Parsed(provider: .teams, meetingID: nil, title: name, isLanding: name == nil)
    }

    /// Takes off what a browser appends to a window title, such as a
    /// private-browsing label or the browser and profile name.
    private static let browserSuffixPattern =
        #" [-\u{2013}\u{2014}] (Private Browsing|Incognito|InPrivate|Google Chrome|Mozilla Firefox"#
        + #"|Microsoft Edge|Brave|Arc|Vivaldi|Safari)( [-\u{2013}\u{2014}] .*)?"#

    /// The speaker Chrome on macOS appends to a window's title while a tab in
    /// it plays sound (or is muted). It ends the page title, ahead of anything
    /// the browser appends after it, and describes the tab, not the meeting.
    private static let soundIndicatorPattern =
        #" [\x{1F50A}\x{1F507}]\x{FE0F}?(?=$| [-\x{2013}\x{2014}] )"#

    private static func strippingSoundIndicator(_ text: String) -> String {
        text.replacingOccurrences(of: soundIndicatorPattern, with: "", options: .regularExpression)
    }

    private static func strippingBrowserSuffix(_ text: String) -> String {
        guard let range = text.range(of: browserSuffixPattern + "$", options: .regularExpression) else { return text }
        return String(text[..<range.lowerBound])
    }

    /// The meeting's own name inside a tab title, with the provider's own
    /// decoration taken off.
    ///
    /// The extension relays `document.title` untouched, so a Meet call arrives
    /// as "Meet - Northwind Daily" and was filed under that. Nil where what is
    /// left is a meeting code or the bare product name, neither of which is a
    /// name anybody chose. A title from a provider with no rules here comes
    /// back as it went in.
    public static func meetingName(_ rawTitle: String, provider: MeetingProvider? = nil) -> String? {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        // Slack's rules are for Slack's tabs: a Meet named after a project
        // whose name ends in "- Slack" is still a Meet.
        if provider == .slack, let slackTitle = slackTitle(trimmed) {
            return SlackWindowTitle.parse(slackTitle).flatMap { $0.isHuddlePreview ? nil : $0.conversation }
        }
        // Likewise a provider's title rules are for its own tabs: a Discord
        // channel named "Zoom alternatives" is not a page on Zoom's site.
        guard let parsed = parse(trimmed), provider == nil || parsed.provider == provider else { return trimmed }
        return parsed.title
    }

    /// A Slack tab title cut to end at "Slack", or nil for any other title.
    ///
    /// Slack titles a huddle window "Marlow Fenn - Northwind - Slack", the way
    /// the desktop app titles its window, and on the web can follow it with a
    /// symbol such as 🎤 or with "[Main] 🏠". Only the add-on's titles come
    /// through here: `parse` leaves Slack out, because a Slack tab beside a
    /// microphone used by something else is not a huddle.
    private static func slackTitle(_ title: String) -> String? {
        guard let end = title.range(of: " - Slack", options: .backwards) else { return nil }
        let rest = title[end.upperBound...].trimmingCharacters(in: .whitespaces)
        guard rest.hasPrefix("[") || !rest.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return String(title[..<end.upperBound])
    }
}

/// Combines the browser sensor with native signals for one browser.
///
/// The sensor is authoritative while it is fresh, because native observation
/// cannot tell a Meet prejoin screen from an active call: four minutes spanning
/// prejoin, join and leave produced no system-visible change at all. When the
/// sensor is absent or stale the native path runs on its own and deliberately
/// over-reports, because a recording of a prejoin screen is a smaller failure
/// than a missed meeting.
public struct BrowserMeetingDetector: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// How long the browser must hold the microphone on a provider page before
        /// native-only detection promotes it to confirmed.
        public var nativeConfirmDwellSeconds: Double
        /// How long after the microphone is released before native detection calls
        /// the meeting over. Covers a page refresh, which took 1.5 seconds. Not
        /// applied to a call the add-on reported and then stopped reporting.
        public var nativeEndGraceSeconds: Double

        /// How long a provider window title is remembered after it stops being
        /// visible, so a closed tab does not keep producing evidence.
        public var titleMemorySeconds: Double
        /// How long a meeting whose page showed its left screen is kept from the
        /// native path. Long enough to cover that page and the microphone Meet
        /// keeps open after a call; short enough that a recurring meeting's
        /// code, used again later where the add-on cannot see it, still records.
        public var leftMeetingMemorySeconds: Double

        public init(
            nativeConfirmDwellSeconds: Double = 20,
            nativeEndGraceSeconds: Double = 12,
            titleMemorySeconds: Double = 120,
            leftMeetingMemorySeconds: Double = 1800
        ) {
            self.nativeConfirmDwellSeconds = nativeConfirmDwellSeconds
            self.nativeEndGraceSeconds = nativeEndGraceSeconds
            self.titleMemorySeconds = titleMemorySeconds
            self.leftMeetingMemorySeconds = leftMeetingMemorySeconds
        }
    }

    public struct NativeSignals: Sendable, Equatable {
        public var browserHoldsMicrophone: Bool
        public var browserProducesOutput: Bool
        public var windowTitles: [String]

        public init(
            browserHoldsMicrophone: Bool, browserProducesOutput: Bool, windowTitles: [String]
        ) {
            self.browserHoldsMicrophone = browserHoldsMicrophone
            self.browserProducesOutput = browserProducesOutput
            self.windowTitles = windowTitles
        }
    }

    public let browser: BrowserKind
    public var configuration: Configuration
    public private(set) var sensor: BrowserSensorTracker
    public private(set) var evidence: ProviderEvidence

    private var micHeldSince: Double?
    /// Meetings the add-on reported as ended, by provider and code, with when.
    private var leftMeetings: [String: Double] = [:]
    private var micReleasedSince: Double?
    private var lastNativeParse: BrowserWindowTitle.Parsed?
    private var lastNativeParseAt: Double?
    /// The browser has held the microphone since the remembered title was seen
    /// or while it was still fresh, with no release longer than the refresh
    /// grace in between.
    private var titleHeldByMicrophone = false
    /// The add-on has reported a call matching the remembered title.
    private var addOnReportedMeeting = false
    /// When the add-on last reported a tab closed. Closing the call's tab
    /// leaves no event behind, so this is what says the add-on saw it go.
    private var tabClosedAt: Double?

    public init(
        browser: BrowserKind = .firefox,
        configuration: Configuration = Configuration(),
        freshnessWindow: Double = 10
    ) {
        self.browser = browser
        self.configuration = configuration
        self.sensor = BrowserSensorTracker(freshnessWindow: freshnessWindow)
        self.evidence = ProviderEvidence.idle(provider: .unknown, source: .native)
    }

    public mutating func sensorConnected(at now: Double) { sensor.noteConnected(at: now) }
    public mutating func sensorDisconnected(at now: Double) { sensor.noteDisconnected(at: now) }

    public mutating func receive(_ event: BrowserMeetingEvent, at now: Double) {
        sensor.receive(event, at: now)
    }

    public mutating func closeTab(_ tabID: Int, at now: Double) {
        sensor.closeTab(tabID)
        tabClosedAt = now
    }

    public mutating func update(native signals: NativeSignals, at now: Double) -> ProviderEvidence {
        _ = sensor.evaluate(at: now)

        if signals.browserHoldsMicrophone {
            if micHeldSince == nil { micHeldSince = now }
            micReleasedSince = nil
        } else {
            if micHeldSince != nil, micReleasedSince == nil { micReleasedSince = now }
            micHeldSince = nil
        }

        // The window that is a meeting page wins over one that merely mentions
        // a provider, and either wins over a landing page.
        let seen = signals.windowTitles.compactMap(BrowserWindowTitle.parse)
            .max { Self.rank($0) < Self.rank($1) }

        // A window title seen minutes ago is not evidence of a meeting now.
        //
        // There is one exception: a title remembered while the browser holds the
        // microphone is kept for as long as the browser holds it without a break.
        // A window's title is its front tab's, so a call left running in a
        // background tab shows no title at all, and the unbroken microphone is
        // what still ties the browser to that call. A video in another tab plays
        // sound but never opens the microphone, and leaving the call releases it.
        // A release shorter than the refresh grace is not a break.
        //
        // The trade-off: nothing without the add-on separates a Meet page
        // waiting to be joined from a joined call (the output flag is not read
        // here), so a waiting page left in a background tab with the microphone
        // open records until the tab closes. The same already held while that
        // page was in front.
        //
        // The exception ends once the add-on has positive knowledge of this
        // meeting: it reported the call, and the tab that reported it has since
        // ended, closed, or gone silent. The add-on reports background calls
        // itself, so from then on its word wins. An add-on that never reported
        // this meeting says nothing about it, since it may not run where the
        // call is (another Chromium browser, a private window, a second
        // profile, Safari before site access is granted), and the memory then
        // works as it does without the add-on.

        // While the microphone holds a remembered meeting page, a title that is
        // not a meeting page (a mail that mentions Zoom, a provider's home page)
        // does not replace it.
        let keepsRemembered =
            titleHeldByMicrophone && lastNativeParse?.isMeetingPage == true && seen?.isMeetingPage == false
        let parsed = keepsRemembered ? nil : seen
        if let parsed {
            if let remembered = lastNativeParse, !Self.sameMeeting(remembered, parsed) {
                addOnReportedMeeting = false
            }
            lastNativeParse = parsed
            lastNativeParseAt = now
        }
        if let remembered = lastNativeParse, sensor.liveEvents.contains(where: { Self.reports($0, remembered) }) {
            addOnReportedMeeting = true
        }
        // The microphone ties the call to the browser when it is open while the
        // title is visible or within the refresh grace of it (Zoom's page shows
        // its title a moment before the microphone opens). A microphone that
        // opens later was not opened for this title, even if the title is still
        // remembered.
        let titleIsCurrent = lastNativeParseAt.map { now - $0 <= configuration.nativeEndGraceSeconds } ?? false
        if signals.browserHoldsMicrophone {
            if titleIsCurrent, lastNativeParse?.isMeetingPage == true { titleHeldByMicrophone = true }
        } else if let releasedAt = micReleasedSince, now - releasedAt >= configuration.nativeEndGraceSeconds {
            // The call the add-on reported is over. Zoom titles carry no
            // meeting ID, so a later call would otherwise look like the same one.
            titleHeldByMicrophone = false
            addOnReportedMeeting = false
        }
        if parsed == nil, let seenAt = lastNativeParseAt, now - seenAt > configuration.titleMemorySeconds,
            !titleHeldByMicrophone || addOnReportedMeeting
        {
            lastNativeParse = nil
            lastNativeParseAt = nil
            titleHeldByMicrophone = false
            addOnReportedMeeting = false
        }

        // The add-on reported this call and still talks, but no longer reports
        // it: the person left, or closed or reloaded its tab. The refresh hold
        // below exists because nothing else could tell a reload from leaving,
        // and here the add-on can. A reload is reported again as soon as the
        // page is back, and the session's reconnect window holds the meeting
        // until then. An add-on that went silent saw nothing, and keeps the hold.
        let addOnIsTalking =
            sensor.lastEventAt != nil || tabClosedAt.map { now - $0 <= sensor.freshnessWindow } == true
        let addOnSawCallEnd =
            addOnReportedMeeting && addOnIsTalking
            && !(lastNativeParse.map { remembered in
                sensor.liveEvents.contains { Self.reports($0, remembered) }
            } ?? false)
        var native = nativeEvidence(
            native: signals, parsed: parsed ?? lastNativeParse, addOnSawCallEnd: addOnSawCallEnd, at: now
        )
        // The add-on reads the page itself. A meeting it saw end (Meet's "You
        // left the meeting" screen keeps the meeting's title, and Meet keeps
        // the microphone open for a while after) is over, even once that page
        // moves on, so an open microphone belongs to something else. Reporting
        // the meeting in a call again, as a rejoin does, clears it.
        noteLeftMeetings(at: now)
        let nativeKeys = [native.meetingID, native.title].compactMap { $0 }.map { Self.meetingKey(native.provider, $0) }
        if nativeKeys.contains(where: { leftMeetings[$0] != nil }) {
            native.confidence = .none
        }
        guard let event = sensor.currentEvent(at: now) else {
            evidence = native
            return evidence
        }
        let sensed = evidenceFromSensor(event, native: signals, parsed: parsed)
        // The two are combined rather than the sensor replacing the native path.
        // A provider changing the label on its leave button would otherwise take
        // a live meeting from confirmed to nothing.
        //
        // The exception is a fresh sensor saying the user is still on a prejoin or
        // waiting screen. Native evidence cannot tell that apart from a joined
        // call, and telling them apart is what the extension is for, so a prejoin
        // stays a candidate and commits nothing to disk.
        let sensorSaysNotJoinedYet = event.state == .prejoin || event.state == .waiting
        if native.confidence > sensed.confidence, !sensorSaysNotJoinedYet {
            var merged = native
            merged.meetingID = sensed.meetingID ?? native.meetingID
            merged.url = sensed.url ?? native.url
            merged.title = sensed.title ?? native.title
            merged.muted = sensed.muted
            merged.otherAudibleTabs = sensed.otherAudibleTabs
            evidence = merged
            return evidence
        }
        evidence = sensed
        return evidence
    }

    private static func meetingKey(_ provider: MeetingProvider, _ meetingID: String) -> String {
        "\(provider.rawValue)|\(meetingID)"
    }

    /// Remembers meetings whose page showed its own left screen, by code and
    /// by name, since a Meet call with a name shows only the name in its title.
    /// A page being unloaded also reports ended and is left out: a refresh is
    /// not leaving. The trade-off: rejoining the same meeting within the memory
    /// somewhere the add-on cannot see, such as another browser profile, is not
    /// recorded from the title alone.
    private mutating func noteLeftMeetings(at now: Double) {
        for event in sensor.liveEvents {
            let name = event.title.flatMap { BrowserWindowTitle.meetingName($0, provider: event.provider) }
            let keys = [event.meetingID, name].compactMap { $0 }.map { Self.meetingKey(event.provider, $0) }
            switch event.state {
            case .ended where event.leftCall == true: for key in keys { leftMeetings[key] = now }
            case .inCall, .reconnecting: for key in keys { leftMeetings[key] = nil }
            case .ended, .prejoin, .waiting, .browsing, .unknown: break
            }
        }
        leftMeetings = leftMeetings.filter { now - $0.value < configuration.leftMeetingMemorySeconds }
    }

    private static func sameMeeting(_ lhs: BrowserWindowTitle.Parsed, _ rhs: BrowserWindowTitle.Parsed) -> Bool {
        guard lhs.provider == rhs.provider else { return false }
        if let left = lhs.meetingID, let right = rhs.meetingID { return left == right }
        // A code on one side and only a name on the other cannot be shown to be
        // the same call. Calling them different only clears the report, which
        // the add-on sets again for a call it really reports.
        if lhs.meetingID != nil { return rhs.title == nil }
        if rhs.meetingID != nil { return lhs.title == nil }
        // Neither title has a code (Zoom, or a Meet call with a name): the name
        // tells two calls apart, and a missing name matches anything.
        return lhs.title == nil || rhs.title == nil || lhs.title == rhs.title
    }

    private static func rank(_ parsed: BrowserWindowTitle.Parsed) -> Int {
        parsed.isMeetingPage ? 2 : parsed.isLanding ? 0 : 1
    }

    /// Whether the add-on's event is a tab on the remembered meeting that is
    /// in a call.
    private static func reports(_ event: BrowserMeetingEvent, _ remembered: BrowserWindowTitle.Parsed) -> Bool {
        // A prejoin or waiting report is not enough: if the add-on's in-call
        // detection breaks it reports those and then browsing, and that must
        // cost extra recording, never the meeting.
        guard event.provider == remembered.provider, event.state == .inCall || event.state == .reconnecting
        else { return false }
        // Codes decide when both sides have one, then names. Zoom's titles never
        // carry the ID the extension reads from the address, so a name is what
        // separates two Zoom calls.
        if let code = event.meetingID, let rememberedCode = remembered.meetingID { return code == rememberedCode }
        guard let name = event.title.flatMap({ BrowserWindowTitle.meetingName($0, provider: event.provider) }),
            let rememberedName = remembered.title
        else { return true }
        return name == rememberedName
    }

    /// A Slack huddle is often reported first by Slack's main window, titled
    /// after whichever conversation is open there, which is not the huddle:
    /// joining a direct-message huddle from a notification while #general is
    /// open reports "general". Only the huddle's own window lists the people
    /// in it, so its name stands only once that window has reported, as the
    /// desktop huddle detector waits for a roster. Until then it is
    /// provisional and the huddle window's name replaces it.
    static func titleOrigin(for event: BrowserMeetingEvent) -> ProviderTitleOrigin {
        guard event.provider == .slack else { return .provider }
        return event.people?.isEmpty == false ? .provider : .provisional
    }

    private func evidenceFromSensor(
        _ event: BrowserMeetingEvent, native: NativeSignals, parsed: BrowserWindowTitle.Parsed?
    ) -> ProviderEvidence {
        let meetingID = event.meetingID ?? parsed?.meetingID
        // The extension runs on every page of a provider's site. Zoom's
        // Workplace home shows a join control, and reported a prejoin for as
        // long as the tab stayed open, which kept capture armed for hours
        // after the call the tab was opened for. A prejoin or a waiting room
        // is a page for one meeting, and that meeting is in its address.
        let confidence: MeetingConfidence =
            switch event.state {
            case .inCall, .reconnecting: .confirmed
            case .prejoin, .waiting: meetingID == nil ? .none : .candidate
            case .browsing, .ended, .unknown: .none
            }
        return ProviderEvidence(
            provider: event.provider == .unknown ? (parsed?.provider ?? .unknown) : event.provider,
            confidence: confidence,
            source: .browserSensor,
            meetingID: meetingID,
            url: event.url,
            title: event.title.flatMap { BrowserWindowTitle.meetingName($0, provider: event.provider) }
                ?? (parsed?.provider == event.provider ? parsed?.title : nil),
            titleOrigin: Self.titleOrigin(for: event),
            muted: event.muted,
            otherAudibleTabs: event.otherAudibleTabs,
            browser: browser,
            applicationBundleID: browser.bundleIdentifiers.first,
            audioBundlePrefixes: browser.audioBundlePrefixes
        )
    }

    /// Native fallback. Deliberately generous: a provider page plus the microphone
    /// is treated as a meeting once it has lasted, because that set is a superset
    /// of every real join.
    private func nativeEvidence(
        native: NativeSignals, parsed: BrowserWindowTitle.Parsed?, addOnSawCallEnd: Bool, at now: Double
    ) -> ProviderEvidence {
        guard let parsed, parsed.provider != .unknown else {
            return .idle(provider: .unknown, source: .native)
        }

        var confidence = MeetingConfidence.none
        var microphoneJustReleased = false
        if native.browserHoldsMicrophone {
            let held = micHeldSince.map { now - $0 } ?? 0
            let looksLikeMeeting = !parsed.isLanding || parsed.meetingID != nil
            if looksLikeMeeting {
                confidence = held >= configuration.nativeConfirmDwellSeconds ? .confirmed : .candidate
            } else {
                confidence = .candidate
            }
        } else if !addOnSawCallEnd, let releasedAt = micReleasedSince,
            now - releasedAt < configuration.nativeEndGraceSeconds
        {
            // A refresh drops the microphone for about 1.5 seconds and comes back
            // with the same meeting. Hold the meeting open across that gap.
            confidence = .candidate
            microphoneJustReleased = true
        }

        var evidence = ProviderEvidence(
            provider: parsed.provider,
            confidence: confidence,
            source: .native,
            meetingID: parsed.meetingID,
            url: nil,
            title: parsed.title,
            muted: nil,
            otherAudibleTabs: nil,
            browser: browser,
            applicationBundleID: browser.bundleIdentifiers.first,
            audioBundlePrefixes: browser.audioBundlePrefixes
        )
        evidence.microphoneJustReleased = microphoneJustReleased
        return evidence
    }
}
