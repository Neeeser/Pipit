import Foundation
import PipitCore
import PipitServices
import Testing

/// A microphone that recorded almost nothing must not fail a meeting whose call
/// audio is whole.
@Suite("Missing microphone", .tags(.slow))
struct MissingMicrophoneTests {
    private static func process(
        micSeconds: Double, remoteSeconds: Double, micHostTime: Double, warnings: [String]
    ) async throws -> MeetingMetadata {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // The microphone is as loud as it gets, so an empty transcript for it
        // would otherwise be read as a dropped chunk.
        let meeting = try PipelineFixtures.makeRecordedMeeting(
            root: root, seconds: remoteSeconds, micSeconds: micSeconds, micAmplitude: 1.0,
            micHostTime: micHostTime
        )
        try meeting.store.updateMetadata { $0.captureWarnings = warnings }

        var settings = AppSettings()
        settings.enrichment = EnrichmentSettings(
            generateTitle: false, generateDescription: false, generateNotes: false,
            generateSummary: false, suggestSpeakers: false
        )
        let transcriber = StubLocalTranscriber(segments: [
            RawTranscriptSegment(
                start: 0, end: 5, text: "hello", speaker: nil,
                words: [RawTranscriptWord(start: 0, end: 1, text: " hello")]
            )
        ])
        // Nobody spoke into the microphone.
        transcriber.micSegments = []
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend(), transcriber: transcriber,
            diarizer: StubLocalDiarizer(
                intervals: [DiarizationInterval(start: 0, end: 5, clusterID: "S1")], chunkEmbeddings: []
            ),
            speakers: nil, settings: settings, scratchRoot: root.appendingPathComponent("scratch")
        )
        await pipeline.process(meetingID: meeting.metadata.id)
        return try meeting.store.readMetadata()
    }

    @Test("a microphone that is a sliver of the call audio can be empty")
    func sliverOfCallAudio() async throws {
        // 15 s of full-scale microphone, all recorded before the call audio
        // began, against minutes of call audio.
        let finished = try await Self.process(
            micSeconds: 15, remoteSeconds: 300, micHostTime: 40, warnings: ["rebuild_loop"]
        )
        #expect(finished.processing.state == .complete)
        #expect(finished.captureWarnings.contains("rebuild_loop"), "the capture warning stays")
    }

    @Test("an unrecovered microphone can be empty at any length")
    func unrecoveredMicrophone() async throws {
        let finished = try await Self.process(
            micSeconds: 40, remoteSeconds: 60, micHostTime: 100, warnings: ["microphone_unrecovered"]
        )
        #expect(finished.processing.state == .complete)
        #expect(finished.captureWarnings.contains("microphone_unrecovered"))
    }

    @Test("a real-length audible microphone with no words still fails the stage")
    func realLengthMicrophoneStillFails() async throws {
        let finished = try await Self.process(
            micSeconds: 40, remoteSeconds: 60, micHostTime: 100, warnings: []
        )
        #expect(finished.processing.state != .complete)
    }

    @Test("the policy reads the recorded seconds and the warning")
    func policy() {
        #expect(MissingMicrophonePolicy.isMissing(micSeconds: 15, remoteSeconds: 480, captureWarnings: []))
        #expect(!MissingMicrophonePolicy.isMissing(micSeconds: 400, remoteSeconds: 480, captureWarnings: []))
        #expect(
            MissingMicrophonePolicy.isMissing(
                micSeconds: 400, remoteSeconds: 480, captureWarnings: ["microphone_unrecovered"]))
        #expect(!MissingMicrophonePolicy.isMissing(micSeconds: 0, remoteSeconds: 0, captureWarnings: []))
        #expect(!MissingMicrophonePolicy.isMissing(micSeconds: 5, remoteSeconds: 0, captureWarnings: ["rebuild_loop"]))
    }
}
