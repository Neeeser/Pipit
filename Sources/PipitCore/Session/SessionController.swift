import Foundation

public enum SessionState: String, Sendable, Equatable, Codable {
    case idle
    /// Capture is running into memory; nothing is on disk.
    case candidate
    case recording
    /// The meeting evidence dropped but may come back. Capture keeps running.
    case reconnecting
    case ending
    case ended
}

/// How a provider should be handled when detected.
public struct ProviderPolicy: Codable, Sendable, Equatable {
    public enum AutoStart: String, Codable, Sendable {
        case always
        case ask
        case never
    }

    public var autoStart: AutoStart
    /// Whether provider evidence is allowed to end the recording.
    public var autoStop: Bool

    public init(autoStart: AutoStart = .always, autoStop: Bool = true) {
        self.autoStart = autoStart
        self.autoStop = autoStop
    }
}

/// The recording policy for each meeting app, plus calls in apps Pipit has no
/// definition for.
///
/// Every app in `MeetingApp.all` has an entry, filled with its default when
/// the settings file has none, so two policies with the same choices compare
/// equal whether they came from a file or from `init`.
public struct ProviderPolicies: Codable, Sendable, Equatable {
    private var apps: [MeetingProvider: ProviderPolicy]
    public var unknownCalls: ProviderPolicy
    /// Automatic detection is paused entirely. Manual recording still works.
    public var detectionPaused: Bool

    public init(
        unknownCalls: ProviderPolicy = ProviderPolicy(autoStart: .ask),
        detectionPaused: Bool = false
    ) {
        self.apps = Dictionary(uniqueKeysWithValues: MeetingApp.all.map { ($0.provider, $0.defaultPolicy) })
        self.unknownCalls = unknownCalls
        self.detectionPaused = detectionPaused
    }

    /// The policy for a provider. `unknown` is `unknownCalls`.
    public subscript(provider: MeetingProvider) -> ProviderPolicy {
        get {
            guard let app = provider.app else { return unknownCalls }
            return apps[provider] ?? app.defaultPolicy
        }
        set {
            if provider.app == nil {
                unknownCalls = newValue
            } else {
                apps[provider] = newValue
            }
        }
    }

    public func policy(for provider: MeetingProvider) -> ProviderPolicy { self[provider] }

    /// Each app is saved under its own `settingsKey`, which for the first four
    /// apps is the name of the property they were once stored in, so a file
    /// written before the definitions existed reads back unchanged.
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }

        static let unknownCalls = Key("unknownCalls")
        static let detectionPaused = Key("detectionPaused")
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let defaults = ProviderPolicies()
        var apps: [MeetingProvider: ProviderPolicy] = [:]
        for app in MeetingApp.all {
            apps[app.provider] =
                try container.decodeIfPresent(ProviderPolicy.self, forKey: Key(app.settingsKey))
                ?? app.defaultPolicy
        }
        self.apps = apps
        unknownCalls =
            try container.decodeIfPresent(ProviderPolicy.self, forKey: .unknownCalls) ?? defaults.unknownCalls
        detectionPaused =
            try container.decodeIfPresent(Bool.self, forKey: .detectionPaused) ?? defaults.detectionPaused
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        for app in MeetingApp.all {
            try container.encode(self[app.provider], forKey: Key(app.settingsKey))
        }
        try container.encode(unknownCalls, forKey: .unknownCalls)
        try container.encode(detectionPaused, forKey: .detectionPaused)
    }
}

/// What the runtime should do next.
public enum SessionAction: Sendable, Equatable {
    /// Start both capture sources into the pre-roll ring.
    case armCapture(scope: RemoteTargetScope, capturesRemote: Bool)
    /// Point the remote tap at a different application.
    case retargetCapture(scope: RemoteTargetScope)
    /// Create the meeting directory and start writing segments, flushing pre-roll.
    case commitRecording(CommitRequest)
    /// The meeting's evidence is gone and the reconnect window has started.
    /// Segments close and capture falls back to the memory ring, so the wait is
    /// not part of the recording.
    case pauseCapture(reason: String)
    /// A reconnect landed back in the same meeting.
    case beginRun(reason: String)
    /// Metadata learned after the recording started.
    case updateEvidence(ProviderEvidence)
    /// A candidate that never became a meeting.
    case discardCapture(reason: String)
    case finishRecording(reason: String)
    /// A probable call in an unsupported application: already recording, ask now.
    case askToKeepProvisional(bundleIdentifier: String, title: String?)
    case notify(SessionNotice)
}

public struct CommitRequest: Sendable, Equatable {
    public var source: MeetingSource
    public var provider: MeetingProvider
    public var titles: TitleCandidates
    public var providerMeetingID: String?
    public var url: String?
    public var browser: BrowserKind?
    public var applicationBundleID: String?
    public var isProvisional: Bool
    public var startedAt: Date

    public init(
        source: MeetingSource, provider: MeetingProvider, titles: TitleCandidates,
        providerMeetingID: String?, url: String?, browser: BrowserKind?,
        applicationBundleID: String?, isProvisional: Bool, startedAt: Date
    ) {
        self.source = source
        self.provider = provider
        self.titles = titles
        self.providerMeetingID = providerMeetingID
        self.url = url
        self.browser = browser
        self.applicationBundleID = applicationBundleID
        self.isProvisional = isProvisional
        self.startedAt = startedAt
    }
}

public enum SessionNotice: Sendable, Equatable {
    case startedRecording(provider: MeetingProvider, title: String?)
    case finishedRecording(title: String?)
    case reconnecting(provider: MeetingProvider)
    case otherBrowserTabAudible
}

/// Provider-independent meeting lifecycle.
///
/// Provider adapters only produce evidence. This decides what a session is, when
/// capture starts, when it becomes files, and when the meeting is over. A meeting
/// is not the same object as a recording: one meeting can contain several runs
/// separated by a disconnect, and the source segments of each are immutable.
public struct SessionController: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// How long a confirmed meeting stays open after its evidence vanishes.
        /// Covers a page refresh, a browser restart, and a network blip.
        public var reconnectWindowSeconds: Double
        /// How long a candidate can sit unconfirmed before its buffered audio is
        /// dropped. A Meet prejoin screen left open forever should cost nothing.
        public var candidateTimeoutSeconds: Double
        /// How long a candidate survives with no evidence at all before its
        /// buffered audio is dropped.
        public var candidateEvidenceGraceSeconds: Double

        /// The range Settings offers for the reconnect window. Held here so the
        /// picker and a value read off disk agree.
        public static let reconnectWindowRange: ClosedRange<Double> = 10...180

        public init(
            reconnectWindowSeconds: Double = 30,
            candidateTimeoutSeconds: Double = 600,
            candidateEvidenceGraceSeconds: Double = 20
        ) {
            self.reconnectWindowSeconds = reconnectWindowSeconds
            self.candidateTimeoutSeconds = candidateTimeoutSeconds
            self.candidateEvidenceGraceSeconds = candidateEvidenceGraceSeconds
        }
    }

    public struct Snapshot: Sendable, Equatable {
        public var state: SessionState = .idle
        public var source: MeetingSource?
        public var provider: MeetingProvider = .unknown
        public var title: String?
        public var providerMeetingID: String?
        /// The detector's join number for a desktop meeting with no code.
        public var joinID: Int?
        public var startedAt: Date?
        public var isProvisional = false
        public var isManual = false
        public var runCount = 0
    }

    public var configuration: Configuration
    public var policies: ProviderPolicies
    public private(set) var snapshot = Snapshot()

    /// When the meeting ends unless its call comes back, on the clock `update`
    /// is given: the reconnect window, counted from the first poll that missed
    /// the call. Nil while the call is seen.
    public var endDeadline: Double? {
        guard snapshot.state == .reconnecting else { return nil }
        return reconnectingSince.map { $0 + configuration.reconnectWindowSeconds }
    }

    /// How long a call stays the current one after its evidence stops, when
    /// the question is whether a different call took over or a declined call
    /// is over. One missed poll is detection noise, not a new call. The wait
    /// for a rejoin is the reconnect window instead.
    static let takeoverGraceSeconds: Double = 4

    private var candidateSince: Double?
    private var candidateEvidenceLostAt: Double?
    private var lastConfirmedAt: Double?
    private var evidence: ProviderEvidence?
    /// When this meeting's evidence went missing while another call was
    /// confirmed, for the takeover grace.
    private var missingBesideOtherCallSince: Double?
    private var reconnectingSince: Double?
    private var announcedOtherTabs = false
    /// A call the user has answered for: the provisional prompt was declined, or
    /// the recording was stopped by hand.
    ///
    /// Evidence is reasserted on every poll, so an answer the session did not
    /// remember was undone half a second later. A declined prompt went idle,
    /// read the same evidence again and asked again. A stopped huddle went idle
    /// and recorded itself again, which is where the one-second meetings after
    /// every Slack huddle came from. The answer is released once that call stops
    /// producing evidence, which is what makes the next call start afresh.
    ///
    /// The provider is part of the identity because the application alone is a
    /// browser for anything running in a tab. Stopping one call must not stop a
    /// Meet in the same browser from recording.
    private struct SuppressedCall {
        let provider: MeetingProvider
        /// Normalised to the application, so a helper rotating under the call
        /// does not read as a different one.
        let application: String
        /// Set when the call had one. A different identifier on the same provider
        /// is a different meeting, and it records normally.
        let meetingID: String?
        /// The detector's number for a desktop meeting, which has no code. A
        /// different number is treated as a different meeting. The detector
        /// also gives a new one when it loses a meeting and finds it again.
        var joinID: Int?
        var lastSeen: Double
        /// Set for a candidate that timed out. The page is refused as a
        /// candidate until its evidence goes away, but a confirmed call on it
        /// still records: someone who sat on a prejoin for ten minutes and
        /// then joined is in a meeting.
        var candidateOnly = false
    }

    private var suppressed: [SuppressedCall] = []
    /// What the open prompt asked about. The evidence moves on while the prompt
    /// waits for an answer, so reading the answer's subject from it recorded
    /// whichever call happened to be strongest when the user clicked.
    private var askedAbout: (provider: MeetingProvider, application: String)?
    /// What the process tap is currently pointed at, so a change of provider
    /// between arming and confirming retargets it instead of recording the
    /// wrong application.
    private var armedScope: RemoteTargetScope = .bundlePrefixes([])
    /// When each call was first seen and last seen, by `callKey`, so the newer
    /// of a Discord call and an unrecognised one can win. A call missing from
    /// a few polls keeps its first sighting.
    private var sightings: [String: (first: Double, last: Double)] = [:]

    public init(
        configuration: Configuration = Configuration(),
        policies: ProviderPolicies = ProviderPolicies()
    ) {
        self.configuration = configuration
        self.policies = policies
    }

    // MARK: - automatic detection

    /// Feeds the strongest current evidence from every detector.
    public mutating func update(
        evidence allEvidence: [ProviderEvidence], now: Double, wallClock: Date
    ) -> [SessionAction] {
        ageSuppressedCalls(in: allEvidence, now: now)
        noteSightings(of: allEvidence, now: now)

        guard !snapshot.isManual else {
            // A manually started recording is the user's, and provider state never
            // ends it. Evidence is still recorded so the meeting gets a title.
            if let best = strongest(of: allEvidence), best.confidence >= .candidate {
                return absorbEvidence(best)
            }
            return []
        }

        guard !policies.detectionPaused else {
            switch snapshot.state {
            case .candidate:
                return finishCandidate(reason: "detection_paused")
            case .recording, .reconnecting, .ending:
                // A session already under way is finished rather than frozen:
                // leaving it in reconnecting keeps writing segments forever and
                // never hands the meeting to processing.
                return finishRecording(reason: "detection_paused")
            case .idle, .ended:
                return []
            }
        }

        let best = strongest(of: allEvidence)
        var actions: [SessionAction] = []

        switch snapshot.state {
        case .idle, .ended:
            // A browser that has just let go of the microphone is a call
            // ending. Arming on it opened the microphone right after the
            // person stopped that call's recording.
            guard let best = strongest(of: allEvidence.filter { !$0.microphoneJustReleased }),
                best.confidence >= .candidate
            else { return [] }
            let policy = policies.policy(for: best.provider)
            guard policy.autoStart != .never else { return [] }
            evidence = best
            candidateSince = now
            snapshot.state = .candidate
            snapshot.provider = best.provider
            snapshot.title = best.title
            snapshot.providerMeetingID = best.meetingID
            snapshot.joinID = best.joinID
            armedScope = .bundlePrefixes(best.audioBundlePrefixes)
            actions.append(
                .armCapture(
                    scope: .bundlePrefixes(best.audioBundlePrefixes), capturesRemote: true
                ))
            if best.confidence == .confirmed {
                actions.append(contentsOf: confirm(best, now: now, wallClock: wallClock))
            }
            return actions

        case .candidate:
            guard let best, best.confidence >= .candidate else {
                // Measured from when evidence was lost, not from when the
                // candidate began: Slack holds the microphone for 12 s before the
                // user joins, and one flap must not throw the pre-roll away.
                if candidateEvidenceLostAt == nil { candidateEvidenceLostAt = now }
                if let lostAt = candidateEvidenceLostAt,
                    now - lostAt >= configuration.candidateEvidenceGraceSeconds
                {
                    return finishCandidate(reason: "candidate_evidence_gone")
                }
                return []
            }
            candidateEvidenceLostAt = nil
            actions.append(contentsOf: absorbEvidence(best))
            if best.confidence == .confirmed {
                actions.append(contentsOf: confirm(best, now: now, wallClock: wallClock))
            } else if let since = candidateSince,
                now - since >= configuration.candidateTimeoutSeconds
            {
                // The same evidence re-armed the candidate on the next poll,
                // and the microphone and the tap ran all afternoon on a
                // browser tab nobody was meeting in, ten minutes at a time.
                suppressCurrentCall(now: now, candidateOnly: true)
                return finishCandidate(reason: "candidate_timeout")
            }
            return actions

        case .recording:
            if let best, continuesInSameApplication(best) {
                missingBesideOtherCallSince = nil
                return []
            }
            if let best, best.confidence == .confirmed, !matchesCurrentMeeting(best) {
                // Another app's call is the strongest only because this
                // meeting's evidence is missing: one missed poll is not the
                // other call taking over, so it waits out the takeover grace. A call
                // that outranks this one while it is still there takes over at
                // once.
                let currentIsMissing =
                    best.provider != snapshot.provider
                    && !allEvidence.contains { $0.provider == snapshot.provider && $0.confidence > .none }
                if currentIsMissing {
                    if missingBesideOtherCallSince == nil { missingBesideOtherCallSince = now }
                    if let since = missingBesideOtherCallSince, now - since < Self.takeoverGraceSeconds {
                        return []
                    }
                }
                // A different meeting on the same provider is a new meeting, not
                // a continuation; merging them would produce one directory with
                // two calls in it.
                var actions = finishRecording(reason: "meeting_changed")
                actions.append(contentsOf: update(evidence: allEvidence, now: now, wallClock: wallClock))
                return actions
            }
            if let best, best.confidence == .confirmed {
                lastConfirmedAt = now
                missingBesideOtherCallSince = nil
                return absorbEvidence(best)
            }
            // Weaker evidence still means the meeting is there. Only its absence
            // starts the clock, because over-recording is the cheaper failure.
            // The evidence has to come from this meeting's own provider: Slack
            // touching the microphone must not hold a Meet recording open.
            if let best, best.confidence == .candidate, best.provider == snapshot.provider,
                matchesCurrentMeeting(best)
            {
                missingBesideOtherCallSince = nil
                return absorbEvidence(best)
            }
            let policy = policies.policy(for: snapshot.provider)
            guard policy.autoStop else { return [] }
            // The reconnect window is the only wait. Writing stops at the first
            // missed poll, and a rejoin starts a new run of the same meeting
            // with the 15-second pre-roll in front, so a call that comes
            // straight back loses no audio.
            snapshot.state = .reconnecting
            reconnectingSince = now
            missingBesideOtherCallSince = nil
            return [
                .pauseCapture(reason: "provider_evidence_gone"),
                .notify(.reconnecting(provider: snapshot.provider)),
            ]

        case .reconnecting:
            if let best, best.confidence == .confirmed, continuesInSameApplication(best) {
                return resumeRun(now: now)
            }
            if let best, best.confidence == .confirmed, matchesCurrentMeeting(best) {
                var resumed = resumeRun(now: now)
                resumed.append(contentsOf: absorbEvidence(best))
                if !best.audioBundlePrefixes.isEmpty {
                    resumed.append(.retargetCapture(scope: .bundlePrefixes(best.audioBundlePrefixes)))
                }
                return resumed
            }
            if let best, best.confidence == .confirmed {
                // Confirmed evidence for a different meeting: end this one now
                // rather than losing the first 90 seconds of the next.
                var actions = finishRecording(reason: "meeting_changed")
                actions.append(contentsOf: update(evidence: allEvidence, now: now, wallClock: wallClock))
                return actions
            }
            if let since = reconnectingSince, now - since >= configuration.reconnectWindowSeconds {
                return finishRecording(reason: "provider_ended")
            }
            return []

        case .ending:
            return finishRecording(reason: "ending")
        }
    }

    // MARK: - manual control

    /// Manual remote recording, in-person recording, or a provisional unknown call.
    public mutating func startManual(
        source: MeetingSource, scope: RemoteTargetScope, titles: TitleCandidates,
        now: Double, wallClock: Date, isProvisional: Bool = false,
        applicationBundleID: String? = nil
    ) -> [SessionAction] {
        // Starting from a candidate is the common case for Slack, which opens the
        // microphone about twelve seconds before the user joins. Refusing here
        // made the menu item do nothing during exactly that window.
        let wasCandidate = snapshot.state == .candidate
        guard snapshot.state == .idle || snapshot.state == .ended || wasCandidate else { return [] }
        snapshot = Snapshot()
        // This starts a session without going through reset(), so an unanswered
        // question from an earlier one would otherwise still be here to answer.
        askedAbout = nil
        snapshot.state = .recording
        snapshot.source = source
        snapshot.provider = source.provider
        snapshot.isManual = !isProvisional
        snapshot.isProvisional = isProvisional
        snapshot.startedAt = wallClock
        snapshot.title = titles.human ?? titles.provider
        snapshot.runCount = 1
        lastConfirmedAt = now

        // Arming again discards the pre-roll, so a capture that is already running
        // for a candidate is retargeted instead. An in-person recording has no
        // remote track, so that one is rebuilt.
        let reuseArmedCapture = wasCandidate && source.capturesRemoteAudio
        let capture: SessionAction =
            reuseArmedCapture
            ? .retargetCapture(scope: scope)
            : .armCapture(scope: scope, capturesRemote: source.capturesRemoteAudio)
        armedScope = scope
        var actions: [SessionAction] = [
            capture,
            .commitRecording(
                CommitRequest(
                    source: source, provider: source.provider, titles: titles,
                    providerMeetingID: nil, url: nil, browser: nil,
                    applicationBundleID: applicationBundleID,
                    isProvisional: isProvisional, startedAt: wallClock
                )),
        ]
        if isProvisional, let applicationBundleID {
            askedAbout = (provider: source.provider, application: applicationBundleID)
            actions.append(
                .askToKeepProvisional(
                    bundleIdentifier: applicationBundleID, title: titles.window
                ))
        } else {
            actions.append(
                .notify(
                    .startedRecording(
                        provider: source.provider, title: titles.resolved
                    )))
        }
        return actions
    }

    /// Ends the session on the user's word.
    public mutating func stop(reason: String, now: Double) -> [SessionAction] {
        switch snapshot.state {
        case .recording, .reconnecting, .ending:
            suppressCurrentCall(now: now)
            return finishRecording(reason: reason)
        case .candidate:
            suppressCurrentCall(now: now)
            return finishCandidate(reason: reason)
        case .idle, .ended:
            return []
        }
    }

    /// Remembers the call the session was on, so the evidence that is still
    /// there does not start it again on the next poll. Read before the reset,
    /// which is where the evidence lives.
    private mutating func suppressCurrentCall(now: Double, candidateOnly: Bool = false) {
        guard let evidence, let bundle = evidence.applicationBundleID else { return }
        let call = SuppressedCall(
            provider: evidence.provider,
            application: MicrophoneIgnoreList.applicationIdentifier(for: bundle),
            meetingID: evidence.meetingID ?? snapshot.providerMeetingID,
            joinID: evidence.joinID ?? snapshot.joinID,
            lastSeen: now,
            candidateOnly: candidateOnly
        )
        suppressed.removeAll { existing in
            existing.provider == call.provider
                && existing.application == call.application
                && existing.meetingID == call.meetingID && existing.joinID == call.joinID
        }
        suppressed.append(call)
    }

    /// Answer to "This looks like a meeting. Keep recording?".
    public mutating func resolveProvisional(
        keep: Bool, reason: String, now: Double
    ) -> [SessionAction] {
        guard snapshot.isProvisional else { return [] }
        snapshot.isProvisional = false
        if keep { return [] }
        if let asked = askedAbout {
            // The prompt is raised per call, not per meeting, so the question the
            // user answered covers every meeting that application reports.
            suppressed.append(
                SuppressedCall(
                    provider: asked.provider,
                    application: MicrophoneIgnoreList.applicationIdentifier(for: asked.application),
                    meetingID: nil,
                    lastSeen: now
                ))
        }
        return finishRecording(reason: reason, discard: true)
    }

    /// Releases each suppressed call once it is over.
    ///
    /// A call is over when it stops being confirmed, after the takeover grace,
    /// rather than when its application goes quiet. Slack
    /// idles on the microphone between huddles, so waiting for silence held the
    /// answer over the next huddle too and recorded nothing when the user left
    /// one call and joined another.
    private mutating func ageSuppressedCalls(in allEvidence: [ProviderEvidence], now: Double) {
        suppressed = suppressed.compactMap { call in
            let stillThere = allEvidence.contains { candidate in
                Self.matches(call, candidate) && Self.holds(call, against: candidate)
            }
            if stillThere {
                var seen = call
                seen.lastSeen = now
                return seen
            }
            return now - call.lastSeen >= Self.takeoverGraceSeconds ? nil : call
        }
    }

    /// Whether this evidence is the kind the call is suppressed for. An
    /// answered call is held by the confirmed evidence it was answered on; a
    /// timed-out candidate is held by candidate evidence and released by
    /// confirmed evidence, which records.
    private static func holds(_ call: SuppressedCall, against candidate: ProviderEvidence) -> Bool {
        call.candidateOnly
            ? candidate.confidence == .candidate
            : candidate.confidence == .confirmed
    }

    private static func matches(_ call: SuppressedCall, _ candidate: ProviderEvidence) -> Bool {
        guard candidate.provider == call.provider,
            let application = candidate.applicationBundleID,
            MicrophoneIgnoreList.applicationIdentifier(for: application) == call.application
        else { return false }
        if let stopped = call.joinID, let joined = candidate.joinID, stopped != joined { return false }
        guard let suppressedID = call.meetingID, let candidateID = candidate.meetingID else {
            return true
        }
        return suppressedID == candidateID
    }

    // MARK: - internals

    /// Picks the evidence to act on.
    ///
    /// Providers the user set to never record are removed first: leaving them in
    /// would let an open Zoom tab suppress a real Meet. The ordering is total, so
    /// the choice does not depend on the order detectors happened to report in.
    private func strongest(of evidence: [ProviderEvidence]) -> ProviderEvidence? {
        let candidates =
            evidence
            .filter { $0.confidence > .none }
            .filter { policies.policy(for: $0.provider).autoStart != .never }
            .filter { candidate in
                !suppressed.contains { Self.matches($0, candidate) && Self.holds($0, against: candidate) }
            }
        let discordStart =
            candidates
            .filter { $0.provider == .discord }
            .compactMap { sightings[Self.callKey($0)]?.first }
            .min()
        return candidates.max { lhs, rhs in
            Self.ranksBelow(lhs, rhs, discordStart: discordStart, sightings: sightings)
        }
    }

    /// The order calls are chosen in, total so the winner never depends on the
    /// order detectors reported in: confidence, then recognised apps above
    /// Discord and calls Pipit does not recognise, then among those the call
    /// the person picked up last, then the provider tier, the source, and the
    /// names.
    ///
    /// The call picked up last: a call Pipit does not recognise that started
    /// more than `simultaneousSeconds` after the Discord call ranks by when it
    /// started, above Discord; one that started before it, or with it, ranks
    /// below. A phone call taken while a Discord channel stays open is
    /// recorded, and a noise filter that opens the microphone as Discord does,
    /// or ran all day, does not interrupt the Discord call.
    static func ranksBelow(
        _ lhs: ProviderEvidence, _ rhs: ProviderEvidence, discordStart: Double?,
        sightings: [String: (first: Double, last: Double)]
    ) -> Bool {
        if lhs.confidence != rhs.confidence { return lhs.confidence < rhs.confidence }
        let lhsRecognised = tier(lhs.provider) == 2
        let rhsRecognised = tier(rhs.provider) == 2
        if lhsRecognised != rhsRecognised { return rhsRecognised }
        if !lhsRecognised {
            let lhsStart = pickedUp(lhs, discordStart: discordStart, sightings: sightings)
            let rhsStart = pickedUp(rhs, discordStart: discordStart, sightings: sightings)
            if lhsStart != rhsStart { return lhsStart < rhsStart }
        }
        if tier(lhs.provider) != tier(rhs.provider) { return tier(lhs.provider) < tier(rhs.provider) }
        if lhs.sourceRank != rhs.sourceRank { return lhs.sourceRank < rhs.sourceRank }
        if lhs.provider.rawValue != rhs.provider.rawValue { return lhs.provider.rawValue < rhs.provider.rawValue }
        return callKey(lhs) < callKey(rhs)
    }

    /// When a Discord call, or a call Pipit does not recognise, counts as
    /// picked up, for `ranksBelow`. Discord's is its first sighting; an
    /// unrecognised call's is its own only when it started clearly after
    /// Discord's, and otherwise before any Discord call.
    private static func pickedUp(
        _ evidence: ProviderEvidence, discordStart: Double?, sightings: [String: (first: Double, last: Double)]
    ) -> Double {
        guard let discordStart else { return 0 }
        if evidence.provider == .discord { return discordStart }
        let first = sightings[callKey(evidence)]?.first ?? 0
        return first > discordStart + simultaneousSeconds ? first : -Double.greatestFiniteMagnitude
    }

    /// Calls first seen this close together started together. The generic
    /// detector can take this long to confirm an app holding the microphone,
    /// and a noise filter opens the real microphone as the browser opens its
    /// virtual one, a poll or two after the add-on reports Discord.
    static let simultaneousSeconds: Double = 25

    /// Which of two calls of equal confidence to record, before the source
    /// decides. People stay connected to a Discord voice channel for hours, so
    /// a meeting that starts in a recognised app while one is open is the one
    /// to record. Between Discord and a call Pipit does not recognise, the one
    /// picked up last wins first (see `ranksBelow`); this order settles a tie.
    static func tier(_ provider: MeetingProvider) -> Int {
        switch provider {
        case .unknown: 0
        case .discord: 1
        default: 2
        }
    }

    /// One call's identity across polls: its app, and its browser where a
    /// browser reported it.
    static func callKey(_ evidence: ProviderEvidence) -> String {
        "\(evidence.provider.rawValue)|\(evidence.applicationBundleID ?? "")|\(evidence.browser?.rawValue ?? "")"
    }

    /// How long a call can go unseen and keep its first sighting: longer than
    /// a detector's end grace, so a flapping poll does not make an old call new.
    static let sightingMemorySeconds: Double = 60

    private mutating func noteSightings(of evidence: [ProviderEvidence], now: Double) {
        for item in evidence where item.confidence > .none {
            let key = Self.callKey(item)
            sightings[key] = (first: sightings[key]?.first ?? now, last: now)
        }
        sightings = sightings.filter { now - $0.value.last <= Self.sightingMemorySeconds }
    }

    private mutating func absorbEvidence(_ best: ProviderEvidence) -> [SessionAction] {
        var actions: [SessionAction] = []
        let previous = evidence
        evidence = best
        if best.title != nil, best.title != snapshot.title { snapshot.title = best.title }
        if let meetingID = best.meetingID { snapshot.providerMeetingID = meetingID }
        if let joinID = best.joinID { snapshot.joinID = joinID }
        if previous != best { actions.append(.updateEvidence(best)) }
        if let count = best.otherAudibleTabs, count > 0, !announcedOtherTabs, snapshot.state == .recording {
            announcedOtherTabs = true
            actions.append(.notify(.otherBrowserTabAudible))
        }
        return actions
    }

    private mutating func confirm(
        _ best: ProviderEvidence, now: Double, wallClock: Date
    ) -> [SessionAction] {
        guard snapshot.state == .candidate else { return [] }
        let policy = policies.policy(for: best.provider)
        let source = Self.source(for: best.provider)
        snapshot.state = .recording
        snapshot.source = source
        snapshot.provider = best.provider
        snapshot.startedAt = wallClock
        snapshot.runCount = 1
        snapshot.isProvisional = policy.autoStart == .ask
        lastConfirmedAt = now
        candidateSince = nil

        var titles = TitleCandidates(
            timestampFallback: MeetingRepository.timestampTitle(startedAt: wallClock, source: source)
        )
        titles.applyProvider(title: best.title, origin: best.titleOrigin)
        if best.title == nil, let meetingID = best.meetingID {
            titles.meetingCode = "\(best.provider.displayName) \(meetingID)"
        }

        var actions: [SessionAction] = [
            .commitRecording(
                CommitRequest(
                    source: source, provider: best.provider, titles: titles,
                    providerMeetingID: best.meetingID, url: best.url, browser: best.browser,
                    applicationBundleID: best.applicationBundleID,
                    isProvisional: snapshot.isProvisional, startedAt: wallClock
                ))
        ]
        // The candidate may have been armed for a different application: a generic
        // call that turns into a Meet tab arms on the unknown app and confirms on
        // Firefox. Retargeting keeps the ring, which arming again would discard.
        let providerScope = RemoteTargetScope.bundlePrefixes(best.audioBundlePrefixes)
        if !providerScope.isEmpty, providerScope != armedScope {
            armedScope = providerScope
            actions.insert(.retargetCapture(scope: providerScope), at: 0)
        }
        if snapshot.isProvisional, let bundle = best.applicationBundleID {
            askedAbout = (provider: best.provider, application: bundle)
            actions.append(.askToKeepProvisional(bundleIdentifier: bundle, title: best.title))
        } else {
            // A provisional name, such as the conversation open in Slack's main
            // window before the huddle's own window reports, is not announced.
            let announced =
                best.titleOrigin == .provisional && titles.providerIsProvisional == true
                ? nil : titles.resolved
            actions.append(.notify(.startedRecording(provider: best.provider, title: announced)))
        }
        return actions
    }

    /// Starts the next run of the meeting the reconnect window was holding.
    private mutating func resumeRun(now: Double) -> [SessionAction] {
        snapshot.state = .recording
        snapshot.runCount += 1
        reconnectingSince = nil
        lastConfirmedAt = now
        return [.beginRun(reason: "reconnected")]
    }

    /// Whether an unnamed call is the current named meeting going on in the
    /// application already being recorded.
    ///
    /// A browser meeting is named from the page, and the page can stop saying
    /// so while the call continues, for example when the person switches away
    /// from a Zoom tab in Safari. The generic detector still sees the browser's
    /// audio process holding the microphone and reports an unnamed call.
    /// Reading that as a different meeting ended the recording and started a
    /// second one with nothing linking them. The unnamed call carries nothing
    /// of its own to absorb, so the meeting keeps its provider and title.
    private func continuesInSameApplication(_ candidate: ProviderEvidence) -> Bool {
        guard candidate.provider == .unknown, snapshot.provider != .unknown,
            candidate.confidence >= .candidate,
            let application = candidate.applicationBundleID,
            case .bundlePrefixes(let prefixes) = armedScope
        else { return false }
        return prefixes.contains { application.hasPrefix($0) }
    }

    private func matchesCurrentMeeting(_ candidate: ProviderEvidence) -> Bool {
        guard candidate.provider == snapshot.provider else { return false }
        // A desktop app's detector numbers its joins: a different number is a
        // meeting joined after the last one ended, however soon.
        if let current = snapshot.joinID, let incoming = candidate.joinID, current != incoming { return false }
        guard let existing = snapshot.providerMeetingID, let incoming = candidate.meetingID else {
            // No identifier either side: same provider inside the reconnect window
            // is treated as the same meeting, which is what a browser restart looks
            // like natively.
            return true
        }
        return existing == incoming
    }

    private mutating func finishCandidate(reason: String) -> [SessionAction] {
        reset()
        return [.discardCapture(reason: reason)]
    }

    private mutating func finishRecording(reason: String, discard: Bool = false) -> [SessionAction] {
        let title = snapshot.title
        reset()
        if discard { return [.discardCapture(reason: reason)] }
        return [.finishRecording(reason: reason), .notify(.finishedRecording(title: title))]
    }

    private mutating func reset() {
        snapshot = Snapshot()
        candidateSince = nil
        candidateEvidenceLostAt = nil
        lastConfirmedAt = nil
        missingBesideOtherCallSince = nil
        reconnectingSince = nil
        evidence = nil
        announcedOtherTabs = false
        armedScope = .bundlePrefixes([])
        askedAbout = nil
    }

    public static func source(for provider: MeetingProvider) -> MeetingSource {
        provider.app?.source ?? .genericCall
    }
}
