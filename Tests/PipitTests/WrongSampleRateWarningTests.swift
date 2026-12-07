import Foundation
import PipitCore
import PipitServices
import Testing

@Suite("Wrong sample rate warning", .tags(.slow))
struct WrongSampleRateWarningTests {
    @Test("processing a recording at the wrong rate records a capture warning once")
    func processingRecordsAWarning() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try PipelineFixtures.makeRecordedMeeting(root: root, seconds: 6)
        try PipelineFixtures.declareTrueRate(store: meeting.store, track: .remote, rate: 16_000)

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
        let pipeline = PipelineFixtures.makePipeline(
            repository: meeting.repository, backend: FakeAIBackend(), transcriber: transcriber,
            diarizer: StubLocalDiarizer(
                intervals: [DiarizationInterval(start: 0, end: 5, clusterID: "S1")], chunkEmbeddings: []
            ),
            speakers: nil, settings: settings, scratchRoot: root.appendingPathComponent("scratch")
        )
        await pipeline.process(meetingID: meeting.metadata.id)
        let finished = try meeting.store.readMetadata()
        #expect(finished.captureWarnings == ["wrong_sample_rate_remote"])
        // The stored length was measured at the label's rate. The call audio
        // ran three times as long, which is what the meetings list must show.
        #expect(abs(finished.durationSeconds - 18) < 0.5, "duration \(finished.durationSeconds)")
        #expect(finished.runs.allSatisfy { abs($0.durationSeconds - 18) < 0.5 })

        // Processed again, the warning is not added twice.
        await pipeline.process(meetingID: meeting.metadata.id)
        #expect(try meeting.store.readMetadata().captureWarnings == ["wrong_sample_rate_remote"])
    }

    @Test("the warning reads plainly in diagnostics")
    func message() {
        #expect(
            CaptureWarning.message(forKey: "wrong_sample_rate_mic")
                == CaptureWarning.wrongSampleRate(track: .mic).message)
        #expect(!CaptureWarning.wrongSampleRate(track: .remote).message.contains("wrong_sample_rate"))
    }
}
