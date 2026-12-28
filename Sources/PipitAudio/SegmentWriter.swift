import AVFoundation
import Foundation
import PipitCore
import Synchronization

/// Rotating CAF segment writer.
///
/// CAF is the production source format because it declares its data chunk size as
/// -1, so a reader falls back to end-of-file and a killed process still leaves a
/// fully readable file. WAV under-reports its tail and M4A becomes unopenable.
///
/// All file I/O runs on a private serial queue. Audio callbacks hand over a copied
/// buffer and return immediately.
public final class SegmentWriter: Sendable {
    public struct Stats: Sendable, Equatable {
        public var segmentCount: Int
        public var completedSeconds: Double
        public var currentSegmentSeconds: Double
        public var writeFailures: Int

        public var totalSeconds: Double { completedSeconds + currentSegmentSeconds }
    }

    private struct State {
        var file: AVAudioFile?
        var format: AVAudioFormat
        var index = 0
        var framesInSegment: Int64 = 0
        /// Sum of every closed segment's own frames over its own sample rate. Never
        /// a global frame count divided by the current rate.
        var completedSeconds: Double = 0
        var startFrameOfSegment: Int64 = 0
        var totalFrames: Int64 = 0
        var firstFrameHostTime: Double?
        /// Host time the next packet should carry if no audio goes missing:
        /// the last packet's own time plus how long it ran.
        var nextExpectedHostTime: Double?
        /// The expectation `breakContinuity` set aside, so a restart can put it
        /// back and charge the recording for the hole after all.
        var suspendedExpectedHostTime: Double?
        /// The most silence the next gap alone may write, where a caller has
        /// said the seam it is about to cross is worth less trust than the
        /// ordinary packet-to-packet one. Cleared once that packet is written.
        var nextGapCeilingSeconds: Double?
        var writeFailures = 0
        var isFinished = false
        /// A failed open is retried on the next buffer rather than ending the
        /// track: a transiently full disk should cost seconds, not the meeting.
        var openFailedAt: Double?
        var lastFailureLoggedAt: Double?
        /// Frame/host-time pairs for the open segment, written to the manifest
        /// in one line as it closes.
        var anchors: [TimingAnchor] = []
        var lastAnchorHostTime: Double?
        /// The latest packet's own position, kept so the segment closes on an
        /// anchor even when the last one is seconds old.
        var lastPacketAnchor: TimingAnchor?
        /// `breakContinuity` was called, so the next packet is not the one that
        /// follows the last in time.
        var seamPending = false
        /// The last packet began when the one before it ended.
        var previousPacketWasOnTime = false
    }

    private let state: LockedBox<State>
    private let queue: DispatchQueue
    private let track: CaptureTrack
    private let layout: MeetingLayout
    private let manifest: ManifestWriter
    private let clock: any Clock
    private let segmentSeconds: Double
    private let onFailure: @Sendable (CaptureError) -> Void

    public init(
        track: CaptureTrack,
        layout: MeetingLayout,
        manifest: ManifestWriter,
        format: AVAudioFormat,
        segmentSeconds: Double = 30,
        clock: any Clock = SystemClock(),
        firstSegmentIndex: Int = 1,
        onFailure: @escaping @Sendable (CaptureError) -> Void = { _ in }
    ) {
        self.track = track
        self.layout = layout
        self.manifest = manifest
        self.clock = clock
        self.segmentSeconds = segmentSeconds
        self.onFailure = onFailure
        var initial = State(format: format)
        // A writer opened after a reconnect continues the numbering; starting at
        // 1 again would overwrite the first run's segments.
        initial.index = firstSegmentIndex - 1
        self.state = LockedBox(initial)
        self.queue = DispatchQueue(label: "com.pipit.segment-writer.\(track.rawValue)", qos: .utility)
        // Asynchronous because the caller can be an audio render thread: creating
        // the file and appending an fsync'd manifest line there drops the audio
        // being recorded. The queue is serial, so the segment is still open before
        // the first buffer is written, and a failure reported from here runs with
        // no caller lock held.
        queue.async { [self] in openSegment(reason: "start") }
    }

    public var stats: Stats {
        state.withLock { state in
            let current =
                state.format.sampleRate > 0
                ? Double(state.framesInSegment) / state.format.sampleRate
                : 0
            return Stats(
                segmentCount: state.index,
                completedSeconds: state.completedSeconds,
                currentSegmentSeconds: current,
                writeFailures: state.writeFailures
            )
        }
    }

    public var currentFormat: AVAudioFormat { state.withLock { $0.format } }

    /// Hands a buffer to the writer queue. The packet already owns a copy; tap
    /// buffers are only valid inside their callback.
    public func enqueue(_ packet: AudioBufferPacket) {
        queue.async { [self] in
            write(packet.buffer, hostTime: packet.hostTime)
        }
    }

    /// Writes a packet and waits for it. Used when flushing the pre-roll, where
    /// ordering against the live stream matters.
    public func enqueueSynchronously(_ packet: AudioBufferPacket) {
        queue.sync { [self] in
            write(packet.buffer, hostTime: packet.hostTime)
        }
    }

    /// Says the next packet does not follow the last one in time, so the space
    /// between them is not lost audio and must not be filled.
    ///
    /// The pre-roll ring is a rolling window. Its packets run on from each
    /// other, but the moment after the last of them is whenever live capture
    /// resumed, and across a reconnect that is deliberately not part of the
    /// recording. Queued rather than immediate, so it lands after the packets
    /// already handed over.
    ///
    /// The expectation is set aside rather than thrown away, because a source
    /// that stalls across this seam leaves a hole that is lost audio, and only
    /// `resumeContinuity` can tell the two apart.
    public func breakContinuity() {
        queue.async { [self] in
            state.withLock {
                $0.suspendedExpectedHostTime = $0.nextExpectedHostTime
                $0.nextExpectedHostTime = nil
                $0.seamPending = true
            }
        }
    }

    /// Says the source stopped delivering, so the space before the next packet
    /// is audio the recording lost and its duration has to be kept.
    ///
    /// Called when a track is rebuilt, and when the pre-roll is flushed from a
    /// source that was delivering until just before. Everything the writer sees
    /// is a gap between two host times, and it cannot tell a stalled microphone
    /// from a stretch nobody was recording. The caller says which one this is.
    ///
    /// Only while the seam is still uncrossed. A restart reported after the
    /// first packet is about a gap already answered for, and restoring the
    /// expectation then would charge the next gap with the reconnect window
    /// that came before it.
    ///
    /// The seam is where it mattered. On 10 September 2026 a microphone stalled
    /// 1.2 s before a reconnect flushed the pre-roll ring and came back 1.2 s
    /// after it, the watchdog reported `gap:2.35s`, and `breakContinuity` had
    /// already thrown the expectation away, so nothing was written for the hole.
    /// The two tracks then ran 2.45 s apart for the remaining 31 minutes: the
    /// echo canceller was handed a reference that far out of step and took
    /// 6.5 dB off the call audio where the same pass at the measured offset takes
    /// 15.3 dB, so the call played out of the speakers stayed in the microphone
    /// and 68% of what the user was transcribed as saying was somebody else's
    /// words.
    ///
    /// The ceiling bounds what one such gap may cost. A microphone is called
    /// stalled `CaptureThresholds.micCallbackTimeout` after its last frame, by
    /// a poll running every `pollInterval`, and the rebuild that follows is
    /// suppressed for `rebuildGrace`: 2.0 plus 0.5 plus 1.5. The nine engine
    /// rebuilds measured across the recordings on disk cost 1.01 to 3.47 s.
    public func resumeContinuity() {
        queue.async { [self] in
            state.withLock {
                if $0.nextExpectedHostTime == nil {
                    $0.nextExpectedHostTime = $0.suspendedExpectedHostTime
                }
                $0.suspendedExpectedHostTime = nil
                $0.nextGapCeilingSeconds = SegmentWriter.rebuildGapCeilingSeconds
            }
        }
    }

    /// Closes the open segment and starts a new one at `format`. Used when the
    /// device changes underneath capture, so a format change never corrupts a file.
    /// Does nothing when the writer is already at that sample rate and channel count.
    public func changeFormat(_ format: AVAudioFormat, reason: String) {
        queue.sync { [self] in
            let previous = state.withLock { $0.format }
            // Already at this format, as after a mismatch rotation: closing
            // would leave a short or empty segment between two identical ones.
            if previous.sampleRate == format.sampleRate, previous.channelCount == format.channelCount {
                return
            }
            closeSegment(reason: reason)
            recordFormatChange(from: previous, to: format, reason: reason)
            state.withLock { $0.format = format }
            openSegment(reason: reason)
        }
    }

    public func finish(reason: String) {
        queue.sync { [self] in
            closeSegment(reason: reason)
            state.withLock { $0.isFinished = true }
        }
    }

    // MARK: - queue-confined

    private func write(_ buffer: AVAudioPCMBuffer, hostTime: Double) {
        let (file, format, finished) = state.withLock { ($0.file, $0.format, $0.isFinished) }
        guard !finished else { return }
        guard let file else {
            retryOpenIfNeeded(at: hostTime)
            if state.withLock({ $0.file }) != nil { write(buffer, hostTime: hostTime) }
            return
        }
        guard buffer.format.sampleRate == format.sampleRate,
            buffer.format.channelCount == format.channelCount
        else {
            // A buffer that does not match the open segment means the format changed
            // without the coordinator noticing. Rotate rather than drop the audio.
            changeFormatOnQueue(buffer.format, reason: "buffer_format_mismatch")
            write(buffer, hostTime: hostTime)
            return
        }

        let expectedHostTime = state.withLock { $0.nextExpectedHostTime }
        let seamPending = state.withLock { state -> Bool in
            defer { state.seamPending = false }
            return state.seamPending
        }
        let lateness = expectedHostTime.map { hostTime - $0 }
        let isShortHole =
            state.withLock { $0.previousPacketWasOnTime }
            && lateness.map { $0 >= SegmentWriter.shortHoleSeconds && $0 < SegmentWriter.gapFloorSeconds } ?? false
        fillGapIfNeeded(before: hostTime, file: file, format: format, isShortHole: isShortHole)
        // Anything that makes this packet's host time unrelated to the frames
        // before it, so the interval ending here is not a measure of the rate.
        let outOfStep = isShortHole || lateness.map { abs($0) >= SegmentWriter.gapFloorSeconds } ?? false
        let interrupted = seamPending || outOfStep

        do {
            try file.write(from: buffer)
        } catch {
            let (failures, shouldLog) = state.withLock { state -> (Int, Bool) in
                state.writeFailures += 1
                let now = self.clock.monotonicSeconds
                // A failing volume produces a failure per buffer; an fsync'd
                // manifest line each time would make the problem worse.
                let shouldLog = state.lastFailureLoggedAt.map { now - $0 > 10 } ?? true
                if shouldLog { state.lastFailureLoggedAt = now }
                return (state.writeFailures, shouldLog)
            }
            if shouldLog {
                manifest.append(
                    .sourceHealth(
                        .init(
                            track: track, state: .failed,
                            detail: "segment write failed (\(failures) so far)"
                        )),
                    hostTime: clock.monotonicSeconds, wallClock: clock.now
                )
            }
            if failures == 1 {
                onFailure(.segmentWriteFailed(path: file.url.lastPathComponent, underlying: "\(error)"))
            }
            return
        }

        let shouldRotate: Bool = state.withLock { state in
            // The seam is crossed, so a restart reported after this packet is
            // about a gap this writer has already answered for. Restoring the
            // expectation then would charge the next gap with the whole of the
            // reconnect window that came before it.
            state.suspendedExpectedHostTime = nil
            state.previousPacketWasOnTime = lateness.map { abs($0) <= SegmentWriter.onTimeSeconds } ?? false
            if state.firstFrameHostTime == nil { state.firstFrameHostTime = hostTime }
            let packetAnchor = TimingAnchor(
                frame: state.framesInSegment, hostTime: hostTime, interrupted: interrupted
            )
            if state.anchors.isEmpty || interrupted
                || hostTime - (state.lastAnchorHostTime ?? hostTime) >= SegmentWriter.anchorIntervalSeconds
            {
                state.anchors.append(packetAnchor)
                state.lastAnchorHostTime = hostTime
            }
            state.lastPacketAnchor = packetAnchor
            state.framesInSegment += Int64(buffer.frameLength)
            state.totalFrames += Int64(buffer.frameLength)
            if state.format.sampleRate > 0 {
                state.nextExpectedHostTime =
                    hostTime + Double(buffer.frameLength) / state.format.sampleRate
            }
            guard state.format.sampleRate > 0 else { return false }
            return Double(state.framesInSegment) / state.format.sampleRate >= segmentSeconds
        }
        if shouldRotate {
            closeSegment(reason: "rotate")
            openSegment(reason: "rotate")
        }
    }

    /// Host seconds between timing anchors inside a segment. Long enough that
    /// packet jitter is a small share of a measurement, short enough that a
    /// mid-segment rate change is pinned to a few seconds.
    private static let anchorIntervalSeconds = 5.0

    /// The space before a packet this late is filled, whatever came before it.
    private static let gapFloorSeconds = 0.05

    /// A packet this late follows lost audio only when the packet before it was
    /// on time.
    ///
    /// Short losses add up. Rebuilding the call audio's tap costs about 50 ms,
    /// and a call that rebuilt it 88 times ended with its tracks 2.46 s apart
    /// while holes under `gapFloorSeconds` were ignored. One such hole in the
    /// microphone puts an echo ahead of the sound that caused it, which the
    /// canceller cannot remove.
    ///
    /// The packet before it has to be on time because a source running below
    /// its labelled rate makes every packet late: 13 ms each for 320-frame
    /// packets at 16 kHz under a 48 kHz label. That is not lost audio. Filling
    /// it would chop the track up with silence and mark every anchor as
    /// interrupted, and the anchors are how the real rate is found when the
    /// track is read.
    private static let shortHoleSeconds = 0.005

    /// How far from its due time a packet can be and still be on time.
    ///
    /// Over 39 calls, all on the built-in microphone and a tap on its own
    /// clock, 20,729 stretches between timing anchors had no rebuild. All but
    /// 28 were within 0.01 ms, and those 28 were late by 11 ms or more.
    private static let onTimeSeconds = 0.0005

    /// The most silence one gap may write.
    ///
    /// A host clock that jumps, or a writer resumed long after it was paused,
    /// would otherwise pad a meeting out by hours. The longest real loss
    /// measured is 3.47 s.
    private static let gapCeilingSeconds = 10.0

    /// The most silence one rebuild, or the space after the pre-roll, may
    /// write. See `resumeContinuity`.
    ///
    /// Above the 4.0 s a stall takes to be noticed and repaired and above the
    /// longest rebuild measured, and far below any reconnect wait, so a source
    /// that is gone for the whole of one pays five seconds rather than the wait.
    public static let rebuildGapCeilingSeconds = 5.0

    /// Writes the audio nobody recorded, as silence, so the file still says how
    /// long it was.
    ///
    /// The microphone's engine tears down and rebuilds whenever the device
    /// changes format underneath it, and no audio arrives while it does. The
    /// frames are gone and cannot be recovered. What can be kept is their
    /// duration: every reader above treats a track as one contiguous run, so a
    /// hole that leaves no trace makes everything after it sit early. On the
    /// 3 September recording that put the microphone 0.74 s ahead of the call
    /// audio for the whole meeting, and every time measured against it was wrong
    /// by that much.
    ///
    /// Written here rather than compensated for when read, because this is the
    /// only place that knows both what arrived and when it should have. Doing
    /// it here leaves `leadIn`, the mixdown, compaction and `firstGapHostTime`
    /// correct with no knowledge of gaps at all.
    private func fillGapIfNeeded(
        before hostTime: Double, file: AVAudioFile, format: AVAudioFormat, isShortHole: Bool
    ) {
        let (expected, seamCeiling): (Double?, Double?) = state.withLock {
            let values = ($0.nextExpectedHostTime, $0.nextGapCeilingSeconds)
            $0.nextGapCeilingSeconds = nil
            return values
        }
        guard let expected, format.sampleRate > 0 else { return }
        let missing = hostTime - expected
        guard isShortHole || missing >= SegmentWriter.gapFloorSeconds else { return }
        let ceiling = min(SegmentWriter.gapCeilingSeconds, seamCeiling ?? .greatestFiniteMagnitude)
        let seconds = min(missing, ceiling)
        let frames = AVAudioFrameCount((seconds * format.sampleRate).rounded())
        guard frames > 0,
            let silence = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: frames
            )
        else { return }
        // A fresh buffer is not documented to be zeroed, and this one is about
        // to become audio somebody listens to.
        silence.frameLength = frames
        for channel in 0..<Int(format.channelCount) {
            if let data = silence.floatChannelData?[channel] {
                data.update(repeating: 0, count: Int(frames))
            }
        }
        do {
            try file.write(from: silence)
        } catch {
            // The packet itself is still worth writing, and the write below
            // reports its own failure. Losing the pad costs alignment, not audio.
            return
        }
        state.withLock { state in
            if state.firstFrameHostTime == nil { state.firstFrameHostTime = expected }
            state.framesInSegment += Int64(frames)
            state.totalFrames += Int64(frames)
        }
        manifest.append(
            .sourceHealth(
                .init(
                    track: track, state: .recovering,
                    detail: "gap filled \(Int((seconds * 1000).rounded())) ms"
                )),
            hostTime: clock.monotonicSeconds, wallClock: clock.now
        )
    }

    private func retryOpenIfNeeded(at hostTime: Double) {
        let shouldRetry = state.withLock { state -> Bool in
            guard state.file == nil, !state.isFinished else { return false }
            let now = self.clock.monotonicSeconds
            guard let failedAt = state.openFailedAt else { return true }
            guard now - failedAt >= 1.0 else { return false }
            state.openFailedAt = nil
            return true
        }
        guard shouldRetry else { return }
        openSegment(reason: "retry_after_open_failure")
    }

    private func changeFormatOnQueue(_ format: AVAudioFormat, reason: String) {
        let previous = state.withLock { $0.format }
        closeSegment(reason: reason)
        recordFormatChange(from: previous, to: format, reason: reason)
        state.withLock { $0.format = format }
        openSegment(reason: reason)
    }

    /// Every format change reaches the manifest, whichever path noticed it.
    private func recordFormatChange(from previous: AVAudioFormat, to format: AVAudioFormat, reason: String) {
        guard
            previous.sampleRate != format.sampleRate
                || previous.channelCount != format.channelCount
        else { return }
        manifest.append(
            .formatChange(
                .init(
                    track: track,
                    from: AudioFormatDescriptor(
                        sampleRate: previous.sampleRate, channelCount: Int(previous.channelCount)
                    ),
                    to: AudioFormatDescriptor(
                        sampleRate: format.sampleRate, channelCount: Int(format.channelCount)
                    ),
                    reason: reason
                )),
            hostTime: clock.monotonicSeconds,
            wallClock: clock.now
        )
    }

    private func openSegment(reason: String) {
        let (format, index, startFrame) = state.withLock { state -> (AVAudioFormat, Int, Int64) in
            state.index += 1
            state.framesInSegment = 0
            state.firstFrameHostTime = nil
            state.anchors = []
            state.lastAnchorHostTime = nil
            state.lastPacketAnchor = nil
            state.startFrameOfSegment = state.totalFrames
            return (state.format, state.index, state.totalFrames)
        }

        let url = layout.segmentFile(track: track, index: index)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        do {
            let file = try AVAudioFile(
                forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false
            )
            state.withLock { $0.file = file }
        } catch {
            let isFirst = state.withLock { state -> Bool in
                state.file = nil
                state.writeFailures += 1
                let first = state.openFailedAt == nil
                state.openFailedAt = self.clock.monotonicSeconds
                return first
            }
            if isFirst {
                onFailure(.segmentWriteFailed(path: url.lastPathComponent, underlying: "\(error)"))
            }
            return
        }

        manifest.append(
            .segmentOpen(
                .init(
                    track: track, index: index, file: url.lastPathComponent, firstFrameHostTime: nil,
                    startFrame: startFrame, sampleRate: format.sampleRate,
                    channelCount: Int(format.channelCount), reason: reason
                )),
            hostTime: clock.monotonicSeconds,
            wallClock: clock.now
        )
    }

    private func closeSegment(reason: String) {
        // Releasing the AVAudioFile finalises the container, so the URL is read
        // out first and the reference dropped inside the lock.
        let closing = state.withLock {
            state -> (
                index: Int, frames: Int64, seconds: Double, firstFrame: Double, url: URL,
                anchors: [TimingAnchor]
            )? in
            guard let file = state.file else { return nil }
            let url = file.url
            let seconds =
                state.format.sampleRate > 0
                ? Double(state.framesInSegment) / state.format.sampleRate
                : 0
            state.completedSeconds += seconds
            state.file = nil
            let frames = state.framesInSegment
            // Reset so `stats` never counts a closed segment twice: after finish()
            // the total is completedSeconds alone.
            state.framesInSegment = 0
            var anchors = state.anchors
            if let last = state.lastPacketAnchor, last.frame > (anchors.last?.frame ?? -1) {
                anchors.append(last)
            }
            state.anchors = []
            state.lastAnchorHostTime = nil
            state.lastPacketAnchor = nil
            return (state.index, frames, seconds, state.firstFrameHostTime ?? -1, url, anchors)
        }
        guard let closing else { return }

        if !closing.anchors.isEmpty {
            manifest.append(
                .timingAnchors(.init(track: track, index: closing.index, anchors: closing.anchors)),
                hostTime: clock.monotonicSeconds, wallClock: clock.now
            )
        }

        let attributes = try? FileManager.default.attributesOfItem(atPath: closing.url.path)
        let byteCount = (attributes?[.size] as? NSNumber)?.int64Value ?? 0

        manifest.append(
            .segmentClose(
                .init(
                    track: track, index: closing.index, frameCount: closing.frames, byteCount: byteCount,
                    seconds: closing.seconds,
                    firstFrameHostTime: closing.firstFrame >= 0 ? closing.firstFrame : nil,
                    reason: reason
                )),
            hostTime: clock.monotonicSeconds,
            wallClock: clock.now
        )
    }
}

extension AVAudioPCMBuffer {
    /// A deep copy. Tap and IOProc buffers are only valid for the duration of the
    /// callback, so anything handed to another queue has to be copied first.
    public func deepCopy() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) else {
            return nil
        }
        copy.frameLength = frameLength
        let channels = Int(format.channelCount)
        if let source = floatChannelData, let destination = copy.floatChannelData {
            for channel in 0..<channels {
                destination[channel].update(from: source[channel], count: Int(frameLength))
            }
            return copy
        }
        if let source = int16ChannelData, let destination = copy.int16ChannelData {
            for channel in 0..<channels {
                destination[channel].update(from: source[channel], count: Int(frameLength))
            }
            return copy
        }
        if let source = int32ChannelData, let destination = copy.int32ChannelData {
            for channel in 0..<channels {
                destination[channel].update(from: source[channel], count: Int(frameLength))
            }
            return copy
        }
        return nil
    }
}
