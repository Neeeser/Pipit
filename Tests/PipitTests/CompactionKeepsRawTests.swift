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
        "a capture warning about the microphone does not keep its segments, so Trim stays available",
        arguments: ["microphone_unrecovered", "rebuild_loop"])
    func microphoneWarningCompacts(warning: String) throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Self.makeCompleteMeeting(root: root)
        try store.updateMetadata { $0.captureWarnings = [warning] }

        #expect(try AudioCompactor().compact(store: store) == .compacted)

        #expect(Self.segmentFiles(store, prefix: CaptureTrack.mic.segmentPrefix).isEmpty, "microphone compacted")
        #expect(Self.segmentFiles(store, prefix: CaptureTrack.remote.segmentPrefix).isEmpty, "call audio compacted")
    }
}
