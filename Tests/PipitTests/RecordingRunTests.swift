import Foundation
import PipitCore
import Testing

@testable import PipitServices

/// The runs saved with a meeting whose call dropped, driven through the
/// runtime with the actions the session controller sends. Nothing is armed, so
/// no device opens, and the test writes the audio's manifest lines itself.
@Suite("Recording runs")
@MainActor
struct RecordingRunTests {
    private struct Recording {
        let runtime: PipitRuntime
        let store: MeetingStore
        let clock: ManualClock
        let startedAt: Date

        /// Records for `seconds`: the clock moves and the manifest gains a
        /// microphone segment of that length.
        func record(_ seconds: Double, segment index: Int) throws {
            clock.advance(seconds)
            let manifest = try ManifestWriter(url: store.layout.manifest)
            defer { manifest.close() }
            // Numbered past the empty segments the engine's own writers open.
            let index = 100 + index
            manifest.append(
                .segmentOpen(
                    .init(
                        track: .mic, index: index, file: "mic.0\(index).caf", firstFrameHostTime: nil,
                        startFrame: 0, sampleRate: 48_000, channelCount: 1, reason: "rotate"
                    )))
            manifest.append(
                .segmentClose(
                    .init(
                        track: .mic, index: index, frameCount: Int64(seconds * 48_000), byteCount: 0,
                        seconds: seconds, firstFrameHostTime: nil, reason: "rotate"
                    )))
        }
    }

    private static func start(root: URL) async throws -> Recording {
        let archive = root.appendingPathComponent("Meetings")
        let clock = ManualClock()
        let startedAt = clock.now
        let runtime = PipitRuntime(settingsDirectory: root, clock: clock, backend: FakeAIBackend())
        var settings = runtime.settings
        settings.storageRootPath = archive.path
        settings.showNotifications = false
        settings.live.isEnabled = false
        runtime.update(settings: settings)
        await runtime.perform([
            .commitRecording(
                CommitRequest(
                    source: .googleMeet, provider: .googleMeet, titles: TitleCandidates(timestampFallback: "f"),
                    providerMeetingID: nil, url: nil, browser: nil, applicationBundleID: nil,
                    isProvisional: false, startedAt: startedAt
                ))
        ])
        let repository = MeetingRepository(root: archive)
        let summary = try #require(repository.listMeetings().first)
        let store = MeetingStore(layout: MeetingLayout(root: summary.directory))
        return Recording(runtime: runtime, store: store, clock: clock, startedAt: startedAt)
    }

    @Test("each run of a call that dropped and was rejoined ends with its own time, length and reason")
    func everyRunIsClosed() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let recording = try await Self.start(root: root)
        try recording.record(60, segment: 1)
        await recording.runtime.perform([.pauseCapture(reason: "provider_evidence_gone")])
        recording.clock.advance(30)
        await recording.runtime.perform([.beginRun(reason: "reconnected")])
        try recording.record(40, segment: 2)
        await recording.runtime.perform([.pauseCapture(reason: "provider_evidence_gone")])
        recording.clock.advance(10)
        await recording.runtime.perform([.beginRun(reason: "reconnected")])
        try recording.record(25, segment: 3)
        await recording.runtime.perform([.finishRecording(reason: "user_stopped")])

        let metadata = try recording.store.readMetadata()
        #expect(metadata.durationSeconds == 125)
        #expect(metadata.runs.map(\.durationSeconds) == [60, 40, 25])
        #expect(
            metadata.runs.map { $0.endedAt?.timeIntervalSince(recording.startedAt) } == [60, 130, 165],
            "a run ends when writing stopped, not when the call was rejoined")
        #expect(
            metadata.runs.map(\.endReason)
                == ["provider_evidence_gone", "provider_evidence_gone", "user_stopped"])
    }

    @Test("a meeting that ends while paused keeps the session's end time and reason")
    func endingWhilePaused() async throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let recording = try await Self.start(root: root)
        try recording.record(60, segment: 1)
        await recording.runtime.perform([.pauseCapture(reason: "provider_evidence_gone")])
        recording.clock.advance(90)
        await recording.runtime.perform([.finishRecording(reason: "provider_ended")])

        let metadata = try recording.store.readMetadata()
        let run = try #require(metadata.runs.first)
        #expect(metadata.runs.count == 1)
        #expect(metadata.durationSeconds == 60)
        #expect(run.durationSeconds == 60)
        #expect(run.endedAt == metadata.endedAt)
        #expect(run.endedAt == recording.startedAt.addingTimeInterval(150))
        #expect(run.endReason == "provider_ended")
    }
}
