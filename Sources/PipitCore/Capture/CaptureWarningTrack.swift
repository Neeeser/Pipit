import Foundation

extension CaptureWarning {
    /// The track a stored warning says may not be trusted to be whole or timed
    /// correctly, or nil for a warning that is not about one track's recording.
    ///
    /// Compaction keeps a track's raw segments while one of these is on the
    /// meeting, because the archive is made from the segments as the manifest
    /// describes them and these warnings are the cases where that description
    /// may be wrong. A warning that only says the call audio was silent has
    /// nothing in its raw files that the archive loses.
    public static func track(forKey key: String) -> CaptureTrack? {
        switch key {
        case microphoneUnrecovered(seconds: 0).dedupKey, rebuildLoop(count: 0, windowSeconds: 0).dedupKey:
            return .mic
        default:
            break
        }
        for track in CaptureTrack.allCases {
            if key == segmentWriteFailed(track: track).dedupKey || key == wrongSampleRate(track: track).dedupKey {
                return track
            }
        }
        return nil
    }
}
