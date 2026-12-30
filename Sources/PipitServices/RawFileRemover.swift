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
/// tracks first, and nothing is changed when a track cannot be read. The metadata says the files are gone before the first is
/// deleted, so a crash leaves files to delete and never a record of tracks that
/// are not there.
public struct RawFileRemover: Sendable {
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
        /// A track is damaged, so it cannot show what the recording should hold.
        case unreadableTrack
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
        store: MeetingStore, metadata: MeetingMetadata, retention: RawFileRetention, now: Date
    ) -> Bool {
        let layout = store.layout
        let manager = FileManager.default
        guard layout.appFolder == .hidden, metadata.processing.state == .complete,
            metadata.microphoneRedoRequestedAt == nil,
            // A trim that is not finished still reads and replaces these files.
            !manager.fileExists(atPath: layout.trimJournal.path),
            !manager.fileExists(atPath: layout.trimStaging.path),
            // Not a link that leads nowhere: the files may be on another Mac.
            layout.rawFilesExist
        else { return false }
        // A removal that began is finished whatever the setting says now.
        if metadata.rawFilesRemovedAt != nil { return true }
        guard let seconds = retention.seconds else { return false }
        // Not by the clock when nothing is kept: it can have been set back.
        return seconds == 0 || now.timeIntervalSince(metadata.processing.updatedAt) >= seconds
    }

    public func remove(store: MeetingStore, retention: RawFileRetention) throws -> Outcome {
        let metadata = try store.readMetadata()
        guard Self.hasWork(store: store, metadata: metadata, retention: retention, now: clock.now) else {
            return .nothingToDo
        }
        let layout = store.layout
        if metadata.rawFilesRemovedAt == nil {
            if let reason = try reasonToKeep(store: store, metadata: metadata) { return .kept(reason) }
            // On disk before the tracks go, or a power loss could take both.
            try AtomicFile.flush(layout.recordingAudio)
            try AtomicFile.flush(layout.root)
            try store.updateMetadata {
                $0.rawFilesRemovedAt = clock.now
                $0.audioArchive = nil
            }
        }
        do {
            try layout.removeRawFiles()
        } catch {
            throw StorageError.fileWriteFailed(path: layout.rawFiles.path, underlying: "\(error)")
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

        // The microphone as cleaned, which is what the recording was mixed from.
        // The one as captured cannot be asked for: removing echo also takes out
        // room noise, so it is often audible where a sound recording is not.
        // `MicrophoneCleaner` checks the person's own voice when it runs.
        let mic = store.trackAudioLocation(track: .mic, metadata: metadata, timeline: timeline)
        let remote = store.trackAudioLocation(track: .remote, metadata: metadata, timeline: timeline)
        let tracks = [mic, remote].filter { $0.seconds > 0 }
        guard !tracks.isEmpty else { return .noAudio }

        guard let heard = try RecordingCompleteness.levels(of: tracks) else { return .unreadableTrack }

        // Mixed again from the tracks beside the metadata, never over the
        // recording, and checked against them. It is what the recording is then
        // compared with, and what replaces it if it falls short.
        let layout = store.layout
        let fresh = layout.recordingCheck
        let manager = FileManager.default
        try? manager.removeItem(at: fresh)
        defer { try? manager.removeItem(at: fresh) }
        try mixer.mix(mic: mic, remote: remote, to: fresh)
        guard let expected = try RecordingCompleteness.levels(ofFile: fresh),
            RecordingCompleteness.holds(heard, in: expected)
        else { return .incompleteRecording }

        if let existing = try RecordingCompleteness.levels(ofFile: layout.recordingAudio),
            RecordingCompleteness.matches(existing, expected)
        {
            return nil
        }
        Log.processing.notice("recording did not hold its tracks and was replaced with a fresh mix")
        guard rename(fresh.path, layout.recordingAudio.path) == 0 else { return .incompleteRecording }
        return nil
    }
}

/// Whether a meeting's `recording.m4a` holds everything its tracks do, judged by
/// loudness a tenth of a second at a time.
///
/// Length alone does not say so: a mix that lost one side of a call is as long
/// as the side it kept. Nor does each track on its own, because one voice can
/// hide that the other is missing. So the recording is compared with a new mix
/// of the same tracks, which should be the same.
enum RecordingCompleteness {
    /// A track's loudness, and where it starts on the meeting's timeline.
    struct Track {
        var levels: [Float]
        var start: Int
    }

    static let window = 0.1
    /// About -54 dBFS, under the quietest speech and over an encoder's noise.
    private static let audible: Float = 0.002
    /// How much may differ in all. On 53 recorded meetings (22 hours, measured
    /// on 30 December 2026) nothing differed by these rules.
    private static let allowedWindows = 2

    /// The tracks' loudness, or nil when one does not decode to its length.
    static func levels(of tracks: [TrackAudioLocation]) throws -> [Track]? {
        // The way the mixer places them: the later track is delayed by how much
        // later its first frame was.
        let starts = tracks.map { $0.segments.compactMap(\.resolvedFirstFrameHostTime).first }
        let known = starts.compactMap { $0 }
        let origin = known.count == tracks.count ? known.min() : nil
        var out: [Track] = []
        for (track, start) in zip(tracks, starts) {
            let levels = try levels(track)
            guard Double(levels.count) * window >= track.seconds - tolerance(track.seconds) else { return nil }
            let leadIn = origin.flatMap { origin in start.map { $0 - origin } } ?? 0
            out.append(Track(levels: levels, start: Int((leadIn / window).rounded())))
        }
        return out
    }

    /// A file's loudness as decoded, or nil when it is missing or does not open.
    static func levels(ofFile url: URL) throws -> [Float]? {
        guard let info = try? AudioFileInspector().inspect(url: url) else { return nil }
        return try levels(
            .archived(
                track: .mic,
                record: AudioArchive.Track(
                    file: url.lastPathComponent, sampleRate: info.sampleRate, channelCount: info.channelCount,
                    frameCount: info.frameCount, seconds: info.seconds, firstFrameHostTime: nil
                ),
                directory: url.deletingLastPathComponent(), compactedAt: .distantPast
            ))
    }

    /// Whether a new mix holds each track. The mix has them at 0.8 of their
    /// level, and another voice on top only raises it.
    static func holds(_ tracks: [Track], in mix: [Float]) -> Bool {
        tracks.allSatisfy { missing($0.levels, from: mix, delayedBy: $0.start, fraction: 0.25) <= allowedWindows }
    }

    /// Whether the recording is as loud as the new mix everywhere.
    static func matches(_ recording: [Float], _ mix: [Float]) -> Bool {
        let seconds = Double(mix.count) * window
        guard Double(recording.count) * window >= seconds - tolerance(seconds) else { return false }
        return missing(mix, from: recording, delayedBy: 0, fraction: 0.5) <= allowedWindows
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

    /// How many windows are audible in `wanted` and not in `held`. The windows
    /// either side count too, because a word can start on the edge of one. Past
    /// the end reads as silence.
    private static func missing(
        _ wanted: [Float], from held: [Float], delayedBy shift: Int, fraction: Float
    ) -> Int {
        wanted.indices.reduce(0) { count, index in
            guard wanted[index] > audible else { return count }
            let near = (index + shift - 1)...(index + shift + 1)
            let loudest = near.reduce(Float(0)) { held.indices.contains($1) ? max($0, held[$1]) : $0 }
            return loudest < wanted[index] * fraction ? count + 1 : count
        }
    }
}
