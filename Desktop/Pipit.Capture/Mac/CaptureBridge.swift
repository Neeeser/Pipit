import AVFoundation
import Foundation
import PipitCore
import Synchronization

public typealias PacketCallback = @convention(c) @Sendable (UnsafePointer<Int16>, Int32, Int64, Int32) -> Void

/// Core Audio owns the callback thread. Run the converter and managed code on a
/// separate queue with a fixed backlog, even when the recorder falls behind.
final class PacketSink: CaptureCoordinatorDelegate {
    private let slots = DispatchSemaphore(value: 32)
    private let queue = DispatchQueue(label: "com.pipit.desktop.packets", qos: .userInitiated)
    private let converter = LockedBox(LiveTrackResampler(origin: 0))
    private let deliver: PacketCallback
    private let active = Atomic<Bool>(true)
    private let gap = Atomic<Bool>(false)
    let changed = Atomic<Bool>(false)
    let failed = Atomic<Bool>(false)
    let observer = LockedBox<(@Sendable (AudioBufferPacket) -> Void)?>(nil)

    init(callback: @escaping PacketCallback) { self.deliver = callback }

    func submit(_ packet: AudioBufferPacket) {
        guard active.load(ordering: .acquiring) else { return }
        guard slots.wait(timeout: .now()) == .success else {
            gap.store(true, ordering: .releasing)
            return
        }
        queue.async { [self] in
            defer { slots.signal() }
            guard active.load(ordering: .acquiring) else { return }
            observer.withLock { $0 }?(packet)
            guard let result = converter.withLock({ $0.convert(packet) }), !result.samples.isEmpty else { return }
            let samples = result.samples.map(Self.pcm)
            // mach_absolute_time and Stopwatch need not have the same origin
            // after sleep. Report the age of this first frame in 100 ns units.
            let age = HostTime.now - Double(result.start) / LiveTrackResampler.sampleRate
            let ticks = Int64((age * 10_000_000).rounded())
            let lost = gap.exchange(false, ordering: .acquiringAndReleasing)
            samples.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    deliver(base, Int32(buffer.count), ticks, lost ? 1 : 0)
                }
            }
        }
    }

    static func pcm(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        return Int16(max(-32_768, min(32_767, (value * 32_768).rounded())))
    }

    /// After this barrier the caller can release its managed delegate, even
    /// when a disappearing device still holds a native callback.
    func finish() {
        queue.sync { active.store(false, ordering: .releasing) }
    }

    func captureDidRestart(track: CaptureTrack, reason: RebuildReason, restartCount: Int) {
        switch reason {
        case .targetChanged, .targetAppeared, .sessionStart: break
        default: gap.store(true, ordering: .releasing)
        }
    }

    func captureHealthChanged(track: CaptureTrack, state: CaptureHealthState, detail: String?) {
        failed.store(state.isLosingAudio, ordering: .releasing)
    }

    func captureDidFail(track: CaptureTrack, error: CaptureError) {
        failed.store(true, ordering: .releasing)
    }

    func captureWillChangeFormat(
        track: CaptureTrack, from: AudioFormatDescriptor?, to: AudioFormatDescriptor, reason: String
    ) {}

    func captureDidBindRemote(
        targets: [RemoteAudioTarget], reason: RebuildReason, bindCount: Int, binding: RemoteTapBinding
    ) {}

    func captureDidReadRemoteStream(reading: TapCallbackReading, bindCount: Int) {}

    func captureDidBindMicrophone(
        device: MicrophoneDeviceDescription, build: MicrophoneBuild, reason: RebuildReason
    ) {}
}

/// Each handle owns one source. Closing it also stops watching devices and
/// releases the private tap, including when the user pauses the recording.
private final class MacStream: Sendable {
    let sink: PacketSink
    private let control = DispatchQueue(label: "com.pipit.desktop.capture")
    private let poll: DispatchSourceTimer
    private let stop: @Sendable () -> Void

    init?(microphone: Bool, callback: @escaping PacketCallback) {
        let sink = PacketSink(callback: callback)
        self.sink = sink
        let changed: @Sendable () -> Void = { sink.changed.store(true, ordering: .releasing) }
        let tick: @Sendable () -> Void
        if microphone {
            let device = MicrophoneSource(sink: sink.submit, onConfigurationChange: changed)
            let coordinator = MicrophoneRecoveryCoordinator(controller: device, clock: SystemClock(), delegate: sink)
            sink.observer.withLock { listener in
                listener = { [weak coordinator] packet in coordinator?.noteBufferArrived(hostTime: packet.hostTime) }
            }
            coordinator.start()
            guard coordinator.activeFormat != nil else {
                coordinator.stop()
                sink.finish()
                return nil
            }
            coordinator.recordingDidStart()
            tick = {
                if sink.changed.exchange(false, ordering: .acquiringAndReleasing) {
                    coordinator.noteConfigurationChange()
                }
                coordinator.tick()
            }
            stop = coordinator.stop
        } else {
            let device = RemoteAudioSource(sink: sink.submit, onFormatChanged: changed, usesBundleRestore: false)
            let coordinator = RemoteTapCoordinator(controller: device, clock: SystemClock(), delegate: sink)
            sink.observer.withLock { listener in
                listener = { [weak coordinator] packet in
                    coordinator?.noteBufferArrived(hostTime: packet.hostTime, peak: BufferLevel.peak(of: packet.buffer))
                }
            }
            coordinator.start(scope: .anyApplication)
            guard coordinator.activeFormat != nil else {
                coordinator.stop()
                sink.finish()
                return nil
            }
            tick = {
                if sink.changed.exchange(false, ordering: .acquiringAndReleasing) {
                    coordinator.rebindAfterFormatChange()
                }
                coordinator.tick()
            }
            stop = coordinator.stop
        }
        let interval = CaptureThresholds.validated.pollInterval
        poll = DispatchSource.makeTimerSource(queue: control)
        poll.schedule(deadline: .now() + interval, repeating: interval)
        poll.setEventHandler(handler: tick)
        poll.resume()
    }

    func close() {
        poll.cancel()
        sink.finish()
        BoundedWork.run(on: control, timeout: 3, label: "desktop capture stop", stop)
    }
}

private func hasPurpose(_ key: String) -> Bool {
    guard let purpose = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return false }
    return !purpose.isEmpty
}

/// Called on a worker before the recording clock starts. A command-line
/// launch has no privacy descriptions, so it must never invoke a TCC prompt.
@_cdecl("pipit_mac_prepare")
public func prepareCapture(_ includeSystem: Int32) -> Int32 {
    guard hasPurpose("NSMicrophoneUsageDescription"),
        includeSystem == 0 || hasPurpose("NSAudioCaptureUsageDescription")
    else { return 1 }
    if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
        guard !Thread.isMainThread else { return 2 }
        let reply = DispatchSemaphore(value: 0)
        AVCaptureDevice.requestAccess(for: .audio) { _ in reply.signal() }
        reply.wait()
    }
    return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? 0 : 2
}

@_cdecl("pipit_mac_open")
public func openCapture(_ input: Int32, _ callback: @escaping PacketCallback) -> UnsafeMutableRawPointer? {
    guard input == 0 || input == 1, hasPurpose("NSMicrophoneUsageDescription"),
        input == 0 || hasPurpose("NSAudioCaptureUsageDescription"),
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
        let stream = MacStream(microphone: input == 0, callback: callback)
    else { return nil }
    return Unmanaged.passRetained(stream).toOpaque()
}

@_cdecl("pipit_mac_running")
public func captureRunning(_ handle: UnsafeMutableRawPointer) -> Int32 {
    let stream = Unmanaged<MacStream>.fromOpaque(handle).takeUnretainedValue()
    return stream.sink.failed.load(ordering: .acquiring) ? 0 : 1
}

@_cdecl("pipit_mac_close")
public func closeCapture(_ handle: UnsafeMutableRawPointer) {
    Unmanaged<MacStream>.fromOpaque(handle).takeRetainedValue().close()
}
