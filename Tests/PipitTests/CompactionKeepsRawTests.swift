import Foundation
import PipitAudio
import PipitCore
import PipitServices
import Testing

/// Compaction deletes the PCM segments once an archive replaces them. A track
/// whose timing is in doubt keeps them, so it can be repaired later.
@Suite("Compaction keeps raw audio when timing is in doubt", .tags(.slow))
struct CompactionKeepsRawTests {
    private static func makeCompleteMeeting(root: URL) throws -> MeetingStore {
        let made = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        try made.store.updateMetadata {
            $0.processing = ProcessingStatus(state: .complete, updatedAt: $0.startedAt)
        }
        return made.store
    }

    private static func segmentFiles(_ store: MeetingStore, prefix: String) -> [String] {
        let files =
            (try? FileManager.default.contentsOfDirectory(at: store.layout.segments, includingPropertiesForKeys: nil))
            ?? []
        return files.map(\.lastPathComponent).filter { $0.hasPrefix(prefix) }
    }

    @Test("a track with a mislabelled region keeps its segments and the other track compacts")
    func mislabelledTrackKeepsSegments() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Self.makeCompleteMeeting(root: root)
        try PipelineFixtures.declareTrueRate(store: store, track: .remote, rate: 16_000)

        #expect(try AudioCompactor().compact(store: store) == .compacted)

        let archive = try #require(try store.readMetadata().audioArchive)
        #expect(archive.track(.remote) != nil && archive.track(.mic) != nil, "both tracks are archived")
        #expect(!Self.segmentFiles(store, prefix: CaptureTrack.remote.segmentPrefix).isEmpty, "call audio kept")
        #expect(Self.segmentFiles(store, prefix: CaptureTrack.mic.segmentPrefix).isEmpty, "the microphone compacted")
        // The archive holds the audio at its true length, 18 s, not the 6 s the label says.
        #expect(abs((archive.track(.remote)?.seconds ?? 0) - 18) < 0.5)
    }

    @Test(
        "a capture warning about the microphone keeps its segments",
        arguments: ["microphone_unrecovered", "rebuild_loop"])
    func microphoneWarningKeepsSegments(warning: String) throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Self.makeCompleteMeeting(root: root)
        try store.updateMetadata { $0.captureWarnings = [warning] }

        #expect(try AudioCompactor().compact(store: store) == .compacted)

        #expect(!Self.segmentFiles(store, prefix: CaptureTrack.mic.segmentPrefix).isEmpty, "microphone kept")
        #expect(Self.segmentFiles(store, prefix: CaptureTrack.remote.segmentPrefix).isEmpty, "call audio compacted")
        // A second pass has nothing more to do and does not fail on the kept files.
        #expect(try AudioCompactor().compact(store: store) == .alreadyCompacted)
    }

    @Test("a warning does not name a track by accident")
    func warningTracks() {
        #expect(CaptureWarning.track(forKey: "microphone_unrecovered") == .mic)
        #expect(CaptureWarning.track(forKey: "rebuild_loop") == .mic)
        #expect(CaptureWarning.track(forKey: "wrong_sample_rate_remote") == .remote)
        #expect(CaptureWarning.track(forKey: "segment_write_failed_remote") == .remote)
        #expect(CaptureWarning.track(forKey: "remote_silent_while_producing") == nil)
        #expect(CaptureWarning.track(forKey: "capture ended in state failed") == nil)
    }
}
