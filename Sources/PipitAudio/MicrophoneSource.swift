import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import PipitCore

/// Microphone capture from one chosen input device.
///
/// It owns nothing about recovery policy: it chooses, builds, tears down and
/// reports the device, and `MicrophoneRecoveryCoordinator` decides when. That
/// split is what lets the storm regression be tested without an audio device.
///
/// Capture goes through `AVCaptureSession` on the chosen device, converted to
/// a fixed sample rate in Float32 with the device's own channels. It used to
/// go through `AVAudioEngine`'s input node, which runs inside a per-process
/// aggregate clocked by the default output device. Measured on macOS 27.2: with
/// Bluetooth headphones playing at 44.1 kHz (or 16 kHz in their headset
/// profile) and the 48 kHz built-in microphone as input, the node reported the
/// output's rate, installing a tap at it threw, and the microphone recorded
/// nothing for whole meetings. A capture session opens exactly one device and
/// nothing on the output side, and its fixed output format keeps rate and
/// profile changes away from the writer.
public final class MicrophoneSource: MicrophoneEngineController, Sendable {
    /// The rate every buffer is delivered at, whatever the device runs at.
    public static let deliveredSampleRate: Double = 48_000
    /// How long a newly built device may deliver nothing but digital zero
    /// before it is set aside for this session. A closed lid disconnects the
    /// built-in microphone in hardware; some virtual inputs only ever deliver
    /// zeros. Quiet rooms do not: real microphones carry noise.
    static let zeroOnlySeconds: Double = 3

    private struct State {
        var session: AVCaptureSession?
        var receiver: SampleReceiver?
        var observers: [NSObjectProtocol] = []
        var currentUID: String?
        var currentReason: MicrophoneChoice.Reason?
        var excludedUIDs: Set<String> = []
        var isRecording = true
        /// The choice the coordinator was last told about. A device change is
        /// passed on only when it moves the choice: told on every poll, a build
        /// that keeps failing would be forgiven and retried every second.
        var lastAnnouncedUID: String?
        /// The meeting application's processes, found the way the call
        /// audio's are. Nil for a recording with no application.
        var meetingAppScope: RemoteTargetScope?
    }

    private let state = LockedBox(State())
    private let sink: AudioBufferSink
    private let onConfigurationChange: @Sendable () -> Void
    private let deviceWatch: DeviceWatch
    private let sessionQueue = DispatchQueue(label: "com.pipit.microphone.session")
    private let sampleQueue = DispatchQueue(label: "com.pipit.microphone.samples", qos: .userInteractive)

    public init(
        sink: @escaping AudioBufferSink,
        onConfigurationChange: @escaping @Sendable () -> Void
    ) {
        self.sink = sink
        self.onConfigurationChange = onConfigurationChange
        self.deviceWatch = DeviceWatch()
    }

    /// The meeting application whose microphone is preferred. The device it
    /// records from wins over every other rule, so the person's choice inside
    /// Zoom, Meet or Slack is what Pipit records, wherever macOS points.
    public func setMeetingAppScope(_ scope: RemoteTargetScope?) {
        let changed = state.withLock { state -> Bool in
            defer { state.meetingAppScope = scope }
            return state.meetingAppScope != scope
        }
        if changed { reevaluate() }
    }

    deinit {
        deviceWatch.stop()
        teardown()
    }

    public var isRunning: Bool {
        state.withLock { $0.session?.isRunning ?? false }
    }

    /// Whether a meeting is being recorded, as opposed to armed and waiting.
    /// While armed a headset nobody else has open is not opened at all.
    public func setRecording(_ recording: Bool) {
        let changed = state.withLock { state -> Bool in
            defer { state.isRecording = recording }
            return state.isRecording != recording
        }
        if changed { onConfigurationChange() }
    }

    /// Capture started: forget the devices set aside as silent in the last
    /// meeting and start watching for device changes. The watch runs only
    /// while capture does.
    public func captureDidStart() {
        state.withLock { state in
            state.excludedUIDs.removeAll()
            state.lastAnnouncedUID = nil
        }
        deviceWatch.start { [weak self] in self?.reevaluate() }
    }

    public func captureDidStop() {
        deviceWatch.stop()
    }

    // MARK: Choosing

    /// The choice as it stands now, read fresh from CoreAudio.
    public func currentChoice() -> (choice: MicrophoneChoice, devices: [CoreAudioSystem.InputDevice]) {
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        let snapshot = CoreAudioSystem.inputSnapshot(excludingProcess: ownProcessID)
        let devices = snapshot.devices
        let defaultUID = CoreAudioSystem.defaultInputDeviceUID()
        let input = state.withLock { state in
            MicrophoneChoiceInput(
                defaultUID: defaultUID,
                devices: devices.map(\.state),
                meetingAppUID: MeetingAppInput.resolve(
                    recorders: snapshot.recorders, scope: state.meetingAppScope, ownProcessID: ownProcessID,
                    inputUIDs: Set(devices.map(\.state.uid))
                ),
                currentUID: state.currentUID,
                currentReason: state.currentReason,
                excludedUIDs: state.excludedUIDs,
                isRecording: state.isRecording
            )
        }
        return (MicrophoneChoice.choose(input), devices)
    }

    /// A device change the coordinator should hear about only if it moves the
    /// choice. The coordinator's footprint check would absorb the rest, but
    /// every change it hears costs a debounce window and a manifest line.
    private func reevaluate() {
        let chosen = currentChoice().choice.uid
        let moved = state.withLock { state -> Bool in
            guard chosen != state.lastAnnouncedUID else { return false }
            state.lastAnnouncedUID = chosen
            return true
        }
        if moved { onConfigurationChange() }
    }

    public func currentInputFormat() -> AudioFormatDescriptor? {
        let (choice, devices) = currentChoice()
        guard let uid = choice.uid, let device = devices.first(where: { $0.state.uid == uid }) else { return nil }
        return AudioFormatDescriptor(
            sampleRate: Self.deliveredSampleRate, channelCount: device.state.inputChannelCount
        )
    }

    public func currentInputDeviceUID() -> String? {
        currentChoice().choice.uid
    }

    public func currentInputDevice() -> MicrophoneDeviceDescription? {
        let (choice, devices) = currentChoice()
        guard let uid = choice.uid, let device = devices.first(where: { $0.state.uid == uid }) else { return nil }
        return Self.describe(device)
    }

    private static func describe(_ device: CoreAudioSystem.InputDevice) -> MicrophoneDeviceDescription {
        MicrophoneDeviceDescription(
            uid: device.state.uid,
            name: CoreAudioSystem.deviceName(device.id),
            sampleRate: CoreAudioSystem.deviceSampleRate(device.id),
            channelCount: device.state.inputChannelCount,
            transport: CoreAudioSystem.transport(device.id)
        )
    }

    /// Why the current device was chosen, for the manifest.
    public var currentChoiceReason: String? {
        state.withLock { $0.currentReason?.rawValue }
    }

    // MARK: Building

    public func teardown() {
        let (session, receiver, observers) = state.withLock {
            state -> (AVCaptureSession?, SampleReceiver?, [NSObjectProtocol]) in
            let values = (state.session, state.receiver, state.observers)
            state.session = nil
            state.receiver = nil
            state.observers = []
            state.currentUID = nil
            state.currentReason = nil
            return values
        }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        receiver?.close()
        guard let session else { return }
        // `stopRunning` is synchronous and can block on a device that has just
        // vanished. Bounded, so a hung device cannot freeze the queue every
        // recovery runs on; a session that does not stop in time is left to
        // finish on its own queue.
        let stopping = LockedBox(session)
        BoundedWork.run(on: sessionQueue, timeout: 2, label: "microphone stop") {
            stopping.withLock { $0.stopRunning() }
        }
    }

    @discardableResult
    public func buildAndStart(preferred: AudioFormatDescriptor) throws -> MicrophoneBuild {
        // Microphone access is checked here rather than assumed: a denied
        // device starts cleanly and delivers buffers of zeroes, which would be
        // recorded and uploaded as a meeting of silence.
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .denied, .restricted, .notDetermined:
            throw CaptureError.microphonePermissionDenied
        @unknown default:
            throw CaptureError.microphonePermissionDenied
        }

        let (choice, devices) = currentChoice()
        guard let uid = choice.uid, let chosen = devices.first(where: { $0.state.uid == uid }),
            let device = AVCaptureDevice(uniqueID: uid)
        else {
            throw CaptureError.microphoneEngineStartFailed(status: -1)
        }

        let session = AVCaptureSession()
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            throw CaptureError.microphoneEngineStartFailed(status: Int32(truncatingIfNeeded: (error as NSError).code))
        }
        let output = AVCaptureAudioDataOutput()
        // Rate and sample format are fixed; the channel count is left to the
        // device. Mixing an interface's channels to one can leave only the
        // silent ones, and processing already picks the channel carrying voice.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.deliveredSampleRate,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: true,
        ]
        let receiver = SampleReceiver(
            sink: sink, clock: session.synchronizationClock,
            onZeroOnly: { [weak self] in self?.setAsideSilentDevice(uid) }
        )
        output.setSampleBufferDelegate(receiver, queue: sampleQueue)

        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            throw CaptureError.microphoneEngineStartFailed(status: -1)
        }
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()

        let notify = onConfigurationChange
        let center = NotificationCenter.default
        let observers = [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { _ in
                notify()
            },
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { _ in
                notify()
            },
            center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil) { _ in
                notify()
            },
        ]

        session.startRunning()
        guard session.isRunning else {
            for observer in observers { center.removeObserver(observer) }
            receiver.close()
            throw CaptureError.microphoneEngineStartFailed(status: -1)
        }
        state.withLock { state in
            state.session = session
            state.receiver = receiver
            state.observers = observers
            state.currentUID = uid
            state.currentReason = choice.reason
            state.lastAnnouncedUID = uid
        }
        Log.capture.info(
            "microphone opened: transport=\(chosen.state.transport.rawValue, privacy: .public) channels=\(chosen.state.inputChannelCount, privacy: .public) reason=\(choice.reason.rawValue, privacy: .public)"
        )
        return MicrophoneBuild(
            format: AudioFormatDescriptor(
                sampleRate: Self.deliveredSampleRate, channelCount: chosen.state.inputChannelCount
            ),
            choice: choice.reason.rawValue,
            transport: chosen.state.transport.rawValue,
            device: Self.describe(chosen)
        )
    }

    private func setAsideSilentDevice(_ uid: String) {
        let stillCurrent = state.withLock { state -> Bool in
            guard state.currentUID == uid else { return false }
            state.excludedUIDs.insert(uid)
            return true
        }
        guard stillCurrent else { return }
        Log.capture.notice("microphone delivered only digital zero; trying another input")
        onConfigurationChange()
    }
}

/// Turns capture-session sample buffers into the packets every track carries.
private final class SampleReceiver: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let sink: AudioBufferSink
    private let clock: CMClock?
    private let onZeroOnly: @Sendable () -> Void
    private let lock = NSLock()
    private var closed = false
    private var firstBufferAt: Double?
    private var heardSignal = false
    private var reportedZeroOnly = false

    init(sink: @escaping AudioBufferSink, clock: CMClock?, onZeroOnly: @escaping @Sendable () -> Void) {
        self.sink = sink
        self.clock = clock
        self.onZeroOnly = onZeroOnly
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        lock.lock()
        let isClosed = closed
        lock.unlock()
        guard !isClosed, let buffer = Self.pcmBuffer(from: sampleBuffer) else { return }
        let hostTime = hostSeconds(of: sampleBuffer)
        watchForZeroOnly(buffer, at: hostTime)
        sink(AudioBufferPacket(buffer: buffer, hostTime: hostTime))
    }

    /// The buffer's presentation time on the host clock every track uses, so
    /// the microphone and the call audio align. Falls back to now.
    private func hostSeconds(of sampleBuffer: CMSampleBuffer) -> Double {
        let presentation = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard presentation.isValid else { return HostTime.now }
        let hostClock = CMClockGetHostTimeClock()
        let onHost = clock.map { CMSyncConvertTime(presentation, from: $0, to: hostClock) } ?? presentation
        guard onHost.isValid else { return HostTime.now }
        return HostTime.seconds(CMClockConvertHostTimeToSystemUnits(onHost))
    }

    private func watchForZeroOnly(_ buffer: AVAudioPCMBuffer, at hostTime: Double) {
        let fire: Bool = {
            lock.lock()
            defer { lock.unlock() }
            guard !heardSignal, !reportedZeroOnly else { return false }
            if BufferLevel.peak(of: buffer).map({ $0 > 0 }) ?? false {
                heardSignal = true
                return false
            }
            let start = firstBufferAt ?? hostTime
            firstBufferAt = start
            guard hostTime - start >= MicrophoneSource.zeroOnlySeconds else { return false }
            reportedZeroOnly = true
            return true
        }()
        if fire { onZeroOnly() }
    }

    /// Copies a sample buffer into a deinterleaved Float32 buffer.
    static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
            asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            asbd.mBitsPerChannel == 32
        else { return nil }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        let channels = Int(asbd.mChannelsPerFrame)
        guard frames > 0, channels > 0,
            let format = CaptureFormat.make(sampleRate: asbd.mSampleRate, channelCount: channels),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)

        if asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 {
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList
            )
            return status == noErr ? buffer : nil
        }
        // Interleaved despite the request: copy out, then split per channel.
        var interleaved = [Float](repeating: 0, count: frames * channels)
        let status = interleaved.withUnsafeMutableBytes { raw -> OSStatus in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channels), mDataByteSize: UInt32(raw.count), mData: raw.baseAddress
                )
            )
            return CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sampleBuffer, at: 0, frameCount: Int32(frames), into: &list
            )
        }
        guard status == noErr, let data = buffer.floatChannelData else { return nil }
        for channel in 0..<channels {
            for frame in 0..<frames { data[channel][frame] = interleaved[frame * channels + channel] }
        }
        return buffer
    }
}

/// Watches the inputs that can move the microphone choice: the default input
/// device and the device list, by listener, and every input's users once a
/// second, because CoreAudio does not notify when a process starts or stops
/// recording from a device.
private final class DeviceWatch: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.pipit.microphone.devices")
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    func start(_ onChange: @escaping @Sendable () -> Void) {
        stop()
        let system = AudioObjectID(kAudioObjectSystemObject)
        var registered: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            var address = CoreAudioSystem.address(selector)
            let block: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
            if AudioObjectAddPropertyListenerBlock(system, &address, queue, block) == noErr {
                registered.append((address, block))
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler(handler: onChange)
        timer.resume()
        lock.lock()
        listeners = registered
        self.timer = timer
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let (registered, timer) = (listeners, self.timer)
        listeners = []
        self.timer = nil
        lock.unlock()
        timer?.cancel()
        let system = AudioObjectID(kAudioObjectSystemObject)
        for (address, block) in registered {
            var address = address
            AudioObjectRemovePropertyListenerBlock(system, &address, queue, block)
        }
    }
}
