import Foundation

/// Whether a microphone track is so little of the recording that an empty
/// transcript for it is not a lost one.
///
/// `EmptyTranscriptPolicy` fails an empty answer for audible audio, because a
/// backend that drops a chunk looks the same as a silent one. That guard is
/// wrong for a microphone that stopped delivering: on 7 December 2026 a
/// microphone track of 14.85 s, all of it recorded before the call began and
/// at full scale, came back empty against eight minutes of call audio, and the
/// meeting failed with no transcript although the call audio was whole.
public enum MissingMicrophonePolicy {
    /// Below this share of the call audio's length the microphone is a sliver of
    /// the recording. A dropped chunk is a stretch of a track that otherwise ran
    /// the length of the call, so it does not come this short.
    public static let sliverShare = 0.1

    /// Length alone decides. A dropout warning on a track that still ran most of
    /// the call leaves the rest of it audible, so an empty chunk there is a lost one.
    public static func isMissing(micSeconds: Double, remoteSeconds: Double) -> Bool {
        guard remoteSeconds > 0 else { return false }
        return micSeconds < remoteSeconds * sliverShare
    }
}
