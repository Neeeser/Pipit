import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import PipitCore
import Synchronization

/// The CoreAudio process-tap half of remote meeting capture.
///
/// One tap per meeting, covering every audio process whose bundle identifier
/// starts with one of the provider's prefixes. Prefix matching is required, not a
/// convenience: Slack Huddle audio lives in `com.tinyspeck.slackmacgap.helper`
/// and tapping the main Slack bundle yields zero frames.
///
/// No virtual audio driver is involved, and no global tap: the global forms return
/// silence with an exclusion list and deadlock without one.
public final class RemoteAudioSource: ProcessTapController, Sendable {
    private struct State {
        var tapID: AudioObjectID = 0
        var aggregateID: AudioObjectID = 0
        var ioProcID: AudioDeviceIOProcID?
        var format: AVAudioFormat?
        var tapUUID = UUID()
        var formatListener: AudioObjectPropertyListenerBlock?
        var rateListener: AudioObjectPropertyListenerBlock?
        /// Binds in a row whose IOProc never ran. Picks the next bind's clock:
        /// a tap-only aggregate that never ticks is retried clocked by the
        /// default output, and the other way round.
        var bindsWithoutCallback = 0
        /// Host time the current bind started, so a bind torn down before it
        /// could have ticked does not count as one that never did.
        var boundAt: Double = 0
        /// Cleared before the bind is stopped. A stop that outlasts its
        /// timeout leaves the IOProc running, and without this it would keep
        /// writing beside the next bind.
        var live: LiveFlag?
    }

    private let state = LockedBox(State())
    private let teardownQueue = DispatchQueue(label: "com.pipit.calltap.teardown")
    /// What the current bind's first IOProc callback delivered. Written once by
    /// the callback and cleared by `teardown`, so it always describes the bind
    /// that is running now.
    private let firstCallbackBox = LockedBox<TapCallbackReading?>(nil)
    private let sink: AudioBufferSink
    /// Called when the tap's own format changes underneath us, which callback
    /// arrival cannot detect: buffers keep coming, labelled with the old format.
    private let onFormatChanged: @Sendable () -> Void
    /// On macOS 26 the tap description can carry bundle identifiers so CoreAudio
    /// restores the tap when a provider process restarts. The poll-driven rebind
    /// stays active either way; it recovered a Firefox restart in 16 ms.
    private let usesBundleRestore: Bool

    public init(
        sink: @escaping AudioBufferSink,
        onFormatChanged: @escaping @Sendable () -> Void = {},
        usesBundleRestore: Bool = true
    ) {
        self.sink = sink
        self.onFormatChanged = onFormatChanged
        self.usesBundleRestore = usesBundleRestore
    }

    deinit { teardown() }

    public func resolveTargets(scope: RemoteTargetScope) -> [RemoteAudioTarget] {
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        return CoreAudioSystem.processes()
            .map(\.remoteTarget)
            .filter { scope.selects($0, ownProcessID: ownProcessID) }
    }

    public func teardown() {
        state.withLock { $0.live }?.end()
        let delivered = firstCallbackBox.withLock { $0 != nil }
        let removed = state.withLock { state -> Removed in
            let values = Removed(
                aggregateID: state.aggregateID, tapID: state.tapID, ioProcID: state.ioProcID,
                formatListener: state.formatListener, rateListener: state.rateListener
            )
            if state.aggregateID != 0 {
                if delivered {
                    state.bindsWithoutCallback = 0
                } else if HostTime.now - state.boundAt >= Self.minimumBindSecondsToJudge {
                    state.bindsWithoutCallback += 1
                }
            }
            state.aggregateID = 0
            state.tapID = 0
            state.ioProcID = nil
            state.format = nil
            state.formatListener = nil
            state.rateListener = nil
            state.live = nil
            return values
        }
        let (aggregateID, tapID, ioProcID) = (removed.aggregateID, removed.tapID, removed.ioProcID)
        if let formatListener = removed.formatListener, tapID != 0 {
            var address = CoreAudioSystem.address(kAudioTapPropertyFormat)
            AudioObjectRemovePropertyListenerBlock(tapID, &address, nil, formatListener)
        }
        if let rateListener = removed.rateListener, aggregateID != 0 {
            var address = CoreAudioSystem.address(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(aggregateID, &address, nil, rateListener)
        }
        // Stopping an aggregate whose device has just vanished can block
        // indefinitely, and recovery for both tracks runs on the caller's
        // queue. Bounded, so a hung stop cannot freeze it.
        let ioProc = LockedBox(ioProcID)
        BoundedWork.run(on: teardownQueue, timeout: 2, label: "call audio stop") {
            if let ioProcID = ioProc.withLock({ $0 }), aggregateID != 0 {
                AudioDeviceStop(aggregateID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            }
            if aggregateID != 0 { AudioHardwareDestroyAggregateDevice(aggregateID) }
            if tapID != 0 { AudioHardwareDestroyProcessTap(tapID) }
        }
        // After the IOProc is gone, so a callback already running cannot write
        // this bind's reading back over the cleared box.
        firstCallbackBox.withLock { $0 = nil }
    }

    private struct Removed {
        let aggregateID: AudioObjectID
        let tapID: AudioObjectID
        let ioProcID: AudioDeviceIOProcID?
        let formatListener: AudioObjectPropertyListenerBlock?
        let rateListener: AudioObjectPropertyListenerBlock?
    }

    public func firstCallback() -> TapCallbackReading? {
        firstCallbackBox.withLock { $0 }
    }

    public func bind(to targets: [RemoteAudioTarget]) throws -> RemoteTapBinding {
        teardown()
        guard !targets.isEmpty else {
            throw CaptureError.noMatchingAudioProcess(prefixes: [])
        }

        let uuid = UUID()
        let description = CATapDescription(
            stereoMixdownOfProcesses: targets.map(\.audioObjectID)
        )
        description.name = "Pipit"
        description.uuid = uuid
        description.muteBehavior = .unmuted
        description.isPrivate = true
        description.isExclusive = false
        if usesBundleRestore { applyBundleRestore(to: description, targets: targets) }

        var tapID: AudioObjectID = 0
        let tapStatus = AudioHardwareCreateProcessTap(description, &tapID)
        guard tapStatus == noErr, tapID != 0 else {
            throw CaptureError.processTapCreationFailed(status: tapStatus)
        }

        var streamDescription = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = CoreAudioSystem.address(kAudioTapPropertyFormat)
        guard AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &size, &streamDescription) == noErr
        else {
            AudioHardwareDestroyProcessTap(tapID)
            throw CaptureError.tapFormatUnavailable
        }
        let clock = Self.clock(afterBindsWithoutCallback: state.withLock { $0.bindsWithoutCallback })
        let aggregateDescription = Self.aggregateDescription(
            tapUUID: uuid, clock: clock,
            outputUID: clock == .defaultOutput ? CoreAudioSystem.defaultOutputDeviceUID() : nil
        )
        var aggregateID: AudioObjectID = 0
        let aggregateStatus = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary, &aggregateID
        )
        guard aggregateStatus == noErr, aggregateID != 0 else {
            AudioHardwareDestroyProcessTap(tapID)
            throw CaptureError.aggregateDeviceCreationFailed(status: aggregateStatus)
        }

        // Buffers arrive at the aggregate's rate, which is the rate of whatever
        // clocks it. The tap's reported format is not that rate: with the
        // default output as clock it stayed at 48 kHz while a Bluetooth headset
        // ran the aggregate at 16 kHz, and the call was saved three times too
        // fast.
        let labelRate = Self.labelRate(
            aggregateNominalRate: CoreAudioSystem.deviceSampleRate(aggregateID),
            tapFormatRate: streamDescription.mSampleRate
        )
        guard
            let format = CaptureFormat.make(
                sampleRate: labelRate, channelCount: Int(streamDescription.mChannelsPerFrame)
            )
        else {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw CaptureError.tapFormatUnavailable
        }

        // The tap's buffer is read from the final index, inferred from one Mac
        // delivering [8ch, 2ch] for a stereo tap and not from anything Apple
        // documents. `makeBuffer` matches on channel count when the index does
        // not hold, and logs that it did.
        let streamCount = CoreAudioSystem.inputStreamCount(of: aggregateID)
        let tapStreamIndex: Int? = if let streamCount, streamCount >= 1 { streamCount - 1 } else { nil }
        Log.capture.info(
            "aggregate input streams: count=\(streamCount ?? -1, privacy: .public) tapIndex=\(tapStreamIndex ?? -1, privacy: .public)"
        )

        let sink = self.sink
        var ioProcID: AudioDeviceIOProcID?
        let readingBox = firstCallbackBox
        let live = LiveFlag()
        let fellBack = LockedBox(false)
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) {
            _, inputData, inputTime, _, _ in
            let selection = makeBuffer(
                from: inputData, format: format, tapStreamIndex: tapStreamIndex
            )
            // The shape of the first buffer list and whether the index held,
            // once per bind. An aggregate device does not have to match the
            // tap's format, and the difference decides how many frames each
            // callback really carries. The poll reads this back and writes it
            // into the manifest, because a log line is gone by the time anyone
            // opens the meeting folder to ask why a track is silent.
            let reading = readingBox.withLock { stored -> TapCallbackReading? in
                guard stored == nil else { return nil }
                let list = UnsafeMutableAudioBufferListPointer(
                    UnsafeMutablePointer(mutating: inputData)
                )
                let fresh = TapCallbackReading(
                    streams: list.map {
                        .init(
                            channelCount: Int($0.mNumberChannels), byteCount: Int($0.mDataByteSize)
                        )
                    },
                    usedFallback: selection.usedFallback
                )
                stored = fresh
                return fresh
            }
            if let reading {
                let shape = reading.streams.map { "\($0.channelCount)ch/\($0.byteCount)B" }
                    .joined(separator: " ")
                Log.capture.info(
                    "tap buffers: count=\(reading.streams.count, privacy: .public) [\(shape, privacy: .public)] format=\(format.sampleRate, privacy: .public)Hz x\(format.channelCount, privacy: .public)"
                )
            }
            if selection.usedFallback {
                let shouldWarn = fellBack.withLock { warned -> Bool in
                    if warned { return false }
                    warned = true
                    return true
                }
                if shouldWarn {
                    Log.capture.info(
                        "tap stream index \(tapStreamIndex ?? -1, privacy: .public) unusable, matching on channel count instead"
                    )
                }
            }
            guard live.isLive, let buffer = selection.buffer else { return }
            sink(
                AudioBufferPacket(
                    buffer: buffer, hostTime: HostTime.seconds(inputTime.pointee.mHostTime)
                ))
        }
        guard ioStatus == noErr, let ioProcID else {
            // The call can fail after writing an ID; destroying it first avoids
            // leaking the block and everything it captured.
            if let orphan = ioProcID { AudioDeviceDestroyIOProcID(aggregateID, orphan) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw CaptureError.ioProcCreationFailed(status: ioStatus)
        }

        let startStatus = AudioDeviceStart(aggregateID, ioProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            AudioHardwareDestroyAggregateDevice(aggregateID)
            AudioHardwareDestroyProcessTap(tapID)
            throw CaptureError.ioProcCreationFailed(status: startStatus)
        }

        // A source whose rate changes keeps delivering buffers that would be
        // written under the old label, at the wrong rate, with nothing in the
        // health model able to notice. The aggregate's nominal rate is the one
        // that moves (measured: it fired at every headset profile switch while
        // the tap's format listener never did); the tap's format is watched too
        // for a channel-count change.
        let notifyFormatChanged = onFormatChanged
        let listener: AudioObjectPropertyListenerBlock = { _, _ in notifyFormatChanged() }
        var formatAddressForListener = CoreAudioSystem.address(kAudioTapPropertyFormat)
        AudioObjectAddPropertyListenerBlock(tapID, &formatAddressForListener, nil, listener)
        let rateListener: AudioObjectPropertyListenerBlock = { _, _ in notifyFormatChanged() }
        var rateAddress = CoreAudioSystem.address(kAudioDevicePropertyNominalSampleRate)
        AudioObjectAddPropertyListenerBlock(aggregateID, &rateAddress, nil, rateListener)

        state.withLock { state in
            state.tapID = tapID
            state.aggregateID = aggregateID
            state.ioProcID = ioProcID
            state.format = format
            state.tapUUID = uuid
            state.formatListener = listener
            state.rateListener = rateListener
            state.boundAt = HostTime.now
            state.live = live
        }

        return RemoteTapBinding(
            format: AudioFormatDescriptor(
                sampleRate: format.sampleRate, channelCount: Int(format.channelCount)
            ),
            clock: clock,
            streamCount: streamCount,
            tapStreamIndex: tapStreamIndex
        )
    }

    public var activeFormat: AVAudioFormat? { state.withLock { $0.format } }

    /// A bind shorter than this says nothing about whether its layout ticks.
    static let minimumBindSecondsToJudge = 1.0

    /// Tap-only first; after a bind whose IOProc never ran, alternate, so a
    /// machine where one layout does not tick still records through the other.
    static func clock(afterBindsWithoutCallback count: Int) -> TapClock {
        count % 2 == 0 ? .tapOnly : .defaultOutput
    }

    /// The rate buffers are written under: the aggregate's own nominal rate,
    /// which is the rate its IOProc runs at. The tap's format is used only when
    /// the aggregate does not report one.
    static func labelRate(aggregateNominalRate: Double, tapFormatRate: Double) -> Double {
        aggregateNominalRate > 0 ? aggregateNominalRate : tapFormatRate
    }

    /// The private aggregate a tap is read through. Auto-start is off because
    /// the IOProc is started explicitly, and with it on a tap whose process
    /// already renders, or a headset switching profile as it starts, was
    /// reported to leave the aggregate never running. The device's rate is never
    /// set: Pipit writes no audio device property.
    static func aggregateDescription(tapUUID: UUID, clock: TapClock, outputUID: String?) -> [String: Any] {
        var description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Pipit Capture",
            kAudioAggregateDeviceUIDKey: "\(CoreAudioSystem.ownAggregateUIDPrefix)\(tapUUID.uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[String: Any]](),
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]
        if clock == .defaultOutput, let outputUID {
            description[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            description[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID]]
        }
        return description
    }

    /// `bundleIDs` and `processRestoreEnabled` exist only on macOS 26 and later.
    /// They are set through key-value coding so the code still compiles against an
    /// older SDK, and skipped entirely when the properties are absent.
    private func applyBundleRestore(to description: CATapDescription, targets: [RemoteAudioTarget]) {
        guard #available(macOS 26.0, *) else { return }
        let bundleIDs = Array(Set(targets.map(\.bundleIdentifier))).filter { !$0.isEmpty }
        guard !bundleIDs.isEmpty else { return }
        guard description.responds(to: Selector(("setBundleIDs:"))) else { return }
        description.setValue(bundleIDs, forKey: "bundleIDs")
        if description.responds(to: Selector(("setProcessRestoreEnabled:"))) {
            description.setValue(true, forKey: "processRestoreEnabled")
        }
    }
}

/// Whether one bind's IOProc may still deliver. Read on the audio thread, so
/// it is an atomic rather than a lock.
final class LiveFlag: Sendable {
    private let value = Atomic<Bool>(true)
    var isLive: Bool { value.load(ordering: .acquiring) }
    func end() { value.store(false, ordering: .releasing) }
}
