import AppKit
import Foundation
import PipitAudio
import PipitCore

public struct DetectionSnapshot: Sendable, Equatable {
    public var evidence: [ProviderEvidence]
    public var slackState: SlackHuddleDetector.State
    public var browserSensor: BrowserSensorTracker.Connection
    public var hasAccessibility: Bool
    public var hasWindowTitles: Bool
    /// Who the meeting client says is in the call, and who is holding the floor.
    /// Empty where nothing readable is in a meeting.
    public var roster: SensorReading?
    /// What the Firefox add-on said about itself when it last connected.
    public var sensorHello: SensorMessage.Hello?
    /// Every browser's add-on, as Pipit last heard from it. `browserSensor` is
    /// the Firefox entry, kept on its own for the menu bar and the update flow,
    /// which only know about Firefox.
    public var browserSensors: [BrowserKind: BrowserSensorTracker.Connection]
    /// What each browser's add-on said about itself when it last connected.
    public var sensorHellos: [BrowserKind: SensorMessage.Hello]

    public init(
        evidence: [ProviderEvidence] = [],
        slackState: SlackHuddleDetector.State = .idle,
        browserSensor: BrowserSensorTracker.Connection = .absent,
        hasAccessibility: Bool = false,
        hasWindowTitles: Bool = false,
        roster: SensorReading? = nil,
        sensorHello: SensorMessage.Hello? = nil,
        browserSensors: [BrowserKind: BrowserSensorTracker.Connection] = [:],
        sensorHellos: [BrowserKind: SensorMessage.Hello] = [:]
    ) {
        self.evidence = evidence
        self.slackState = slackState
        self.browserSensor = browserSensor
        self.hasAccessibility = hasAccessibility
        self.hasWindowTitles = hasWindowTitles
        self.roster = roster
        self.sensorHello = sensorHello
        self.browserSensors = browserSensors
        self.sensorHellos = sensorHellos
    }
}

public protocol DetectionEngineDelegate: AnyObject, Sendable {
    func detectionEngineDidUpdate(_ snapshot: DetectionSnapshot)
}

/// Turns OS observations into provider evidence on a poll.
///
/// The full poll (audio, window titles, Slack's accessibility tree) runs
/// every `pollInterval` while anything holds the microphone or any provider
/// has evidence, and every `idlePollInterval` otherwise. Nothing can become a
/// meeting without one of those changing:
///
/// - An application starting or stopping audio raises a Core Audio
///   notification, and an add-on message arrives as an event; both poll at
///   once.
/// - An application already playing audio that opens the microphone on the
///   same device raises nothing. While any application is playing, a light
///   check of the running processes' audio flags runs every `pollInterval`
///   and polls in full as soon as one holds the microphone.
///
/// So the slow idle poll costs no latency for a call that opens the
/// microphone or that the add-on reports. What it does delay is a Slack
/// huddle joined with the microphone off, which only the accessibility read
/// sees: up to `idlePollInterval` instead of `pollInterval`.
///
/// Every provider adapter here only reports what it sees. Nothing in this file
/// decides whether to record; `SessionController` does, from the evidence.
public final class DetectionEngine: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var pollInterval: Double
        public var idlePollInterval: Double
        public var slackBundleIdentifier: String
        public var slackAudioPrefixes: [String]
        public var browsers: [BrowserKind]
        public var genericDetection: Bool

        public init(
            pollInterval: Double = 0.5,
            idlePollInterval: Double = 2,
            slackBundleIdentifier: String = MeetingApp.slack.desktopBundleIdentifiers[0],
            slackAudioPrefixes: [String] = MeetingApp.slack.desktopAudioBundlePrefixes,
            browsers: [BrowserKind] = [.firefox, .chrome, .safari],
            genericDetection: Bool = true
        ) {
            self.pollInterval = pollInterval
            self.idlePollInterval = idlePollInterval
            self.slackBundleIdentifier = slackBundleIdentifier
            self.slackAudioPrefixes = slackAudioPrefixes
            self.browsers = browsers
            self.genericDetection = genericDetection
        }
    }

    private let configuration: Configuration
    private let clock: any Clock
    private let diagnostics: DiagnosticLog
    private let delegate: any DetectionEngineDelegate
    private let queue = DispatchQueue(label: "com.pipit.detection", qos: .userInitiated)
    private let lock = NSLock()

    private let slackReader: SlackAccessibilityReader
    private let zoomReader = ZoomAccessibilityReader()
    private let teamsReader = TeamsAccessibilityReader()
    private let windowReader = WindowTitleReader()
    private let audioObserver = AudioProcessObserver()

    private var slackDetector = SlackHuddleDetector()
    /// The apps whose meeting window says whether a meeting is on, each with
    /// its own detector.
    private var windowDetectors: [MeetingProvider: MeetingWindowDetector] = [
        // Zoom plays nothing in its waiting room, so a minute of two-way
        // audio there is a meeting whose window Pipit no longer recognises.
        .zoom: MeetingWindowDetector(configuration: .init(windowFallbackPromotionSeconds: 60)),
        .teams: MeetingWindowDetector(),
    ]
    /// Each window detector's last state, so a change is logged once.
    private var lastWindowStates: [MeetingProvider: MeetingWindowDetector.State] = [:]
    private var browserDetectors: [BrowserKind: BrowserMeetingDetector] = [:]
    /// Each browser tab's last reported provider and state, by browser and
    /// tab, so a change is logged once.
    private var lastTabStates: [String: String] = [:]
    private var genericDetector = GenericCallDetector()
    private var timer: DispatchSourceTimer?
    /// When the timer fires and what each tick does. Used only on `queue`.
    private var schedule: DetectionPollSchedule
    private var sensorServer: BrowserSensorServer?
    /// Safari's own socket, inside the app group. Nil on a build without the
    /// Safari extension.
    private var safariSensorServer: BrowserSensorServer?
    /// The last hello from each browser's add-on.
    private var hellos: [BrowserKind: SensorMessage.Hello] = [:]
    /// When Safari's add-on last said anything. Safari holds no connection, so
    /// silence is the only sign that the add-on was turned off or Safari quit.
    private var lastSafariContact: Double?
    /// The add-on says hello every minute while Safari runs, and a background
    /// page can miss one. Two and a half minutes of silence is it gone.
    static let safariSilenceLimit: Double = 150
    private var lastSnapshot = DetectionSnapshot()
    private var previousEvidence: [String] = []
    /// The meetings detection has confirmed, by what confirmed them, so each
    /// is recorded once as it appears rather than on every poll.
    private var confirmedMeetings: Set<String> = []

    public init(
        configuration: Configuration = Configuration(),
        clock: any Clock = SystemClock(),
        diagnostics: DiagnosticLog = .disabled,
        delegate: any DetectionEngineDelegate
    ) {
        self.configuration = configuration
        self.schedule = DetectionPollSchedule(configuration: configuration)
        self.clock = clock
        self.diagnostics = diagnostics
        self.delegate = delegate
        self.slackReader = SlackAccessibilityReader(bundleIdentifier: configuration.slackBundleIdentifier)
        for browser in configuration.browsers {
            browserDetectors[browser] = BrowserMeetingDetector(browser: browser)
        }
    }

    /// Who the meeting client says is in the call.
    ///
    /// Slack wins over the browser when both are readable, because the huddle
    /// reader sees other people's tiles directly while the extension reports
    /// whatever the page chose to render. Nothing here decides that a meeting is
    /// happening; that stays with the evidence above.
    private func reading(
        slack: SlackAccessibilityObservation,
        windows: [(app: MeetingApp, observation: MeetingWindowObservation)],
        browsers: [BrowserKind: BrowserMeetingDetector],
        neverRecord: Set<String>,
        at now: Double
    ) -> SensorReading? {
        // Who is in a call is meeting content: an app the person said never to
        // record gives no roster, even to a recording started by hand.
        if !slack.tiles.isEmpty, !MeetingApp.slack.isNeverRecorded(neverRecord: neverRecord) {
            return SensorReading(
                source: "slack-huddle-ax",
                provider: .slack,
                at: now,
                participants: slack.tiles.map {
                    SensorParticipant(id: $0.userID, displayName: $0.displayName, isSelf: $0.isSelf)
                },
                // At most one tile carries the flag, and it moves atomically, so
                // the first one holding it is the floor.
                speakingID: slack.tiles.first(where: \.isSpeaking)?.userID,
                unmutedIDs: Set(slack.tiles.filter { $0.isMuted == false }.map(\.userID)),
                // Slack's tile identifier carries `self_`, which is structural
                // rather than inferred from anything the interface renders.
                selfIsAuthoritative: true
            )
        }
        for (app, observation) in windows
        where observation.isInMeeting && !observation.tiles.isEmpty && !app.isNeverRecorded(neverRecord: neverRecord) {
            // Neither Zoom nor Teams shows a speaker to accessibility, so the
            // reading is names and mute states. Teams labels your own tile;
            // Zoom marks nobody, and processing finds you by name and by the
            // microphone.
            return SensorReading(
                source: "\(app.settingsKey)-desktop-ax",
                provider: app.provider,
                at: now,
                participants: observation.tiles.map {
                    SensorParticipant(id: $0.id, displayName: $0.displayName, isSelf: $0.isSelf)
                },
                unmutedIDs: Set(observation.tiles.filter { $0.isMuted == false }.map(\.id))
            )
        }
        for kind in [BrowserKind.firefox, .chrome, .safari] {
            // currentEvent, not lastEvent. The latter is whatever arrived most
            // recently from any tab, so a second Meet tab sitting on a landing
            // page reporting `browsing` would hide the roster of the call being
            // recorded, and a dead content script would leave a stale event
            // latched. currentEvent weighs tabs and drops the untrustworthy.
            guard let event = browsers[kind]?.sensor.currentEvent(at: now),
                event.state.isActiveCall,
                let people = event.people, !people.isEmpty
            else { continue }
            return SensorReading(
                source: "\(event.provider.rawValue)-dom",
                provider: event.provider,
                at: now,
                participants: people.map {
                    SensorParticipant(id: $0.id, displayName: $0.displayName, isSelf: $0.isSelf)
                },
                meetingID: event.meetingID,
                speakingID: event.activeSpeaker,
                unmutedIDs: Set(people.filter { $0.isMuted == false }.map(\.id)),
                // The add-on reads Slack's own tile from the same `-self_`
                // identifier the desktop reader uses.
                selfIsAuthoritative: event.provider == .slack
            )
        }
        return nil
    }

    public var snapshot: DetectionSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return lastSnapshot
    }

    public func updateGenericConfiguration(_ configuration: GenericCallDetector.Configuration) {
        lock.lock()
        genericDetector.configuration = configuration
        lock.unlock()
    }

    /// The name the huddle roster is matched against when Slack marks no tile
    /// as the local user's.
    public func updateLocalUserName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        slackDetector.localNames = trimmed.isEmpty ? [] : [trimmed]
        lock.unlock()
    }

    /// Idempotent: a second call replaces the timer rather than orphaning it.
    public func start() {
        stop()
        TeamsAccessibilityReader.resumeEnhancedInterface()
        startSensorServer()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let first = DetectionPollSchedule(configuration: configuration).startSetting
        timer.schedule(
            deadline: .now() + first.delay, repeating: first.interval,
            leeway: .milliseconds(first.leewayMilliseconds)
        )
        timer.setEventHandler { [weak self] in self?.tick() }
        lock.lock()
        self.timer = timer
        lock.unlock()
        queue.async { [weak self] in self?.schedule.reset() }
        audioObserver.start { [weak self] in self?.pollSoonIfQuiet() }
        timer.resume()
    }

    /// Polls in full soon instead of at the next idle tick; see
    /// `DetectionPollSchedule.eventArrived`.
    private func pollSoonIfQuiet() {
        queue.async { [weak self] in
            guard let self else { return }
            self.apply(self.schedule.eventArrived(at: self.clock.monotonicSeconds))
        }
    }

    /// One timer tick: a full poll, or, while quiet, only a look at the audio
    /// flags of the processes playing audio. Runs on `queue`.
    private func tick() {
        let now = clock.monotonicSeconds
        let audioStates = audioObserver.snapshot(at: now)
        if schedule.beginTick(at: now, audio: audioStates) {
            poll(at: now, audioStates: audioStates)
        } else {
            apply(schedule.pollFinished(quiet: true, audio: audioStates))
        }
    }

    /// Runs on `queue`.
    private func apply(_ setting: DetectionPollSchedule.TimerSetting?) {
        guard let setting else { return }
        lock.withLock { timer }?.schedule(
            deadline: .now() + setting.delay, repeating: setting.interval,
            leeway: .milliseconds(setting.leewayMilliseconds)
        )
    }

    /// Whether a poll found nothing that could be a meeting, so the next one
    /// can wait. Pipit's own recording holds the microphone, so detection
    /// stays fast for as long as a recording runs.
    static func isQuiet(
        audio: [ApplicationAudioState], evidence: [ProviderEvidence], slackState: SlackHuddleDetector.State
    ) -> Bool {
        evidence.isEmpty && slackState == .idle && !audio.contains(where: \.holdsMicrophone)
    }

    public func stop() {
        lock.lock()
        let timer = self.timer
        self.timer = nil
        let server = sensorServer
        sensorServer = nil
        let safariServer = safariSensorServer
        safariSensorServer = nil
        lock.unlock()
        timer?.cancel()
        audioObserver.stop()
        TeamsAccessibilityReader.clearEnhancedInterface()
        server?.stop()
        safariServer?.stop()
    }

    /// Bundle-identifier prefixes whose audio belongs to a Slack huddle.
    public var slackAudioPrefixes: [String] { configuration.slackAudioPrefixes }

    private func startSensorServer() {
        let server = BrowserSensorServer(
            diagnostics: diagnostics,
            onMessage: { [weak self] message in self?.handleSensor(message) },
            onConnectionChange: { [weak self] count in self?.handleSensorConnectionChange(count) }
        )
        do {
            try server.start()
            lock.lock()
            sensorServer = server
            lock.unlock()
        } catch {
            Log.detection.error("sensor server failed to start: \(logSafeDescription(error), privacy: .public)")
        }
        startSafariSensorServer()
    }

    /// Listens for the Safari extension. Its connections come and go with the
    /// extension's process, which the system stops between messages, so a
    /// closed connection says nothing about whether the add-on is loaded and
    /// is not reported. Silence is, in `poll`.
    private func startSafariSensorServer() {
        guard let socketURL = SafariSensorSocket.url(),
            let verifier = SensorPeerVerifier.safariExtension()
        else { return }
        let server = BrowserSensorServer(
            socketURL: socketURL,
            verifier: verifier,
            browser: .safari,
            diagnostics: diagnostics,
            onMessage: { [weak self] message in
                // Only Safari speaks on this socket, whatever a message claims.
                guard message.browser == .safari else { return }
                self?.handleSensor(message)
            }
        )
        do {
            try server.start()
            lock.withLock { safariSensorServer = server }
        } catch {
            Log.detection.error(
                "safari sensor server failed to start: \(logSafeDescription(error), privacy: .public)"
            )
        }
    }

    public var sensorStatus: BrowserSensorServer.Status? {
        lock.lock()
        defer { lock.unlock() }
        return sensorServer?.currentStatus
    }

    private func handleSensor(_ message: SensorMessage) {
        let now = clock.monotonicSeconds
        defer { pollSoonIfQuiet() }
        lock.lock()
        defer { lock.unlock() }
        if message.browser == .safari { lastSafariContact = now }
        switch message {
        case .hello(let hello):
            hellos[hello.browser] = hello
            // Once per connection, not per hello: Safari's says hello every
            // minute, and a relay repeats its hello on every reconnect.
            if browserDetectors[hello.browser]?.sensor.connection.isLoaded == false {
                diagnostics.record(
                    .browserAddonConnected(
                        browser: hello.browser, addonVersion: .version(hello.extensionVersion),
                        hostVersion: .version(hello.hostVersion), protocolVersion: hello.protocolVersion
                    ))
            }
            browserDetectors[hello.browser]?.sensorConnected(at: now)
        case .event(let event):
            noteTabState(event)
            browserDetectors[event.browser]?.receive(event, at: now)
        case .tabClosed(let browser, let tabID):
            // Tab identifiers are per browser, and another tab in the same browser
            // may still be in a call, so only this one entry is dropped.
            lastTabStates["\(browser.rawValue):\(tabID)"] = nil
            browserDetectors[browser]?.closeTab(tabID, at: now)
        case .goodbye(let browser):
            // One browser's host exiting says nothing about another's.
            forgetTabStates(of: browser)
            noteDisconnect(browser, reason: .closed)
            browserDetectors[browser]?.sensorDisconnected(at: now)
        }
    }

    private func handleSensorConnectionChange(_ count: Int) {
        let now = clock.monotonicSeconds
        lock.lock()
        defer { lock.unlock() }
        guard count == 0 else { return }
        // No relay is connected at all, so no browser that reports through one
        // is reporting. Safari reports through its own socket.
        for (browser, var detector) in browserDetectors where browser != .safari {
            forgetTabStates(of: browser)
            noteDisconnect(browser, reason: .closed)
            detector.sensorDisconnected(at: now)
            browserDetectors[browser] = detector
        }
    }

    /// Logs a tab's state when it changes, so a call the add-on missed, or a
    /// tab that won over another, can be traced afterwards. Identifiers,
    /// states and counts only: no titles, addresses or names. The caller holds
    /// the lock.
    private func noteTabState(_ event: BrowserMeetingEvent) {
        let key = "\(event.browser.rawValue):\(event.tabID.map(String.init) ?? "-")"
        let state = "\(event.provider.rawValue):\(event.state.rawValue)"
        guard lastTabStates[key] != state else { return }
        lastTabStates[key] = state
        Log.detection.notice(
            """
            browser tab \(key, privacy: .public) provider=\(event.provider.rawValue, privacy: .public) \
            state=\(event.state.rawValue, privacy: .public) people=\(event.people?.count ?? 0, privacy: .public)
            """
        )
    }

    /// Drops a browser's logged tab states when its add-on goes away, so the
    /// first report after it comes back is logged. The caller holds the lock.
    private func forgetTabStates(of browser: BrowserKind) {
        let prefix = "\(browser.rawValue):"
        lastTabStates = lastTabStates.filter { !$0.key.hasPrefix(prefix) }
    }

    /// Records an add-on going away, if it was there. The caller holds the
    /// lock.
    private func noteDisconnect(_ browser: BrowserKind, reason: DiagnosticEvent.DisconnectReason) {
        guard browserDetectors[browser]?.sensor.connection.isLoaded == true else { return }
        diagnostics.record(.browserAddonDisconnected(browser: browser, reason: reason))
    }

    /// Records each meeting the evidence confirms, once, by what confirmed it.
    /// The caller holds the lock.
    ///
    /// Only the provider, the kind of evidence and the browser: the title,
    /// the address and the roster the evidence carries stay out.
    private func noteConfirmedMeetings(_ evidence: [ProviderEvidence]) {
        var confirmed: Set<String> = []
        for item in evidence where item.confidence == .confirmed {
            guard let kind = Self.diagnosticEvidence(for: item) else { continue }
            let key = "\(item.provider.rawValue):\(kind.rawValue):\(item.browser?.rawValue ?? "-")"
            confirmed.insert(key)
            guard !confirmedMeetings.contains(key) else { continue }
            diagnostics.record(
                .detectionMeeting(
                    source: SessionController.source(for: item.provider), evidence: kind, browser: item.browser
                ))
        }
        confirmedMeetings = confirmed
    }

    /// The contract's evidence kinds. A manual start is not detection.
    static func diagnosticEvidence(for item: ProviderEvidence) -> DiagnosticEvent.Evidence? {
        switch item.source {
        case .browserSensor: .browserAddon
        case .accessibility: item.provider == .slack ? .slack : .accessibility
        case .native: item.browser == nil ? .processAudio : .windowTitle
        case .manual: nil
        }
    }

    /// Feeds one window-read app's detector a poll and returns its evidence.
    /// Called with the lock held.
    private func windowEvidence(
        _ reading: (app: MeetingApp, observation: MeetingWindowObservation), audioStates: [ApplicationAudioState],
        at now: Double
    ) -> ProviderEvidence? {
        let (app, observation) = reading
        let prefixes = app.desktopAudioBundlePrefixes
        var detector = windowDetectors[app.provider] ?? MeetingWindowDetector()
        let holdsMicrophone = audioObserver.holdsMicrophone(bundlePrefixes: prefixes, in: audioStates)
        let producesOutput = audioObserver.producesOutput(bundlePrefixes: prefixes, in: audioStates)
        detector.update(
            observation: observation, holdsMicrophone: holdsMicrophone, producesOutput: producesOutput, at: now
        )
        windowDetectors[app.provider] = detector
        if detector.state != lastWindowStates[app.provider] ?? .idle {
            lastWindowStates[app.provider] = detector.state
            Log.detection.notice(
                """
                \(app.settingsKey, privacy: .public) detector \(detector.state.rawValue, privacy: .public) \
                window=\(observation.hasMeetingWindow, privacy: .public) \
                inMeeting=\(observation.isInMeeting, privacy: .public) \
                tiles=\(observation.tiles.count, privacy: .public) \
                byAudio=\(detector.joinedByAudio, privacy: .public) \
                accessibilityUnavailable=\(observation.accessibilityUnavailable, privacy: .public) \
                unreadable=\(observation.isUnreadable, privacy: .public) \
                mic=\(holdsMicrophone, privacy: .public) output=\(producesOutput, privacy: .public)
                """
            )
        }
        // A join preview is a candidate to the detector but not to the session:
        // arming capture there would open the microphone while the person is
        // only looking at it. Once the app holds the microphone, it arms.
        let confidence: MeetingConfidence =
            switch detector.state {
            case .joined, .leaving: .confirmed
            case .candidate: detector.isWaiting ? .candidate : .none
            case .idle: .none
            }
        guard confidence > .none else { return nil }
        return ProviderEvidence(
            provider: app.provider,
            confidence: confidence,
            // Joined on audio, the window said nothing, and diagnostics should
            // say so.
            source: detector.joinedByAudio ? .native : .accessibility,
            title: detector.topic,
            applicationBundleID: app.desktopBundleIdentifiers[0],
            audioBundlePrefixes: prefixes,
            // A stage before a meeting belongs to the next join.
            joinID: detector.state == .candidate ? detector.joinCount + 1 : detector.joinCount
        )
    }

    /// Reads Zoom's and Teams' meeting windows. Called without the lock: each
    /// read crosses into another process and can block while the app is busy.
    private func readMeetingWindows(
        audioStates: [ApplicationAudioState]
    ) -> [(app: MeetingApp, observation: MeetingWindowObservation)] {
        // Teams' window is a web page, read deep only while a meeting may be on.
        let teamsMayBeInMeeting =
            audioObserver.holdsMicrophone(
                bundlePrefixes: MeetingApp.teams.desktopAudioBundlePrefixes, in: audioStates
            ) || lock.withLock { windowDetectors[.teams]?.state != .idle }
        return [
            (.zoom, zoomReader.read()),
            (.teams, teamsReader.read(mayBeInMeeting: teamsMayBeInMeeting)),
        ]
    }

    private func poll(at now: Double, audioStates: [ApplicationAudioState]) {
        // A window title on its own is never a meeting: every native path
        // needs the microphone too. So a quiet poll with the microphone free
        // skips the window list, and the poll the microphone opening triggers
        // reads it while the meeting page is still in front.
        let readsTitles = !schedule.isQuiet || audioStates.contains(where: \.holdsMicrophone)
        let titles = readsTitles ? windowReader.allTitles() : [:]

        var evidence: [ProviderEvidence] = []

        let slackHoldsMic = audioObserver.holdsMicrophone(
            bundlePrefixes: configuration.slackAudioPrefixes, in: audioStates
        )
        // A muted huddle may stop holding the microphone, so the detector's own
        // state counts too.
        let slackDetectorActive = lock.withLock { slackDetector.state != .idle }
        // Read accessibility before taking the lock: the walk crosses into
        // another process and can block for seconds when Slack is busy.
        let slackObservation = slackReader.read(
            huddleMayBeRunning: slackHoldsMic || slackDetectorActive
        )
        let windowObservations = readMeetingWindows(audioStates: audioStates)
        // Stamped after the walk, because the tiles describe the call as of
        // when the read finished. Stamping with the poll's start put every turn
        // boundary early by however long the walk took, and inflated the
        // cadence estimate that decides when a silence ends a turn.
        let observedAt = clock.monotonicSeconds

        lock.lock()

        // Slack
        let slackProducesOutput = audioObserver.producesOutput(
            bundlePrefixes: configuration.slackAudioPrefixes, in: audioStates
        )
        _ = slackDetector.update(
            observation: slackObservation,
            helperHoldsMicrophone: slackHoldsMic,
            helperProducingOutput: slackProducesOutput,
            at: now
        )
        let slackConfidence: MeetingConfidence =
            switch slackDetector.state {
            case .joined, .leaving: .confirmed
            case .candidate: .candidate
            case .idle: .none
            }
        if slackConfidence > .none {
            evidence.append(
                ProviderEvidence(
                    provider: .slack,
                    confidence: slackConfidence,
                    source: .accessibility,
                    title: slackDetector.conversationTitle,
                    titleOrigin: slackDetector.titleOrigin,
                    muted: slackDetector.isMuted,
                    applicationBundleID: configuration.slackBundleIdentifier,
                    audioBundlePrefixes: configuration.slackAudioPrefixes,
                    // A candidate is the next huddle, never the last one.
                    joinID: slackDetector.state == .candidate ? slackDetector.joinCount + 1 : slackDetector.joinCount
                ))
        }

        // Zoom and Teams
        evidence += windowObservations.compactMap { windowEvidence($0, audioStates: audioStates, at: now) }

        // Browsers
        if let contact = lastSafariContact, now - contact > Self.safariSilenceLimit {
            noteDisconnect(.safari, reason: .silence)
            browserDetectors[.safari]?.sensorDisconnected(at: now)
            lastSafariContact = nil
        }
        for (browser, var detector) in browserDetectors {
            let ownerTitles = browser.windowOwnerNames.flatMap { titles[$0] ?? [] }
            let native = BrowserMeetingDetector.NativeSignals(
                browserHoldsMicrophone: audioObserver.holdsMicrophone(
                    bundlePrefixes: browser.audioBundlePrefixes, in: audioStates
                ),
                browserProducesOutput: audioObserver.producesOutput(
                    bundlePrefixes: browser.audioBundlePrefixes, in: audioStates
                ),
                windowTitles: ownerTitles
            )
            let result = detector.update(native: native, at: now)
            browserDetectors[browser] = detector
            if result.confidence > .none { evidence.append(result) }
        }

        // Unsupported applications
        if configuration.genericDetection {
            // Safari's audio comes from WebKit's processes, which carry a call on
            // any site and which other applications share. They stay with the
            // generic detector unless Safari has a meeting of its own, so a call
            // on a site the add-on does not read is still found.
            // Apps with a detector of their own are left to it. Every other
            // meeting app's calls come through here, filed under the app.
            let knownPrefixes =
                configuration.slackAudioPrefixes
                + MeetingApp.all.filter(\.hasOwnDesktopDetector).flatMap(\.desktopAudioBundlePrefixes)
                + configuration.browsers.flatMap(\.bundleIdentifiers)
                + evidence.compactMap(\.browser).flatMap(\.audioBundlePrefixes)
            let unknownAudio = audioStates.filter { state in
                !knownPrefixes.contains { state.bundleIdentifier.hasPrefix($0) }
            }
            // Only an application holding the microphone can be a call, and
            // only then is its window title wanted.
            let windowTitlesByBundle =
                unknownAudio.contains(where: \.holdsMicrophone)
                ? windowReader.titlesByBundleIdentifier(from: titles) : [:]
            let unknownStates =
                unknownAudio
                .map { state in
                    ApplicationAudioState(
                        bundleIdentifier: state.bundleIdentifier,
                        processID: state.processID,
                        holdsMicrophone: state.holdsMicrophone,
                        producesOutput: state.producesOutput,
                        isFrontmost: state.isFrontmost,
                        windowTitle: windowTitlesByBundle[state.bundleIdentifier]
                    )
                }
            // The events drive the detector's own state machine; the evidence is
            // what the session acts on.
            for event in genericDetector.update(states: unknownStates, at: now) {
                // An app found by the microphone alone: the log is the only
                // record of what promoted it, which is what tells a microphone
                // test from a call afterwards.
                switch event {
                case .callLikely(let candidate):
                    Log.detection.notice(
                        """
                        generic call likely app=\(candidate.bundleIdentifier, privacy: .public) \
                        held=\(candidate.heldForSeconds, format: .fixed(precision: 1), privacy: .public) \
                        twoWay=\(candidate.hasTwoWayAudio, privacy: .public) \
                        preapproved=\(candidate.isPreapproved, privacy: .public)
                        """
                    )
                case .callEnded(let bundleIdentifier):
                    Log.detection.notice("generic call ended app=\(bundleIdentifier, privacy: .public)")
                case .none:
                    break
                }
            }
            evidence.append(contentsOf: genericDetector.currentEvidence())
        }

        // Never record holds for every detector, not only the generic one
        // whose prompt fills the list.
        let neverRecord = genericDetector.configuration.neverRecord
        evidence.removeAll { $0.isNeverRecorded(neverRecord: neverRecord) }

        let snapshot = DetectionSnapshot(
            evidence: evidence,
            slackState: slackDetector.state,
            browserSensor: browserDetectors[.firefox]?.sensor.connection ?? .absent,
            hasAccessibility: AccessibilityBridge.isTrusted,
            hasWindowTitles: readsTitles
                ? !titles.isEmpty || windowReader.hasTitleAccess : lastSnapshot.hasWindowTitles,
            roster: reading(
                slack: slackObservation, windows: windowObservations, browsers: browserDetectors,
                neverRecord: neverRecord, at: observedAt
            ),
            sensorHello: hellos[.firefox],
            browserSensors: browserDetectors.mapValues(\.sensor.connection),
            sensorHellos: hellos
        )
        let labels = evidence.map { item in
            "\(item.provider.rawValue):\(item.confidence.rawValue):\(item.source.rawValue)"
        }
        let evidenceChanged = previousEvidence != labels
        previousEvidence = labels
        lastSnapshot = snapshot
        noteConfirmedMeetings(evidence)
        let quiet = Self.isQuiet(audio: audioStates, evidence: evidence, slackState: slackDetector.state)
        lock.unlock()

        apply(schedule.pollFinished(quiet: quiet, audio: audioStates))

        if evidenceChanged {
            // Notice rather than info so a `log show` after the fact still has
            // the trail; this fires only when the evidence set changes.
            Log.detection.notice(
                "evidence: \(labels.isEmpty ? "none" : labels.joined(separator: ", "), privacy: .public)"
            )
        }
        delegate.detectionEngineDidUpdate(snapshot)
    }
}

extension NSLock {
    func withLock<Result>(_ body: () throws -> Result) rethrows -> Result {
        lock()
        defer { unlock() }
        return try body()
    }
}

extension BrowserKind {
    /// The name CoreGraphics reports as the window owner.
    var windowOwnerNames: [String] {
        switch self {
        case .firefox: ["firefox", "Firefox", "Firefox Developer Edition", "Nightly"]
        case .chrome:
            [
                "Google Chrome", "Google Chrome Beta", "Google Chrome Canary", "Brave Browser",
                "Brave Browser Beta", "Microsoft Edge", "Microsoft Edge Beta", "Arc", "Vivaldi", "Chromium",
            ]
        case .safari: ["Safari", "Safari Technology Preview"]
        case .unknown: []
        }
    }
}
