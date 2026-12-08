import Foundation

/// Health of one capture source.
///
/// `idleButBound` exists because a process tap delivers no callbacks at all while
/// the tapped application is silent. That is the normal state for a remote source
/// and must never be reported as a fault.
public enum CaptureHealthState: String, Codable, Sendable, CaseIterable {
    case idle
    case healthy
    case recovering
    case idleButBound = "idle_but_bound"
    case degraded
    case failed

    /// True when audio that should be arriving is not arriving.
    public var isLosingAudio: Bool {
        switch self {
        case .degraded, .failed: true
        case .idle, .healthy, .recovering, .idleButBound: false
        }
    }

    /// True when the source is doing what it is supposed to be doing.
    public var isNominal: Bool {
        switch self {
        case .healthy, .idleButBound: true
        case .idle, .recovering, .degraded, .failed: false
        }
    }
}

/// Why capture was rebuilt. Carried into the manifest so a recording's recovery
/// history is reconstructable after the fact.
public enum RebuildReason: Sendable, Equatable {
    case sessionStart
    case configurationChange(coalesced: Int)
    case watchdog(gapSeconds: Double)
    case noFirstBuffer(elapsedSeconds: Double)
    case wake
    case manual
    case targetChanged
    case targetAppeared
    case producingWithoutCallbacks(gapSeconds: Double?)
    case silentWhileProducing

    public var label: String {
        switch self {
        case .sessionStart: "session_start"
        case .configurationChange(let coalesced): "config_change(coalesced:\(coalesced))"
        case .watchdog(let gap): String(format: "watchdog(gap:%.2fs)", gap)
        case .noFirstBuffer(let elapsed): String(format: "no_first_buffer(%.2fs)", elapsed)
        case .wake: "wake"
        case .manual: "manual"
        case .targetChanged: "target_changed"
        case .targetAppeared: "target_appeared"
        case .producingWithoutCallbacks(let gap):
            gap.map { String(format: "producing_without_callbacks(gap:%.2fs)", $0) }
                ?? "producing_without_callbacks(no_callbacks_yet)"
        case .silentWhileProducing: "silent_while_producing"
        }
    }
}

/// Thresholds validated by the capture stress test. Changing any of them changes
/// measured behaviour, so they are one struct with the measurements recorded here.
public struct CaptureThresholds: Sendable, Equatable {
    /// Quiet period a burst of `AVAudioEngineConfigurationChange` notifications must
    /// settle for before the device is re-read. Bluetooth negotiation emitted six
    /// topology events in under two seconds, one of them reporting 0ch/0Hz.
    public var configurationDebounce: Double
    /// Watchdog suppression after a rebuild starts. A rebuild takes 200–900 ms and
    /// produces no frames by definition; without this the watchdog and the config
    /// observer drive each other into a rebuild storm (8 rebuilds in 5.8 s measured).
    public var rebuildGrace: Double
    /// Microphone frame-arrival watchdog. Catches `isRunning == true` with dead
    /// callbacks, which is otherwise undetectable.
    public var micCallbackTimeout: Double
    /// Remote tap fault threshold, applied only while a target is producing output.
    public var remoteCallbackTimeout: Double
    /// How long every buffer may be exactly zero while a target reports output
    /// before the tap is first rebound in a run of silence.
    ///
    /// While the tap is dead the echo canceller has no reference, so the far
    /// side's voices reach the cleaned microphone and are transcribed as the
    /// local user; one recorded call lost 18 and 16 seconds that way at the
    /// earlier twenty-second wait. A rebind on a working tap during a quiet
    /// stretch costs only the half second of a rebuild, measured in the events
    /// log, in a stretch that is already silent. Across 68 hours of recorded
    /// calls on this machine, runs of exact zero three seconds or longer came
    /// about five times an hour, so a working call pays a few such rebinds an
    /// hour, against seconds of misattributed speech each time a tap dies.
    public var remoteSilenceRebindAfter: Double
    /// How long a run of exact zero continues after a rebind before the tap is
    /// rebound again.
    ///
    /// A tap can stop carrying audio without anything about the tapped
    /// process changing. A Google Meet call in Chrome is detected in its
    /// waiting room, where Chrome plays digital zero, so the first rebind is
    /// spent there; admission then reconfigures Chrome's audio, and the tap
    /// made before it read exact zero for the rest of the call while a new tap
    /// on the same process read -20 dBFS. Rebinding again bounds that loss to
    /// this interval. Chosen rather than measured: each rebind in a stretch
    /// that is really quiet costs a rebuild's half second of silence, and ten
    /// seconds keeps that to a few rebuilds a minute.
    public var remoteSilenceRebindInterval: Double
    /// How long a run of exact zero must last, with the rebind behind it,
    /// before the tap is called degraded and the user is warned, when the
    /// person has been talking through it (`talkingSecondsBeforeSilenceWarning`).
    ///
    /// Chosen rather than measured. Broken taps read zero for minutes, while a
    /// call where the application really does render digital zero while
    /// reporting output, such as one where everyone else is muted, can run
    /// zero for tens of seconds.
    public var remoteSilenceTimeout: Double
    /// How long a run of exact zero must last before the warning when the
    /// person has not been talking through it.
    ///
    /// A browser reports output for as long as a meeting tab holds an audio
    /// stream, and renders zero until someone speaks, so waiting alone at the
    /// start of a call reads the same as a dead tap. In an audit of 219
    /// recordings on one machine, 26 of 31 silence warnings were that wait or
    /// a quiet stretch, and the longest such run lasted 320 seconds; the five
    /// recordings that really lost the far side held runs of 6 to 40 minutes.
    /// Six minutes is a judgment over that one set of calls: it clears every
    /// false run seen and delays a real loss where the person stays quiet.
    public var remoteSilenceTimeoutWhileQuiet: Double
    /// Seconds of the run the microphone must have been louder than
    /// `talkingLevelDBFS` for the shorter `remoteSilenceTimeout` to apply.
    ///
    /// A lost far side shows up as the person talking to people the tap
    /// cannot hear. Waiting for others to join is quiet. Simulated on the
    /// same audit with the microphone levels each recording stored, any value
    /// from 10 to 20 seconds gave the same result: four of the five real
    /// losses warned within 90 seconds and one false run still did.
    public var talkingSecondsBeforeSilenceWarning: Double
    /// Microphone RMS, in dBFS over a quarter-second window, above which the
    /// person counts as talking. The audit's quiet rooms sat near -80 dBFS and
    /// the results were the same from -50 to -40. The audit read a mono mix;
    /// live, the loudest channel is read, which on a multi-channel microphone
    /// is as loud or louder, so talking counts slightly sooner.
    public var talkingLevelDBFS: Double
    /// Health poll interval.
    public var pollInterval: Double
    /// Settle delay after system wake before proactively rebuilding.
    public var wakeSettleDelay: Double
    /// Longest wait between attempts to rebuild a source that keeps failing. The
    /// wait doubles from one poll interval, so a device that is simply gone is
    /// retried a few times a minute instead of twice a second.
    public var rebuildBackoffCeiling: Double
    /// Rebuilds in a row with no buffer arriving before the next one waits for
    /// the backoff. A build that throws already waits; a build that succeeds
    /// and delivers nothing did not, and rebuilt on every poll after the grace
    /// window for as long as the device stayed silent. A real device switch
    /// recovers in one rebuild, and the case this was measured on took 119 in
    /// four minutes.
    public var silentRebuildsBeforeBackoff: Int
    /// Times a backoff may be cleared by something other than audio before it
    /// stops being cleared at all, until audio arrives.
    ///
    /// Two signals clear a wait without proving anything works: a
    /// configuration change, which says the hardware moved and the device may
    /// be back, and a device identity that differs from the one the wait
    /// belongs to. Both are worth trusting a few times and neither is worth
    /// trusting forever. A driver that emits a change on every failed open
    /// forgave its own failure on every attempt, and a system whose default
    /// input flaps between two devices read as a fresh swap on every poll;
    /// each rebuilt twice a second for as long as it lasted.
    ///
    /// Unmeasured, unlike the constants above. The shape it bounds is hardware
    /// misbehaving rather than anything a recording captured, and it is the
    /// same number as the silent bound for the same reason: a few attempts
    /// before the backoff takes over.
    public var waitClearsBeforeBackoff: Int

    public init(
        configurationDebounce: Double = 0.4,
        rebuildGrace: Double = 1.5,
        micCallbackTimeout: Double = 2.0,
        remoteCallbackTimeout: Double = 5.0,
        remoteSilenceRebindAfter: Double = 3,
        remoteSilenceRebindInterval: Double = 10,
        remoteSilenceTimeout: Double = 40,
        remoteSilenceTimeoutWhileQuiet: Double = 360,
        talkingSecondsBeforeSilenceWarning: Double = 15,
        talkingLevelDBFS: Double = -45,
        pollInterval: Double = 0.5,
        wakeSettleDelay: Double = 1.5,
        rebuildBackoffCeiling: Double = 30,
        silentRebuildsBeforeBackoff: Int = 3,
        waitClearsBeforeBackoff: Int = 3
    ) {
        self.configurationDebounce = configurationDebounce
        self.rebuildGrace = rebuildGrace
        self.micCallbackTimeout = micCallbackTimeout
        self.remoteCallbackTimeout = remoteCallbackTimeout
        self.remoteSilenceRebindAfter = remoteSilenceRebindAfter
        self.remoteSilenceRebindInterval = remoteSilenceRebindInterval
        self.remoteSilenceTimeout = remoteSilenceTimeout
        self.remoteSilenceTimeoutWhileQuiet = remoteSilenceTimeoutWhileQuiet
        self.talkingSecondsBeforeSilenceWarning = talkingSecondsBeforeSilenceWarning
        self.talkingLevelDBFS = talkingLevelDBFS
        self.pollInterval = pollInterval
        self.wakeSettleDelay = wakeSettleDelay
        self.rebuildBackoffCeiling = rebuildBackoffCeiling
        self.silentRebuildsBeforeBackoff = silentRebuildsBeforeBackoff
        self.waitClearsBeforeBackoff = waitClearsBeforeBackoff
    }

    public static let validated = CaptureThresholds()
}
