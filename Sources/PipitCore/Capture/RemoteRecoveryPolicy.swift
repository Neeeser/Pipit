import Foundation

/// One CoreAudio process object that matches a provider's bundle prefixes.
///
/// Slack Huddle audio lives in `com.tinyspeck.slackmacgap.helper`, not in the main
/// Slack bundle, so targets are always resolved by prefix over the live process
/// list rather than pinned to a bundle identifier or a PID.
public struct RemoteAudioTarget: Sendable, Equatable, Hashable {
    public let audioObjectID: UInt32
    public let processID: Int32
    public let bundleIdentifier: String
    public let isRunningOutput: Bool

    public init(audioObjectID: UInt32, processID: Int32, bundleIdentifier: String, isRunningOutput: Bool) {
        self.audioObjectID = audioObjectID
        self.processID = processID
        self.bundleIdentifier = bundleIdentifier
        self.isRunningOutput = isRunningOutput
    }
}

/// Remote (process tap) health, which is a different problem from the microphone.
///
/// A tap on an idle application delivers zero callbacks indefinitely, and that is
/// correct behaviour. The decidable signal is the tapped process's own output
/// state, so a callback gap is only a fault while a target is producing output.
public struct RemoteRecoveryPolicy: Sendable {
    public enum Decision: Sendable, Equatable {
        case none
        case bind(RebuildReason)
    }

    public private(set) var thresholds: CaptureThresholds
    public private(set) var health: CaptureHealthState = .idle
    public private(set) var boundProcessIDs: [Int32] = []
    public private(set) var bindCount = 0
    public private(set) var isRunning = false

    private var lastBufferAt: Double?
    private var producingSince: Double?
    /// When the run of exactly-zero buffers began. A rebind that changes
    /// nothing leaves it running, so the episode is measured end to end. It
    /// only means anything while a target reports output, and `clearSilenceRun`
    /// says what ends it.
    private var silentSince: Double?
    /// When the tap was last rebound because of that run, or nil before the
    /// first such rebind.
    private var lastSilenceRebindAt: Double?
    /// Set by `evaluate` when it calls the tap degraded for that run. The
    /// health state and the warning read this one flag, so a poll can never
    /// warn the user about a run it has not yet called degraded.
    private var silenceDeclared = false
    /// Seconds of the current run the microphone counted as talking. Cleared
    /// with the run, so talking before it began or in an earlier run never
    /// shortens the wait.
    private var talkingSecondsInRun = 0.0
    /// The microphone window being filled: its sum of squares weighted by
    /// duration, and its length so far.
    private var micWindowSquares = 0.0
    private var micWindowSeconds = 0.0
    /// The window the talking level is judged over. It matches the window of
    /// the stored microphone levels the thresholds were calibrated on; a
    /// single 85 ms buffer counts a key press far more than a quarter second.
    static let micWindowSeconds = 0.25

    public init(thresholds: CaptureThresholds = .validated) {
        self.thresholds = thresholds
    }

    public mutating func start() {
        isRunning = true
        health = .recovering
    }

    public mutating func stop() {
        isRunning = false
        health = .idle
        boundProcessIDs = []
        lastBufferAt = nil
        producingSince = nil
        clearSilenceRun()
        clearMicWindow()
    }

    /// Ends the run of zero buffers and everything decided from it.
    ///
    /// The run is evidence only against a target that says it is playing. The
    /// aggregate device is clocked by its output sub-device, so it hands over
    /// digital zero at full rate through every quiet stretch, and a run carried
    /// out of one of those into the moment output starts rebinds on the first
    /// poll of the call. A run carried past the process it was measured against
    /// does the same to that process's replacement.
    private mutating func clearSilenceRun() {
        silentSince = nil
        lastSilenceRebindAt = nil
        silenceDeclared = false
        talkingSecondsInRun = 0
    }

    /// Called once a tap has been created for `targets`.
    public mutating func noteBound(to targets: [RemoteAudioTarget], at now: Double) {
        isRunning = true
        bindCount += 1
        let processIDs = targets.map(\.processID).sorted()
        // Rebinding the same processes is the attempt to fix the silence run
        // that is already under way, so it must not re-arm the wait for a
        // second one. A different set of processes is a different source, and
        // its silence is judged from its own bind.
        if processIDs != boundProcessIDs { clearSilenceRun() }
        boundProcessIDs = processIDs
        lastBufferAt = nil
        // Restart the producing clock so the fault threshold is measured from this
        // bind, not from before it. Without this a target that keeps producing
        // while the tap stays silent rebinds on every poll.
        producingSince = nil
        health = targets.isEmpty ? .degraded : .recovering
    }

    public mutating func noteBindFailed() {
        health = .failed
    }

    /// `peak` is the largest sample magnitude in the buffer, or nil when the
    /// caller could not measure it. A buffer nobody read says nothing about
    /// whether the tap carries audio, so it leaves the silence run alone.
    public mutating func noteBufferArrived(at now: Double, peak: Float?) {
        lastBufferAt = now
        health = .healthy
        guard let peak else { return }
        if peak > 0 {
            clearSilenceRun()
        } else if silentSince == nil {
            silentSince = now
            // A partly filled microphone window holds audio from before the
            // run, which must not count toward it.
            clearMicWindow()
        }
    }

    /// Records `seconds` of microphone audio whose mean square is `meanSquare`.
    ///
    /// Audio is gathered into quarter-second windows. A window louder than
    /// `talkingLevelDBFS` that closes while a silence run is open adds its
    /// length to the talking counted against that run.
    public mutating func noteMicrophoneAudio(seconds: Double, meanSquare: Float) {
        guard seconds > 0 else { return }
        micWindowSquares += Double(meanSquare) * seconds
        micWindowSeconds += seconds
        guard micWindowSeconds >= Self.micWindowSeconds else { return }
        let rms = (micWindowSquares / micWindowSeconds).squareRoot()
        // Rounded to whole decibels, as the stored levels the threshold was
        // calibrated on are.
        let level = rms > 0 ? (20 * log10(rms)).rounded() : -.infinity
        if silentSince != nil, level > thresholds.talkingLevelDBFS {
            talkingSecondsInRun += micWindowSeconds
        }
        clearMicWindow()
    }

    private mutating func clearMicWindow() {
        micWindowSquares = 0
        micWindowSeconds = 0
    }

    /// Starts the silence run over, for the moment writing begins or pauses.
    ///
    /// A candidate arms the tap minutes before anything commits, and a
    /// browser reports output for as long as any page holds an audio stream
    /// open, so zeros counted through that wait say nothing about the meeting
    /// that then starts. The same run carried into a pause would judge a
    /// reconnect window nobody is recording.
    public mutating func resetSilenceRun() {
        clearSilenceRun()
    }

    /// Seconds of unbroken silence, once `evaluate` has called the tap
    /// degraded for it. Nil until then, which is the state the warning reports.
    public func unrecoveredSilence(at now: Double) -> Double? {
        guard silenceDeclared, let silentSince else { return nil }
        return now - silentSince
    }

    public func gap(at now: Double) -> Double? {
        guard let lastBufferAt else { return nil }
        return now - lastBufferAt
    }

    public mutating func evaluate(targets: [RemoteAudioTarget], at now: Double) -> Decision {
        guard isRunning else { return .none }
        let liveProcessIDs = targets.map(\.processID).sorted()
        let anyProducing = targets.contains { $0.isRunningOutput }

        if boundProcessIDs.isEmpty {
            guard !targets.isEmpty else {
                health = .degraded
                return .none
            }
            return .bind(.targetAppeared)
        }

        if liveProcessIDs.isEmpty {
            // The tapped application exited. This is source absence, not tap
            // failure, and polling continues so a relaunch rebinds immediately.
            health = .degraded
            producingSince = nil
            clearSilenceRun()
            return .none
        }

        if liveProcessIDs != boundProcessIDs {
            return .bind(.targetChanged)
        }

        guard anyProducing else {
            health = .idleButBound
            producingSince = nil
            clearSilenceRun()
            return .none
        }

        if producingSince == nil { producingSince = now }
        let producingFor = now - (producingSince ?? now)

        guard let gap = gap(at: now) else {
            if producingFor > thresholds.remoteCallbackTimeout {
                return .bind(.producingWithoutCallbacks(gapSeconds: nil))
            }
            health = .recovering
            return .none
        }

        if gap > thresholds.remoteCallbackTimeout, producingFor > thresholds.remoteCallbackTimeout {
            health = .failed
            return .bind(.producingWithoutCallbacks(gapSeconds: gap))
        }
        if gap > thresholds.remoteCallbackTimeout {
            // Producing only recently; not yet a fault.
            health = .recovering
            return .none
        }

        // Buffers are arriving and every one of them is digital zero while the
        // target says it is playing. The tap may be reading the wrong stream
        // of the aggregate, or it may have stopped carrying audio when the
        // application reconfigured its own, which a new tap recovers. So it is
        // rebound soon after the run starts and again at an interval for as
        // long as the run lasts. Silence that outlives the rebinds is a
        // recording losing its far side, and the user is the only one who can
        // do anything about it. It is called that sooner while the person is
        // talking to people the tap cannot hear, and only after a long wait
        // while they are quiet, which is how waiting for a call to start looks.
        if let silentSince, now - silentSince >= thresholds.remoteSilenceRebindAfter {
            let dueAt = lastSilenceRebindAt.map { $0 + thresholds.remoteSilenceRebindInterval }
            if dueAt.map({ now >= $0 }) ?? true {
                lastSilenceRebindAt = now
                return .bind(.silentWhileProducing)
            }
            let run = now - silentSince
            let talking = talkingSecondsInRun >= thresholds.talkingSecondsBeforeSilenceWarning
            if run >= thresholds.remoteSilenceTimeoutWhileQuiet
                || (talking && run >= thresholds.remoteSilenceTimeout)
            {
                silenceDeclared = true
                health = .degraded
                return .none
            }
        }
        health = .healthy
        return .none
    }
}
