import Foundation
import PipitAudio
import PipitCore

/// Deletes what a finished meeting holds only so it can be diagnosed or
/// processed again, once it has had it for as long as Settings says: the
/// separate tracks, an import's original, the transcriber's raw output with its
/// timings and responses, and the capture manifest.
///
/// Runs only on a meeting whose files are in the hidden folder. A meeting with a
/// `raw/` folder is never touched, so no setting deletes anything from meetings
/// recorded before there was one.
///
/// The diarization, the sensor record and the speech measurement stay. They are
/// small, and naming a speaker reads them long after processing: they say which
/// seconds a voice was learned from, so without them a wrong name could be
/// cleared from the transcript and stay in that person's voice profile.
///
/// `recording.m4a` cannot be made again afterwards, so it is compared with the
/// tracks first. The metadata says the files are gone before the first is
/// deleted, so a crash leaves files to delete and never a record of tracks that
/// are not there.
public struct DiagnosticFileRemover: Sendable {
    public enum Outcome: Sendable, Equatable {
        case removed
        /// The recording could not be shown to hold everything the tracks do.
        case kept(KeptReason)
        case nothingToDo
    }

    public enum KeptReason: String, Sendable {
        /// A track ran at another rate than its label. Its true rate is
        /// measured, and if the measurement was wrong the segments are the only
        /// copy the recording can be repaired from.
        case wrongSampleRate
        /// A segment file the manifest does not account for, so not in the mix.
        case unaccountedAudio
        case noAudio
        case incompleteRecording
    }

    public let mixer: AudioMixer
    private let clock: any Clock

    public init(mixer: AudioMixer = AudioMixer(), clock: any Clock = SystemClock()) {
        self.mixer = mixer
        self.clock = clock
    }

    /// Whether the files are due to go. They are kept from when processing last
    /// finished, so a meeting processed again starts over.
    public static func hasWork(
        store: MeetingStore, metadata: MeetingMetadata, retention: DiagnosticFileRetention, now: Date
    ) -> Bool {
        let layout = store.layout
        let manager = FileManager.default
        guard layout.appFolder == .hidden, metadata.processing.state == .complete,
            metadata.microphoneRedoRequestedAt == nil,
            // A trim that is not finished still reads and replaces these files.
            !manager.fileExists(atPath: layout.trimJournal.path),
            !manager.fileExists(atPath: layout.trimStaging.path),
            layout.hasDiagnosticFilesEntry
        else { return false }
        // A removal that began is finished whatever the setting says now, and a
        // link that leads nowhere, in a meeting copied from another Mac or
        // restored from a backup, is recorded as what it is.
        if metadata.diagnosticFilesRemovedAt != nil || isMissing(layout) { return true }
        guard let seconds = retention.seconds else { return false }
        // Not by the clock when nothing is kept: it can have been set back.
        return seconds == 0 || now.timeIntervalSince(metadata.processing.updatedAt) >= seconds
    }

    private static func isMissing(_ layout: MeetingLayout) -> Bool {
        !FileManager.default.fileExists(atPath: layout.diagnosticFiles.path)
    }

    public func remove(store: MeetingStore, retention: DiagnosticFileRetention) throws -> Outcome {
        let metadata = try store.readMetadata()
        guard Self.hasWork(store: store, metadata: metadata, retention: retention, now: clock.now) else {
            return .nothingToDo
        }
        let layout = store.layout
        if metadata.diagnosticFilesRemovedAt == nil {
            if !Self.isMissing(layout) {
                if let reason = try reasonToKeep(store: store, metadata: metadata) { return .kept(reason) }
                // On disk before the tracks go, or a power loss could take both.
                try AtomicFile.flush(layout.recordingAudio)
                try AtomicFile.flush(layout.root)
            }
            try store.updateMetadata {
                $0.diagnosticFilesRemovedAt = clock.now
                $0.audioArchive = nil
            }
        }
        do {
            try layout.removeDiagnosticFiles()
        } catch {
            throw StorageError.fileWriteFailed(path: layout.diagnosticFiles.path, underlying: "\(error)")
        }
        return .removed
    }

    private func reasonToKeep(store: MeetingStore, metadata: MeetingMetadata) throws -> KeptReason? {
        let timeline = try store.readTimeline()
        guard timeline.tracksWithWrongSampleRate.isEmpty else { return .wrongSampleRate }
        let accounted = Set(timeline.segments.filter(\.isClosed).map(\.file))
        let onDisk = (try? FileManager.default.contentsOfDirectory(atPath: store.layout.segments.path)) ?? []
        guard onDisk.allSatisfy({ !$0.hasSuffix(".caf") || accounted.contains($0) }) else {
            return .unaccountedAudio
        }

        let mic = store.trackAudioLocation(track: .mic, metadata: metadata, timeline: timeline)
        let remote = store.trackAudioLocation(track: .remote, metadata: metadata, timeline: timeline)
        let tracks = [mic, remote].filter { $0.seconds > 0 }
        guard !tracks.isEmpty else { return .noAudio }

        let recording = store.layout.recordingAudio
        if try RecordingCompleteness.holds(tracks, recording: recording) { return nil }
        // Missing or short. The tracks are still here, so it is mixed again
        // now, while it can be.
        try mixer.mix(mic: mic, remote: remote, to: recording)
        return try RecordingCompleteness.holds(tracks, recording: recording) ? nil : .incompleteRecording
    }
}

/// Whether a meeting's `recording.m4a` holds everything its tracks do.
///
/// Length alone does not say so: a mix that lost one side of a call is as long
/// as the side it kept. So the loudness of each track is compared with the
/// recording's, second by second.
public enum RecordingCompleteness {
    private static let window = 0.1
    private static let windowsPerSecond = 10
    /// About -40 dBFS. Quieter than this is a room, not a voice.
    private static let audible: Float = 0.01
    /// The mix holds each track at 0.8 of its level, and another voice on top
    /// raises it. A quarter is well below anything a sound mix gives.
    private static let heldFraction: Float = 0.25
    /// One second can differ at a word's edge. Two in a row is lost audio.
    private static let lostSeconds = 2

    public static func holds(_ tracks: [TrackAudioLocation], recording: URL) throws -> Bool {
        guard let info = try? AudioFileInspector().inspect(url: recording) else { return false }
        // The way the mixer places them: the later track is delayed by how much
        // later its first frame was.
        let starts = tracks.map { $0.segments.compactMap(\.resolvedFirstFrameHostTime).first }
        let known = starts.compactMap { $0 }
        let origin = known.count == tracks.count ? known.min() : nil
        let leadIns = starts.map { start in origin.flatMap { origin in start.map { $0 - origin } } ?? 0 }

        // From the header, before anything is decoded.
        let expected = zip(tracks, leadIns).map { $0.seconds + $1 }.max() ?? 0
        guard info.seconds >= expected - tolerance(expected) else { return false }

        let mix = try levels(
            .archived(
                track: .mic,
                record: AudioArchive.Track(
                    file: recording.lastPathComponent, sampleRate: info.sampleRate,
                    channelCount: info.channelCount, frameCount: info.frameCount, seconds: info.seconds,
                    firstFrameHostTime: nil
                ),
                directory: recording.deletingLastPathComponent(), compactedAt: .distantPast
            ))
        // What was decoded, not what the header says.
        guard Double(mix.count) * window >= expected - tolerance(expected) else { return false }

        for (track, leadIn) in zip(tracks, leadIns) {
            let heard = try levels(track)
            guard Double(heard.count) * window >= track.seconds - tolerance(track.seconds) else { return false }
            if isLost(heard, delayedBy: Int((leadIn / window).rounded()), in: mix) { return false }
        }
        return true
    }

    private static func levels(_ location: TrackAudioLocation) throws -> [Float] {
        try EnergyProfile.compute(
            stream: TrackAudioStream(
                segments: location.segments, segmentsDirectory: location.directory,
                format: AudioFormatDescriptor(sampleRate: 16_000, channelCount: 1)
            ), windowSeconds: window
        ).values
    }

    /// The allowance compaction gives a fresh archive.
    private static func tolerance(_ seconds: Double) -> Double { max(0.5, min(seconds * 0.01, 2)) }

    private static func isLost(_ track: [Float], delayedBy shift: Int, in mix: [Float]) -> Bool {
        var run = 0
        for start in stride(from: 0, to: track.count, by: windowsPerSecond) {
            let end = min(start + windowsPerSecond, track.count)
            let level = rms(track, start..<end)
            let isMissing = level > audible && rms(mix, (start + shift)..<(end + shift)) < level * heldFraction
            run = isMissing ? run + 1 : 0
            if run >= lostSeconds { return true }
        }
        return false
    }

    /// Past the end reads as silence.
    private static func rms(_ values: [Float], _ range: Range<Int>) -> Float {
        let sum = range.reduce(Float(0)) { values.indices.contains($1) ? $0 + values[$1] * values[$1] : $0 }
        return (sum / Float(max(range.count, 1))).squareRoot()
    }
}
